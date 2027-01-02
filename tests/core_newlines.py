#!/usr/bin/env python3
"""Check split indentation with the grammars from make test-grammars-extended.

Pass --repo to add Helix's pinned Rust source corpus. The default tests
verify digests captured from the fork's indent_for_newline. A local Rust
build is only needed with --reference-dir to compare individual answers.
"""

import argparse
import hashlib
import os
import random
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from core_indent import ROOT, corpus

EXPECTED = {
    "opaque": "f451b866d288bb722a06b7f10317c3e173c201bb744ce7973db558332948cbeb",
    "multilingual": "f2f4d6429ef0737d7f845baa3976dde52af035014f6bdb62c527caba3c7c73e4",
    "rust": "889301a7584e77f5ed93245d1327c47fc5185340a9fd77e98c414fb5586d2b16",
    "shared": "cec233cd29e80cc052e57e2ea3c3795b3ba938cc98bdc3157f6b50ca19abd359",
}

EXAMPLES = {
    "rust": [
        "fn foo(x: usize) -> usize {\n    if f() {\n        yay();\n    }\n}\n",
        "fn foo(\n   x: usize,\n y: usize\n) -> usize {\n    let x = some(x,\n            y);\n    if f() { boom(); }\n}\n",
        "fn main() {\n    if x \n    {\n    \n  }\n}\n",
        'fn main() {\n    let x = "a\n    x\n      b\n    c";\n    foo();\n}\n',
        "fn main() {\n    let ü = (one(), two());\n    let v = vec![\n        x,\n    ];\n}\n",
        "impl<T> Service<T>\nwhere\n    T: Foo,\n{\n    fn foo() {\n        match self {\n            A => a,\n            B => b,\n        }\n    }\n}\n",
        "fn x() {\n    if (false) {\n\n    }\n",
        "fn a() {\r\n    let x = {\r\n        x\r\n    };\r\n}\r\n",
        "fn main() {\n    // hello\n    /* a\n       line\n    */\n}\n",
    ],
    "python": [
        'def msg():\n    return f"{a}{} {b}"\n',
        'def f():\n    return f"{x:{}} {x!r:>3}"\n',
        'if value:\n    text = f"{{{}}} {value:}"\n',
        'class T:\n    def m(self):\n        return f"β{}🐻"\n',
        'if x:\n    txt = """\n     raw\n    next\n    """\n',
        "def add(x,\n        y):\n    if not x:\n        return y\n    return x + y\n",
        "def l(x):\n  if x:\n      y()\n      return\n  else:\n      pass\n",
        "foo(x,\n    y,\n    z)\n",
        "x = [\n    1,\n    2,\n]\n",
        "class X:\n    def hello(self):\n        print(1)\n\n    def bye(self):\n        pass\n",
    ],
    "javascript": [
        "function add(x, y) {\n  const a = x + y;\n  return a;\n}\n",
        "const obj = {\n    key: [\n       1, 2,\n    ],\n};\n",
        "if (f()) {\n    doThing()\n} else {\n    doOther()\n}\n",
        "var a = (x) => {\n  return x ? true : false\n};\n",
    ],
    "html": [
        "<html>\n  <body>\n    <div>text</div>\n  </body>\n</html>\n",
        "<script>\n  function f() {\n    let a = 1;\n  }\n</script>\n",
        "<script>\n\n  function f() {\n    function g() {\n\n      run();\n    }\n  }\n</script>",
        "<html>\n  <head>\n    <style>\n      a { color: red; }\n    </style>\n  </head>\n</html>\n",
    ],
    "json": ['{\n  "test": [\n    1,\n    2\n  ]\n}\n'],
    "go": ["package main\n\nfunc main() {\n\tif true {\n\t\tprintln(42)\n\t}\n}\n"],
    "css": ["body {\n    background: red;\n    color: blue;\n}\n"],
    "lua": ['function hello()\n    if a then\n        print("hello")\n    end\nend\n'],
    "toml": ['[pkg]\nname = "hello"\nvalues = [\n    1,\n    2,\n]\n'],
    "yaml": ["name: hello\nvalues:\n  - item\n  - more\nnested:\n  child: value\n"],
    "bash": [
        "foo() {\n    if true; then\n        echo hi\n    fi\n}\n",
        "tarname=npm-$(node ../../cli.js -v).tgz\n",
    ],
    "tsx": ["function View({text}:{text:string}) {\n  return <h1>{text}</h1>\n}\n"],
    "typescript": ["export interface T {\n  foo: string;\n  bar: number;\n}\n"],
}


# A statement with the range of its expression, tokens that the parser adds
# at the split and a language that inherits an absent query.
SHARED = {
    "javascript": [
        "if (x) y()\n",
        "while (x)   y = 2\n",
        "if (x = 3\n  y = 2;\n",
        "if (a) b(\n",
    ],
    "typescript": ["for (;;) f()\n", "if ((a)\n  if (b)\n    c()\n"],
    "quarto": ["   text\n\n   - a\n", "\tcode\n"],
}


