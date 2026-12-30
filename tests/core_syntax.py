#!/usr/bin/env python3
"""Compare structural editing with the fork's Tree-sitter cursor and query engine.

Install the pinned native parser set with make test-grammars-extended.
Pass --reference-dir to compare each action against a built Rust checkout.
"""

import argparse
import hashlib
import os
import random
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = "07f8a475725ecaaca82f34c7849f3272cb01934d3df4472cdab11b94ce599ff8"

EXAMPLES = {
    "rust": [
        'fn f() { call(")"); call(/* ) */ value); }\n',
        "fn nested() { let x = some((true, None::<Vec<T>>)); let f = |x: i32| x|1; }\n",
        'fn outer() {\n    testing!("foo)");\n    let x = vec![a, b, (c,d), "x"];\n}\n',
        "#[test]\n/// Adds one\nfn add(x: usize) -> usize { x+1 }\nfn sub(y:i32){y-2}\n",
        'fn f() { println!("{} (text)",(a+b)); let msg = anyhow!("number {} is missing",v); }\n',
        'fn f() { let response = json!({"a": 1, "other":false}); }\n',
        "fn magic() { if let Some((x,y)) = foo.bar() { /* (foo) */ run(); } else { return; } }\n",
        '// words (xyz) [a] \nfn broken(a: usize, b: Vec<A>) { println!("{}",a);\n',
        "fn f(x:i32, y:&[&str]) { let x = || a | b; }\n",
        "fn foo(){let f = |x| x & 3; if a|b|c { test } }\n",
        '// comment "\n/// markdown (link)\n/// [test](url)\nfn foo<T>(a:T, b: Vec<(char, u8)>) {}\n',
        'fn main(){ if x < y && y > a { println!("{} {}",x,y); } }\n',
        'fn ternary() { let x = json!({\n    "s": [1,2],\n    "a": false,\n}); }\n',
        'fn f() { let s = r#"foo(abc)""#; let x = "é🙂"; }\n',
        "fn bad(}{ foo\n    bar } \n",
        'fn f(x:Vec<T>) { let msg = "«hi» and “abc”"; foo(); }\n',
        'fn compose() { outer!(inner!(some("value"))); }\n',
    ],
    "html": [
        "<script>let x = 1;</script>\n",
        "<body><p>foo</p><script>function add(a,b) { return a+b; } function sub() {}</script></body>\n",
        '<style> a { color: red; }</style><div class="x">hi</div>\n',
        '<p class="foo" title="test">Hi</p><p>Bye</p>\n',
        "<script>\n  /* hi */\n  x(1);\n</script><script>foo(bar);</script>\n",
        '<script type="application/json">{"a": 12}</script>\n',
        '<style>\n    .root{ color: #333; }\n</style>\n<script> console.log("hello"); </script>\n',
    ],
    "javascript": [
        'function other(a,{x}) { return f(a, [x, y]); }\nconst xs = (name) => "ok";\n',
        "let s = `Hello x`; // some (text)\n",
        'const t = {name: "λ", foo: function(x){ x() }, thing: [1,2]};\n',
        "function add(a,b) { // Hello\n return a+b;\n}\nfunction sub(a,b){return a-b;}\n",
    ],
    "python": [
        'def f(x: list[int]) -> None:\n    print("ok", x[0])\n    return None\n',
        '@test\ndef foo():\n    # test (abc)\n    yield f"hello {name}"\n',
        'class Example:\n    def run(self, *args, **kwargs):\n        return {"a": [1,2], "b": (3,4)}\n',
        "from x import a, b\n\n@classmethod\ndef test_foo():\n    pass\n",
    ],
    "json": [
        '{ "a": [1, 2, {"b": false}], "α": 3 }\n',
        '{"a":[1,2,null],"b":false,"nested":{"a": "x"}}\n',
    ],
    "go": [
        'func main() { x := foo(0); print("x", x) }\n',
    ],
    "typescript": [
        "interface T { foo(x: string): void; }\nclass C { test(): T { return this.t } }\n",
        'const x: T<T<string>> = y;\nconst label = use("ε");\n',
    ],
    "css": [
        'body { line-height: 2; background: url("test.png"); }\n',
    ],
    "lua": [
        "local function x(a,b)\n  return {a, b}\nend\n",
        'local x = function() print("hello") end\n',
    ],
    "markdown": [
        "# Hello world\n\n- *bold* sample\n\n```rust\nfn hello() { x(); }\n```\n",
        "# Heading [test](url)\n\nParagraph **strong** and *em*.\n\n```python\ndef f():\n    pass\n```\n",
    ],
    "tsx": [
        "export default function App() { return <div>{children}</div>; }\n",
    ],
    "yaml": [
        "name: data\nvalues:\n  - item\n  - next\n",
    ],
    "bash": [
        'if test -f "$HERE"; then\n    echo "$HERE"\nfi\n',
    ],
    "toml": [
        '[deps]\nfoo = { version = "1.2", enabled = true }\n',
    ],
}

