#!/usr/bin/env python3
"""Check deterministic batches against digests of the fork's results.

The default mode only requires Python and the normal Goose build tools.
To regenerate results and see individual differences, supply a Helix Cargo
target/debug/deps directory containing the reference rlibs. Use the same
Rust toolchain that built those libraries.
"""

import argparse
import hashlib
import random
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Hash NUL-delimited UTF-8 output (newline-delimited for Nucleo).
# These are results of the optional reference adapters in core_reference.py.
EXPECTED = {
    "wrap": "dc0b5b45ee07ad7f45b04d3c048755342c9cee4af97cb455abfa849bad924b08",
    "movement": "1ff0f68bb2ea88ae6fec9f25f4b6d3c6abe44684e0901fbb9ae5590054b3ba8d",
    "regex": "45fabf354957e7c8ac6edb72d1913b82a5ce8dab4913096eb139aa6afa273062",
    "unicode": "54a6f04bacb9e00395ae82c1d0f75fd4cdd5830c06ead3d7bc510a45075d287e",
    "extended": "91f5848c7e81a438440e7b2e3b892e1c6cee81ac9fb7211d17ab60b33ded4159",
    "fuzzy": "587ce205b0b6a66e8acb7ea46fb6bc2ec64b6e894350e4f041c324cfa02766aa",
}


def wrap():
    rng = random.Random(741)
    cases = []
    for i in range(6000):
        width = rng.randint(1, 60)
        prefix = rng.choice(["", "", "", "> ", "- ", "* ", "#", "// ", "    ", "- [x] ", "\t"])
        words = [
            "a",
            "b",
            "foo",
            "---",
            "café",
            "f🎏o",
            "fa\u0301",
            "好",
            "é",
            "\x1b[31mfoo\x1b[0m",
            "👩🏿‍🎤",
            "     ",
            "quick",
            "\t",
            "one-two",
            "z" * rng.randint(2, 27),
        ]
        lines = []
        for _ in range(rng.randint(1, 4)):
            lprefix = prefix if rng.random() < 0.86 else ""
            lines.append(lprefix + " ".join(rng.choices(words, k=rng.randint(1, 7))))
        end = rng.choice(["\n", "\n", "\r\n"])
        text = end.join(lines) + rng.choice(["", "", "\n", "\r\n"])
        cases.append(f"W\t{width}\t{text}")
    for width in [1, 3, 7, 10, 40]:
        for text in [
            "",
            "\n",
            "\r\n",
            "\n\n",
            "aa\n\n",
            " \n \n",
            " - ",
            "--",
            ">>",
            "a\n\nb",
            "\nfoo",
            "\n\n> foo\n> bar",
            "a  ",
            "a  b  c  ",
            "\t\thello  world",
            "漢字\t word",
            "🇮🇸 sdf",
            "jolly-fast-tree",
        ]:
            cases.append(f"W\t{width}\t{text}")
    return cases


def movement():
    rng = random.Random(741)
    cases = []
    for i in range(5000):
        parts = rng.choices(
            [
                "a",
                "b",
                "α",
                "\t",
                "e\u0301",
                "好",
                "1",
                "_",
                "2",
                "Z",
                "♥️",
                "👨🏽‍🚒",
                "!",
                "/",
                " ",
                "  ",
                "\n",
                "\n",
                "\r\n",
            ],
            k=rng.randint(1, 40),
        )
        positions = [0]
        for c in parts:
            positions.append(positions[-1] + len(c.encode()))
        a, b = rng.choices(positions, k=2)
        n = rng.randint(1, 4)
        text = "".join(parts)
        for op in rng.sample(range(24), 4):
            cases.append(f"M\t{op}\t{a},{b},{n}\t{text}")
    return cases