def split_points(data):
    # Every scalar boundary, except the middle of a CRLF.
    return [
        i for i, byte in enumerate(data)
        if byte & 192 != 128 and data[i - 1 : i + 1] != b"\r\n"
    ] + [len(data)]


def multilingual(examples=EXAMPLES):
    for lang, texts in examples.items():
        width = 4
        if lang == "go":
            width = 0
        elif lang in {"html", "javascript", "json", "quarto", "tsx", "typescript", "yaml"}:
            width = 2
        for n, text in enumerate(texts):
            data = text.encode()
            yield f"{lang}-{n}", lang, width, data, split_points(data)


def opaque():
    # The tree-sitter heuristic renders whitespace to matching cell
    # widths. Hybrid can reuse the literal prefix of a nonempty line.
    templates = {
        "rust": [
            'fn x() {\n    let x = r#"\n%s\n    "#;\n}\n',
            'fn x() {\n    let x = "\n%s\n    ";\n}\n',
            "fn x() {\n    /*\n%s\n    */\n}\n",
        ],
        "python": ['if True:\n    x = """\n%s\n    """\n'],
        "go": ["package main\nfunc f(){\n\tx := `\n%s\n`\n}\n"],
    }
    for lang, values in templates.items():
        for index, template in enumerate(values):
            for ending in ("\n", "\r\n"):
                for line in [
                    "",
                    " ",
                    "   ",
                    "\t ",
                    "\u2003",
                    "\u200b",
                    "\ufeff",
                    "\u3000",
                    "\t\u00a0",
                    "\u2029",
                    "   a",
                    "\u200b  a",
                    "\u2003  a",
                    "\u00a0💻",
                    "    \u200d a",
                    "  \u0301a",
                    "\u0085a",
                    "\t\u180efoo",
                ]:
                    text = (template % line).replace("\n", ending)
                    start = len(template.split("%s")[0].replace("\n", ending).encode())
                    data = text.encode()
                    points = [
                        start + len(line[:i].encode()) for i in range(len(line) + 1)
                    ]
                    yield (
                        f"{lang}-{index}-{start}",
                        lang,
                        0 if lang == "go" else 4,
                        data,
                        points,
                    )


def rust(base):
    rng = random.Random(310)
    for path in sorted(base.rglob("*.rs")):
        if path.name == "health.rs":
            continue
        data = path.read_bytes()
        points = set()
        index = 0
        for line in data.splitlines(keepends=True):
            if line.strip():
                points.add(index + len(line.rstrip(b"\r\n")))
                if rng.randrange(7) == 0:
                    pos = index + rng.randrange(len(line))
                    while data[pos] & 192 == 128:
                        pos -= 1
                    points.add(pos)
            index += len(line)
        if points:
            yield path.relative_to(base), "rust", 4, data, sorted(points)


def check(name, cases, env, reference, digests=EXPECTED):
    rows = []
    labels = []
    for label, lang, width, text, points in cases:
        header = f"{lang}\t{width}\t{','.join(map(str, points))}\t".encode()
        rows.append(header + text + b"\0")
        for pos in points:
            labels.extend((label, pos, h) for h in ("tree-sitter", "hybrid"))
    data = b"".join(rows)
    binary = ROOT / "build/test_core_indent"
    cmd = [binary, "--allow-files", "/", "--allow-env", "*", "--", "--newlines"]
    actual = subprocess.check_output(cmd, input=data, env=env)
    assert actual.count(b"\0") == len(labels), f"{name} returned incomplete data"
    if reference:
        output = subprocess.check_output([reference], input=data, env=env)
        assert output.count(b"\0") == len(labels)
        for label, expected, got in zip(
            labels, output.split(b"\0"), actual.split(b"\0")
        ):
            assert got == expected, f"{label} Helix {expected!r}, Goose {got!r}"
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == digests[name], (
        f"{name} produced {digest}. Check installed grammars or use --reference-dir for details."
    )
    print(f"{len(labels)} {name} split indentation cases passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo", type=Path, help="Helix checkout or unpacked pinned corpus"
    )
    parser.add_argument(
        "--reference-dir",
        type=Path,
        help="Cargo deps directory of a built Helix checkout",
    )
    args = parser.parse_args()
    subprocess.run(["make", "build/test_core_indent"], cwd=ROOT, check=True)
    env = dict(os.environ)
    env.setdefault("GOOSE_HELIX_RUNTIME", str(ROOT / "build/ts_check/runtime"))
    with TemporaryDirectory() as tmp:
        work = Path(tmp)
        reference = None
        if args.reference_dir:
            from core_reference import NEWLINES, native_adapter

            reference = native_adapter(
                args.reference_dir.resolve(), work, env, "indent", NEWLINES
            )
        check("multilingual", multilingual(), env, reference)
        check("opaque", opaque(), env, reference)
        check("shared", multilingual(SHARED), env, reference)
        if args.repo:
            check("rust", rust(corpus(args.repo.resolve(), work)), env, reference)


if __name__ == "__main__":
    main()