# The order is shared with syntax_cases in src/test_core_syntax.goose.
ACTIONS = [
    "expand",
    "shrink",
    "next",
    "prev",
    "children",
    "siblings",
    "forward",
    "forward+",
    "back",
    "back+",
    "match",
    "fuzzy",
]
ACTIONS += [f"ma{ch} x{n}" for ch in "m([{<\"'|" + chr(96) for n in (1, 2)]
ACTIONS += [f"{op}{ch}" for ch in "ftacTex" for op in ("mi", "ma", "]", "[")]


def batch(examples=EXAMPLES, seed=222):
    labels = []
    inputs = []
    rng = random.Random(seed)
    for lang, texts in examples.items():
        for i, text in enumerate(texts):
            offsets = [0]
            for ch in text:
                offsets.append(offsets[-1] + len(ch.encode()))
            pairs = [(i, i + 1) if i % 2 == 0 else (i + 1, i) for i in range(len(text))]
            for _ in range(9):
                pairs.append(tuple(rng.choices(range(len(text)), k=2)))
            points = []
            for a, b in pairs:
                # The editor enforces a nonempty selection here. Calling
                # the lower-level Rust surround helper on 0..0 underflows.
                if a == b == 0:
                    b = 1
                points.append(f"{offsets[a]},{offsets[b]}")
                labels.append((lang, i, offsets[a], offsets[b]))
            inputs.append(f"{lang}\t{';'.join(points)}\t{text}\0")
    return labels, "".join(inputs).encode()


def compare(labels, actual, expected):
    for label, got, want in zip(
        labels, actual.splitlines(), expected.splitlines(), strict=True
    ):
        if got == want:
            continue
        for action, a, b in zip(
            ACTIONS, got.split(b"\t")[:-1], want.split(b"\t")[:-1], strict=True
        ):
            assert a == b, f"{label} {action} Helix {b!r}, Goose {a!r}"


def check(labels, data, env, reference_dir, digest_expected):
    cmd = [
        ROOT / "build/test_core_syntax",
        "--allow-files",
        "/",
        "--allow-env",
        "*",
        "--",
        "--cases",
    ]
    actual = subprocess.check_output(cmd, input=data, env=env)
    count = len(labels) * len(ACTIONS)
    assert actual.count(b"\t") == count, "Incomplete syntax results"
    if reference_dir:
        from core_reference import SYNTAX, native_adapter

        with TemporaryDirectory() as tmp:
            reference = native_adapter(
                reference_dir.resolve(), Path(tmp), env, "syntax", SYNTAX
            )
            expected = subprocess.check_output([reference], input=data, env=env)
        compare(labels, actual, expected)
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == digest_expected, (
        f"Unexpected result {digest}. Check installed grammars or use --reference-dir."
    )
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference-dir",
        type=Path,
        help="Cargo deps directory of a built Helix checkout",
    )
    args = parser.parse_args()
    subprocess.run(["make", "build/test_core_syntax"], cwd=ROOT, check=True)
    env = dict(os.environ)
    env.setdefault("GOOSELIX_RUNTIME", str(ROOT / "build/ts_check/runtime"))
    labels, data = batch()
    count = check(labels, data, env, args.reference_dir, EXPECTED)
    print(f"{count} structural editing cases passed in {len(EXAMPLES)} languages")


if __name__ == "__main__":
    main()