def regex():
    rng = random.Random(741)
    cases = []
    tokens = [
        "a",
        "b",
        "c",
        "A",
        "[ab]",
        "[a-z]",
        "[^b]",
        ".",
        r"\b",
        r"\B",
        r"\d",
        r"\w",
        r"\s",
        "^",
        "$",
        "α",
        "好",
        r"\pL",
        r"\p{Letter}",
        r"\P{ASCII}",
        r"[[:alnum:]]",
        "(a?)",
        "(a+b?)",
        "(a|ab|b)",
        "(?:a|)",
        "(?:|a)",
        "(.*)",
        "(.*?)",
        "(ab)",
        "[a-z&&[^b]]",
    ]
    opts = ["", "*", "+", "?", "*?", "+?", "{0,3}", "{1,2}", "{2,}", "{0,1}?"]
    texts = [
        "",
        "a",
        "aab",
        "aabc",
        "aa aaa",
        "Aa😀 αα a\n好 好",
        "a\r\nb\r\n",
        "_abc 11\nαé",
        "a\rbb\nb",
        "🔥t",
        "caba",
        "\r\n\r\n",
        "bbabbab",
        "aba🧑🏻‍💻ab",
    ]
    patterns = [
        r"(?i)ss",
        r"(?i)ſ",
        r"(?i)k",
        r"\b{start}",
        r"\b{end-half}",
        r"\b{start-half}",
        r"\b{end}",
        r"(?i:α+)",
        r"(?-u:\b)",
        r"(?-u:\w+)",
        r"[a-z~~a-c]",
        r"(\w+\s*)*",
        r"((a?)*)",
        r"(a?)*",
        r"((a*)*)*",
        r"(a*)+",
        r"(a+?)*",
        r"(a|b)+",
        r"a{,2}",
        r"\p{Greek}",
        r"\p{Scx=Greek}",
    ]
    for i in range(500):
        pattern = rng.choice(["", "", "", "(?m)", "(?s)", "(?i)", "(?U)"]) + "".join(
            rng.choice(tokens) + rng.choice(opts) for _ in range(rng.randint(1, 3))
        )
        patterns.append(pattern)
    for pattern in patterns:
        for i, text in enumerate(texts):
            cases.append(f"R\t{i % 2}\t{pattern}\t{text}")
    return cases


def unicode_properties():
    rng = random.Random(741)
    aliases = re.findall(
        r'"([^"]+)"',
        ((ROOT / "src/core/search/unicode.goose").read_text().split("const PROPERTY:")[0]),
    )
    corpus = "aAbΣσςСє!🙃©🙂\r\n𓂀🧑🏻‍💻\tأ꣢ࠝăԱéß\u1c89¹好Æ.10\u20ac\u0301_\u017f\u212a\u212b"
    corpus += "".join(
        chr(n) for n in (rng.randint(1, 0x10FFFF) for _ in range(120)) if n < 0xD800 or n > 0xDFFF
    )
    return [
        f"R\t0\t\\p{{{alias}}}+\t{corpus}"
        for alias in aliases
        + ["^Greek", "sc!=Latin", "IsGreek", "IsScript=IsHira", "IsC", "gcb:control"]
    ]


