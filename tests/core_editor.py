#!/usr/bin/env python3
"""Exercise the language-aware commands through the actual editor key handler.

Run make test-grammars-extended to install the pinned grammars first.
The default run checks digests of Helix's output without invoking Cargo.
An optional source checkout or built integration adapter enables case-by-case
comparison with the Rust editor.
"""

import argparse
import hashlib
import json
import os
import random
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unicodedata import combining

from core_syntax import EXAMPLES

ROOT = Path(__file__).resolve().parents[1]
FIELDS = ("text", "selections", "index", "mode", "status")
EXPECTED = {
    "syntax_history": "36f9acfbed3eac68b1eab4244ab097710f55a6f04dceec54e7e460f7ce27dfbc",
    "syntax_interactive": "52b8114629a4be39201c1a7028a905251838b03ba0bdca3874dad2b0f93d2afe",
    "syntax_repeat": "64d1cccc6c292d4704eab9cc73e7f7975a059a335450302953d9579d8141b3bc",
    "word": "322c9489701771602539665673d7bc7353857d4cd9ee3b6a621e11d9139cdd26",
    "syntax": "2597fcd13fd726f6c9d3f990b0b7fe4656cb2d470c40462697cf6d7cb8e22615",
    "comments": "33ae9b9aacd54bc7579074871e3828176b7cf781be287d658b7fb5342690eac2",
    "edit": "b6a6d3371b41daf179e8db5866ac866f61e5e40ed4d813d304f03e71c83c20a3",
}

LANGUAGES = [(lang, text) for lang, texts in EXAMPLES.items() for text in texts]
EDIT = LANGUAGES + [
    (
        "rust",
        "fn foo(x: i32) {\n    if true {\n\n        // hi\n        // hello\n    }\n}\n",
    ),
    ("rust", "// foo\n// bar\n//// thing\n/// comment\n//! inner\nprintln!();\n"),
    ("rust", 'fn main() {\r\n    let x = 5;\r\n    println!("{}", x);\r\n}\r\n'),
    (
        "html",
        "<script>\n   function hello() {\n    // hello\n    // world\n   }\n</script>\n",
    ),
    (
        "python",
        "class Name:\n    # doc\n    # abc\n    def __init__(self):\n        pass\n",
    ),
]
WORDS = [
    ("", text)
    for text in (
        "a b abc de fgh\n",
        "foo\nbar\nbaz\n",
        "b c a 中 字 xy αβ aab cc ddee\n",
        "wórd éffect abc d \n",
        "foo == bar__45 \n.... \n   -->xx.yy \n",
        "first second 3rd 44 fourth \r\n",
        "👨‍👩‍👧‍👦 coöperation \n中。文。文字\n",
        "δ=βχ word\n",
        "ab\ndef\n xy",
        "a one three x.\n",
        "a",
        "two three",
        "x\ny\n",
    )
]
WORD_KEYS = ["gw" + k for k in ("aa", "ab", "ac", "ad", "ae", "af")]
WORD_KEYS += ["vgw" + k for k in ("aa", "ab", "ac", "ad")]
SYNTAX_KEYS = [
    "mm",
    "mim",
    "mam",
    "mi(",
    "ma(",
    'mi"',
    'ma"',
    "mdm",
    "mrm[",
    'mrm"',
    "mif",
    "maf",
    "mia",
    "maa",
    "mic",
    "mac",
    "mic",
    "mao",
    "mit",
    "mat",
    "mii",
    "mai",
    "mik",
    "mak",
    "]f",
    "[f",
    "]a",
    "[a",
    "]c",
    "[c",
    "]t",
    "[t",
    "]T",
    "[T",
    "2]f",
    "v]f",
    "v[f",
    "<A-o>",
    "<A-i>",
    "<A-n>",
    "<A-p>",
    "<A-a>",
    "<A-o><A-o>",
    "<A-o><A-i>",
    "<A-o><A-p>",
    "<A-o><A-n>",
    "<A-o><A-a>",
    "<A-p><A-n>",
    "<A-n><A-p>",
    "<A-p><A-o>",
    "<A-n><A-o>",
    "<A-o><A-n><A-o>",
    "<A-o><A-a><A-p>",
    "<A-o><A-i><A-n>",
    "vmm",
    "vmaf",
    "vma(",
    "vmim",
    "vmia",
    "2mm",
    "2mim",
    "2mif",
    "2maf",
]
EDIT_KEYS = [
    "i<ret><esc>",
    "a<ret><esc>",
    "i(<ret><esc>",
    "i{<ret><esc>",
    "o<esc>",
    "OX<esc>",
    "2oX<esc>",
    "2OX<esc>",
    "J",
    "2J",
    "<A-J>",
    "<C-c>",
    "<C-c><C-c>",
    "<C-c>J",
    "I<esc>",
    "A<esc>",
    "i<backspace><esc>",
    "<gt>",
    "<lt>",
    "i<C-t><esc>",
    "i<C-d><esc>",
    'i"<esc>',
    "i'<esc>",
    "i{<esc>",
    "i}<esc>",
    "i)<esc>",
    "i}<ret><esc>",
    "i<ret><backspace><esc>",
    "O<ret><esc>",
    "o<ret><esc>",
    "I<ret><esc>",
    "A<ret><esc>",
    "i<ret>x<esc>",
    "i<ret><ret><esc>",
]


def positions(text):
    # Avoid splitting the combining marks, emoji families and CRLFs in these
    # specific fixtures. End-of-file points are legitimate Helix selections.
    return [
        len(text[:i].encode())
        for i, c in enumerate(text)
        if c not in ("\u200d", "\ufe0f")
        and not combining(c)
        and (i == 0 or text[i - 1] != "\u200d")
        and not (i > 0 and text[i - 1] == "\r" and c == "\n")
    ] + [len(text.encode())]


def multi_ranges(rng, text, i, count):
    points = positions(text)
    if i % 5 == 0:
        s = sorted(rng.sample(points, 2 * min(count, len(points) // 2)))
        ranges = [rng.sample(s[j : j + 2], 2) for j in range(0, len(s), 2)]
    else:
        indices = sorted(
            rng.sample(range(len(points) - 1), min(count, len(points) - 1))
        )
        ranges = [[points[j], points[j + 1]] for j in indices]
        for pair in ranges:
            if rng.randrange(2):
                pair.reverse()
    if i % 3 == 0:
        ranges.append([points[-1], points[-1]])
    return ranges


# fmt: off
def syntax_history():
    """An expansion stack survives edits and is copied when splitting a pane."""
    rng = random.Random(310733)
    examples = [
        ("rust", 'fn foo(x:i32, y:&str) {\n    let answer = call(x, "ok", Bar(x+1));\n'
                 '    if answer { yes(); }\n}\n'),
        ("python", 'class Hello:\n    def msg(self, x, y):\n        return f"Hello {x}" + str(y)\n'),
        ("javascript", 'const x = [a, b, f("🦦", emoji, { name: "β🍎" })];\nlet a = "y";\n'),
        ("rust", 'fn ok(){ let f=|x: u8| x + 1; let names = ["βeta", "hello"]; }\n'),
    ]
    actions = [
        "d", "cX<esc>", "u", "du", "dud", "i#<esc>", "i#<esc>u", "a!<esc>", "i🌞<esc>%",
        "d%", "u%", "%", "%", "v<A-o>", ";", "v", "<esc>", "a<ret><esc>u",
        ":vs<ret><C-w>w", ":hs<ret><C-w>w", ":vs<ret>:q<ret>", ":vs<ret><A-o><C-w>w",
        ":vs<ret><A-o><C-w>w<A-i><C-w>w", ":lang text<ret>", ":lang python<ret>",
        ":n<ret>gp", ":n<ret>iHELLO<esc>gp", ":new<ret>:buffer-previous<ret>",
        ":vs<ret>", ":hs<ret>", ":vs<ret><A-o>:q<ret>", ":vs<ret>iABC<esc><C-w>w",
        "gg<A-o>", "ge<A-o>", "igoo<esc>%", "iβ<esc>%", "iβ<esc>u", "i🙂<esc>u",
        "iα<esc>uU%", "i🌞<esc>uU%",
    ]
    for lang, text in examples:
        for i in range(768):
            ranges = multi_ranges(rng, text, i, rng.choice([1, 1, 1, 2, 3]))
            expand = "<A-o>" * rng.randrange(1, 5)
            action = actions[i % len(actions)]
            shrink = "<A-i>" * rng.randrange(1, 3)
            yield dict(input=text, ranges=ranges, primary=rng.randrange(len(ranges)),
                       keys=f":lang {lang}<ret>{expand}{action}{shrink}", commands=True)


def syntax_interactive():
    rng = random.Random(938317)
    examples = [
        ("rust", 'fn f(s: &str) {\n    println!("{}", s);\n    // hello\n    let v = json!({"a": 1});\n}\n'),
        ("python", "def f(arg, value):\n    s = f'hello {value}'\n    return arg\n\n"),
        ("javascript", 'function f(a, b) { return () => a + b; }\nconst y = `x ${2 + 3}`;\n'),
        ("html", "<body><script>function f(x) { return x; }</script><p>A</p></body>\n"),
    ]
    events = ["(", ")", "'", '"', "[", "]", "{", "}", "<space>", "<ret>", "<tab>", "b", "é"]
    for language, text in examples:
        for i in range(256):
            cmd = rng.choice(["insert_char_interactive", "append_char_interactive"])
            keymap = f"[keys.normal]\nz='{cmd}'\n[keys.select]\nz='{cmd}'\n"
            ranges = multi_ranges(rng, text, i, rng.randint(1,4))
            keys = f":lang<space>{language}<ret>" + rng.choice(["", "v"])
            keys += rng.choice(["", "2", "3"]) + "z" + rng.choice(events)
            if i%4 == 2:
                keys += rng.choice(["u", "uU", "<esc>", "a!<esc>", "iQ<esc>", "."])
            yield {
                "input": text,
                "ranges": ranges,
                "primary": rng.randrange(len(ranges)),
                "keys": keys,
                "keymap": keymap,
                "commands": True,
            }


def syntax_repeat():
    rng = random.Random(396024)
    examples = [
        ("rust", "".join(f"// fn {i}\nfn f{i}(arg: u32, mut y: u8) {{ let q = arg; }}\n" for i in range(10))),
        ("python", "".join(f"class C{i}:\n    def f(self, a, b):\n        return a + b\n\n" for i in range(8))),
        ("javascript", "".join(f"// fn {i}\nfunction f{i}(x, y) {{ return x + y; }}\n" for i in range(10))),
        ("html", "<body>\n" + "".join(f"<section><p>{i}</p><p>word</p></section>\n" for i in range(8)) + "</body>\n"),
    ]
    steps = [
        "]f", "[f", "]a", "[a", "]x", "[x", "]t", "[t", "]c", "[c",
        "maf", "mif", "maa", "mat", "max", "<A-o>", "<A-i>", "<A-n>", "<A-p>", "<A-a>",
        "<A-o><A-i>", "<A-o><A-o><A-i>", "<A-n><A-o>", "<A-n><A-p>",
    ]
    for language, text in examples:
        for i in range(384):
            ranges = multi_ranges(rng, text, i, rng.randint(1, 4))
            keys = f":lang<space>{language}<ret>" + rng.choice(["", "v"])
            keys += rng.choice(["", "2", "3"]) + rng.choice(steps)
            keys += rng.choice(["", "", "h", "l", ";", "v", "gg", "ge", "<esc>"])
            keys += rng.choice(["", "", "2", "5"]) + "<A-.>"
            if i % 4 == 0:
                keys += rng.choice(["<C-o>", "<A-i>", "<A-.>", "v<A-.>"])
            yield {
                "input": text,
                "ranges": ranges,
                "primary": rng.randrange(len(ranges)),
                "keys": keys,
                "commands": True,
            }


def multi_comments():
    rng = random.Random(54512)
    cases = []
    docs = [
        ("", ["# alpha", "#", "# # β", "## doc", "/* ab */", " /* 🌿 */", "/* */", "/*x*/"]),
        ("rust", ["//", "// α", "/// b", "//! a", "///", "/* d */", "/*! x */", "/** y */"]),
        ("javascript", ["/**", " * foo", " */", "//", "// x", "/* */", "/* * */", "//  hi"]),
        ("python", ["# α", "#", "#foo", "## bar", "#!xyz", " # ", "# /**/"]),
        ("css", [" /* a */", "/* */", "*/", "/*", "*", "  /* */", " /** a */"]),
        ("html", ["<!-- a -->", "<!--", "-->", "<!-- -->", "<!--abc-->", "<div>hi</div>"]),
    ]
    edges = ["", " ", "a", "foo  ", "x🌿", "α", "é", "\t", "\u2003", "\u200b", "\u00a0"]
    for i in range(6144):
        language, parts = rng.choice(docs)
        eol = rng.choice(["\n", "\r\n"])
        prefix = f":lang<space>{language}<ret>" if language else ""
        lines = [rng.choice(["", "", "  ", " \t", "\t", "\u2003"])
                 + rng.choice(parts * 3 + edges) + rng.choice(["", "", "", " ", "\t"])
                 for _ in range(rng.randint(2, 15))]
        text = eol.join(lines) + rng.choice(["", eol, eol, "\t"])
        if i % 4 == 0:
            pairs = multi_ranges(rng, text, i, 20)
        elif i % 4 == 1:
            pairs = [[0, len(text.encode())]]
            if rng.randrange(2):
                pairs[0].reverse()
        elif i % 4 == 2:
            pairs = []
            offset = 0
            for line in lines:
                end = offset + len(line.encode())
                if line and rng.randrange(5):
                    pairs.append(rng.sample([offset, end], 2))
                offset = end + len(eol)
            if not pairs:
                pairs = [[0, len(text.encode())]]
        else:
            pairs = multi_ranges(rng, text, i, rng.randint(2, 8))
        cmd = rng.choice(["J", "<A-J>", "<C-c>", "<space>C", "<space>c", "<space><A-c>"])
        keys = prefix + rng.choice(["", "", "v"]) + cmd + rng.choice(["", "", "", cmd, "u", "uU", "J"])
        cases.append({"input": text, "ranges": pairs, "primary": rng.randrange(len(pairs)),
                      "keys": keys, "commands": True})
    return sorted(cases, key=lambda case: case["keys"].split("<ret>", 1)[0])
# fmt: on


def scenarios(count, documents, keys):
    rng = random.Random(64)
    cases = []
    for i in range(count):
        language, text = rng.choice(documents)
        offsets = positions(text)
        one = rng.randrange(len(offsets) - 1)
        if i % 19 == 0:
            pairs = [[offsets[0], offsets[-1]]]
        elif i % 11 == 0:
            pairs = [[offsets[-1], offsets[-1]]]
        elif i % 7 == 0:
            size = len(offsets) - 1
            targets = sorted(rng.sample(range(size), min(3, size)))
            pairs = [[offsets[j], offsets[j + 1]] for j in targets]
        elif i % 5 == 0:
            pairs = [[offsets[one], rng.choice(offsets)]]
        elif i % 4 == 0:
            pairs = [[offsets[one + 1], offsets[one]]]
        else:
            pairs = [[offsets[one], offsets[one + 1]]]
        prefix = f":lang<space>{language}<ret>" if language else ""
        cases.append(
            {
                "input": text,
                "ranges": pairs,
                "primary": rng.randrange(len(pairs)),
                "keys": prefix + rng.choice(keys),
                "commands": True,
            }
        )
    # Reuse parser processes and compiled queries across adjacent documents.
    return sorted(cases, key=lambda case: case["keys"].split("<ret>", 1)[0])


def project(state):
    return [state[name] for name in FIELDS]


def check(name, cases, adapter, oracle, work, expected_digest=None):
    actual = subprocess.check_output(
        [ROOT / "build/test_cases", "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work,
        input=adapter.wire(cases),
    )
    states = [project(json.loads(line)) for line in actual.splitlines()]
    assert len(states) == len(cases)
    if oracle:
        # Fresh Application instances install global hooks. Keep each
        # Rust process below the event queue capacity, especially for
        # a counted dot which can replay dozens of deletion events.
        size = {"multi_delete_dot": 16, "multi_plain_delete_dot": 4}.get(name, 32)
        groups = [cases[i : i + size] for i in range(0, len(cases), size)]
        with ThreadPoolExecutor(2) as pool:
            batches = pool.map(lambda g: adapter.reference(oracle, g, work), groups)
            reference = [state for batch in batches for state in batch]
        for case, got, expected in zip(cases, states, reference, strict=True):
            assert "panic" not in expected, (case, expected)
            assert got == project(expected), (case, got, expected)
    data = json.dumps(states, separators=(",", ":"), ensure_ascii=False).encode()
    digest = hashlib.sha256(data).hexdigest()
    if expected_digest is None:
        expected_digest = EXPECTED[name]
    assert digest == expected_digest, (
        f"{name} produced {digest}. Run with --reference for details."
    )
    print(f"{len(cases)} {name} command cases passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--reference", type=Path, help="Checkout of mewhhaha/helix")
    source.add_argument(
        "--oracle", type=Path, help="Prebuilt scripts/differential.py adapter"
    )
    options = parser.parse_args()
    sys.path.insert(0, str(ROOT / "scripts"))
    import differential

    subprocess.run(["make", "build/test_cases"], cwd=ROOT, check=True)
    runtime = os.environ.setdefault(
        "GOOSE_HELIX_RUNTIME", str(ROOT / "build/ts_check/runtime")
    )
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = None
        if options.reference or options.oracle:
            native = work / "runtime"
            native.mkdir()
            (native / "grammars").symlink_to(Path(runtime).resolve() / "grammars")
            (native / "queries").symlink_to(ROOT / "runtime/queries")
            os.environ["HELIX_RUNTIME"] = str(native)
            oracle = (
                options.oracle.resolve()
                if options.oracle
                else differential.build(options.reference.resolve(), work)
            )
        for name, count, documents, keys in [
            ("word", 1200, WORDS, WORD_KEYS),
            ("syntax", 3400, LANGUAGES, SYNTAX_KEYS),
            ("edit", 3800, EDIT, EDIT_KEYS),
        ]:
            check(name, scenarios(count, documents, keys), differential, oracle, work)
        check("syntax_interactive", list(syntax_interactive()), differential, oracle, work)
        check("syntax_repeat", list(syntax_repeat()), differential, oracle, work)
        check("syntax_history", list(syntax_history()), differential, oracle, work)
        check("comments", multi_comments(), differential, oracle, work)


if __name__ == "__main__":
    main()