def extended():
    pats = [
        "a++",
        "a**",
        "a?+",
        "a+?+",
        "a{1,2}*",
        "a???",
        "a{2,3}{1,2}",
        "((a?)+?)*",
        "a++b",
        "a*+b",
        "a?{0,3}",
        "(?-u:.)",
        "(?-u:[^abc])",
        "(?-u:[^a-z&&[a]])",
        "(?-u:é)",
        "(?-u:[é])",
        "(?-u:\\D)",
        "(?-u:\\b)",
        "(?-u:\\B)",
        "(?-u:\\W)",
        "(?-u:\\S)",
        "(?-u:\\xFF)",
        "(?-u:\\x{ff})",
        "(?-u:\\u00ff)",
        "(?-u:[[:^ascii:]])",
        "(?i)[a-z]+",
        "(?i)[a-ſ]+",
        "(?i)[^ςσ]+",
        "(?i)[K]+",
        "(?i)\\P{ASCII}+",
        "(?i)\\p{Lu}+",
        "(?i)\\p{ASCII}+",
        "(?i)\\p{Greek}",
        "(?i)\\w+",
        "(?i)\\W+",
        "(?i:[[:upper:]])",
        "(?i)[a-z&&[^b-d]]+",
        "(?i)[A-Z--[c]]+",
        "\\p{IsGreek}",
        "\\p{sc!=Greek}",
        "\\p{gc=Any}",
        "\\p{gc=ASCII}",
        "\\p{White_Space}",
        "\\p{gc=Assigned}",
        "(?x) a #hey\n b",
        "[a[b]c]+",
        "[]]",
        "[--]",
        "[a&&]",
        "[a~~]",
        "[a--]",
        "[&&]",
        "[a-z&&b-d]",
        "[[:^alpha:]]",
        "[[:word:]]",
        "(?:(?i)a(?-i:bc))",
        "(?ii)a",
        "(?i-i)a",
        "(?i-)a",
        "(?-i)a",
        "(?i:abc)",
        "(?-x:a\\ b)",
        "a{foo}",
        "a{}",
        "a{,3}",
        "a{1,}",
        "a{1, 3}",
        "a{ 1, 3 }",
        "\\<a",
        "a\\>",
        "\\b{start}a",
        "a\\b{end}",
        "\\b{start-half}",
        "\\b{end-half}",
        "(?sR).+",
        "(?s).*?",
        "(?-m)^.*$",
        "\\R",
        "\\e",
        "\\Z",
        "\\q",
        "\\!",
        "\\@",
        "\\_",
        "\\0",
        "\\#",
        "^(?<n>[a-zA-Z]+) (?P<x>\\w+)$",
        "(?P<a>a)(?P<a>b)",
        "(?P<é>é)",
        "(?<0>a)",
        "(?<.a>b)",
        "(?<a.b>c)",
        "(?P<a[1]>c)",
        "(?P<a_1>c)",
        "(?:^|$)+",
        "(a*)*",
        "(a?){3,}",
        "(a|aa)+",
        "(?:a|ab)+b",
        "(.*?)+",
        "(.*?)+$",
        "(a*?)?b",
        "(?:a?|b)*",
        "(a?)*?",
        "((a?|b)*)*",
    ]
    texts = [
        "",
        "a",
        "aaa",
        "aab",
        "abcde0a",
        "abc !©ß",
        "ΣσςßſKÅ",
        "\r\na\r\n",
        "_a╦é.",
        "a b",
        "a# _💣🧑🏻‍💻",
        "baaaaab",
        "\x0c\x0b -]ς",
    ]
    return [f"R\t0\t{pat}\t{text}" for pat in pats for text in texts]


def fuzzy():
    r = random.Random(51)
    pairs = []
    for i in range(12000):
        word = "".join(r.choice("abcdeABCDE01._- :;/") for _ in range(r.randint(1, 40)))
        if i % 2 == 0:
            q = "".join(
                word[j]
                for j in sorted(r.sample(range(len(word)), r.randrange(1, min(9, len(word)) + 1)))
            ).lower()
        else:
            q = "".join(r.choice("abcde01._-") for _ in range(r.randint(1, 5)))
        if i % 8 == 0:
            q = r.choice(["'", "^", "!"]) + q
        if i % 21 == 0:
            q += "$"
        pairs.append((q, word))
    for q in [
        "a",
        "aa",
        "A",
        "ä",
        "café",
        "cafe",
        "café$",
        "🧑",
        "äe",
        "Ä",
        "ABC",
        "\\!",
        "foo\\ bar",
        "ß",
        "ss",
        " ",
    ]:
        for word in [
            "café",
            "cafe",
            "ß",
            "AaBbCc",
            "ÀbC",
            "Ä",
            "ä",
            "Äe",
            "👍🏿🧑🏻👩🏻‍💻",
            "¡!",
            "foo bar",
            "straße",
            "faß",
        ]:
            pairs.append((q, word))
    return [f"{q}\t{w}" for q, w in pairs]


def objects():
    rng = random.Random(818)
    cases = []
    parts = ['a','b','α','\t','e\u0301','好','1','_','2','Z','♥️','👨🏽‍🚒','/', '  ','\n','\n','\n','\r\n']
    pairs = ['()', '[]', '{}', '<>', '«»', '""', "''", '||']
    for i in range(5000):
        chunks = rng.choices(parts,k=rng.randint(0,20))
        if i%2 == 0:
            for _ in range(rng.randint(1,4)):
                lft,rgt = sorted(rng.choices(range(len(chunks)+1),k=2))
                a,b = rng.choice(pairs)
                chunks.insert(rgt,b)
                chunks.insert(lft,a)
        positions = [0]
        for c in chunks:
            positions.append(positions[-1]+len(c.encode()))
        a,b = rng.choices(positions,k=2)
        n = rng.randint(1,3)
        text = ''.join(chunks)
        for op in [rng.randrange(4),rng.randrange(4,6),rng.randrange(6,22),rng.randrange(22,24)]:
            cases.append(f'O\t{op}\t{a},{b},{n}\t{text}')
    return cases


def selections():
    rng = random.Random(918)
    cases = []
    parts = ['a','b','α','\t','e\u0301','好','1','_','2','Z','♥️','👨🏽‍🚒','/', '  ','\n','\n','\n','\r\n']
    for i in range(2000):
        text = ''.join(rng.choices(parts,k=rng.randint(0,40)))
        positions = [0]
        for c in text:
            positions.append(positions[-1]+len(c.encode()))
        fields=[]
        for _ in range(rng.randint(1,9)):
            lo = rng.randrange(len(positions))
            hi = rng.randrange(lo,min(lo+6,len(positions)))
            if rng.randrange(2): lo,hi = hi,lo
            fields.append(f'{positions[lo]},{positions[hi]}')
        params=str(rng.randrange(len(fields)))+','+';'.join(fields)
        for op in range(5):
            cases.append(f'S\t{op}\t{params}\t{text}')
    return cases


def batch(name, cases, reference):
    picker = name == "fuzzy"
    separator = b"\n" if picker else b"\0"
    data = separator.join(case.encode() for case in cases) + separator
    binary = ROOT / "build" / ("test_core_fuzzy" if picker else "test_core_parity")
    args = [binary, "--allow-files", "/", "--allow-env", "*", "--"]
    if picker:
        args.append("--indices")
    actual = subprocess.check_output(args, input=data)
    assert actual.count(separator) == len(cases), f"{name} returned a partial batch"
    wanted = EXPECTED[name]
    if reference:
        output = subprocess.check_output([reference[picker]], input=data)
        digest = hashlib.sha256(output).hexdigest()
        if output != actual:
            for i, (case, expected, received) in enumerate(
                zip(cases, output.split(separator), actual.split(separator))
            ):
                assert expected == received, (
                    f"{name} case {i} {case!r}\nHelix {expected!r}\nGoose {received!r}"
                )
        assert digest == wanted, f"{name} reference result changed to {digest}"
    got = hashlib.sha256(actual).hexdigest()
    assert got == wanted, (
        f"{name} produced {got}, expected {wanted}. Run with --reference-dir for details."
    )
    print(f"{len(cases)} {name} cases passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference-dir", type=Path, help="Cargo deps directory of a built Helix checkout"
    )
    args = parser.parse_args()
    subprocess.run(
        ["make", "build/test_core_parity", "build/test_core_fuzzy"], cwd=ROOT, check=True
    )
    with tempfile.TemporaryDirectory() as tmp:
        reference = None
        if args.reference_dir:
            from core_reference import compile_adapters

            reference = compile_adapters(args.reference_dir.resolve(), Path(tmp))
        for name, build in [
            ("wrap", wrap),
            ("movement", movement),
            ("regex", regex),
            ("unicode", unicode_properties),
            ("extended", extended),
            ("fuzzy", fuzzy),
        ]:
            batch(name, build(), reference)


if __name__ == "__main__":
    main()
