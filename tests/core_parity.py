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
MATCHER_MAPPINGS = "4d0590cfb484e67f26bf7088a3b566b856abf71ad5fa95435cf31cc587597bc2"
COMPLETION_DEBUG = "7d789bddcba8733ad471d9f50abbf8b9c7d4fa9aa50eeb1cd0bfd46388816697"
EXPECTED = {
    "sessions": "2f39e9185d23e383347922938821aa2992a68fc09cd91d2dacc9dbd4e3f46269",
    "edits": "af63638307dbefe4405a4609dd7e663e62a631f4264691f86bef3a6ffe83f58b",
    "positions": "9779db59a1e1686af8e1954d35333a79597c9310c429ea54cf0d8f758ce4a14c",
    "batches": "6fa8aef95956eaccb062d9330fe5067d459adba9b84fd27126b03d646532a6e4",
    "completion": "5bc13a885120556c665fe09587b52d912aeee638088546ff5ab39785c33f547e",
    "wrap_trace": "2e344ca39a45c71d05e469c00c803566141b34f6f18da12f054615d5990cb724",
    "class_boundaries": "7c99d8688b73c2ad7c44a4e8186f96515ada2bfddaf95408a0b26e772abdf379",
    "all_casing": "099c1b3b76a51c0fb788a0b4d7de36c6993b9a05bb8d274426a4920100fb2a40",
    "sigma_contexts": "61f4bdac53cb22d804cbe82cc02c60cc25a288da5da2d7581f5e754a46d79123",
    "wrap_unicode": "f23a53bacd4ce3cc1b8bdad905f755062da8e556643bb789906da5615e11c830",
    "wrap_pressure": "c495ce6ea6c4819bb04d1ad9385c17180231aac39826dd2a262e918aa8eba318",
    "closest": "8eb44dc5f94cee76c24d6f27b16c1d3040c720eeb2bc7d9469d9fc711b6b200a",
    "repeated": "09262c5d19c3872e9a77b6ca2bad852be98d3bf173a31a1433d73d62d636aa58",
    "large": "173e81cb152be0c273473b5a5cf65ab23b029e29ef4d8d070d1fd90e73fbe1f9",
    "captures": "32c324331fb4054c18919bb0faf68fab8103a3f6e6d6e675189e55b90eca5d4c",
    "nesting": "e3aafc6eb7f332ff6e9ca34b71e1cadf537dafefc77f2108bab2ffb378f2a9c2",
    "alternatives": "6e6aadf79e2f48f68d92912926802af44ea4c89f891608df372b0a2e7b5c8bdd",
    "grammar": "b79914af478cf9df42f055cbab91ed7103cde1519f5d271781fcd7d4832885c4",
    "boundaries": "801eaa6bd46999fd7e5fd4e45a2869834db2e4134aec51b6874fd57db7a6f40d",
    "increments": "fe2d71662bd83998c80aef26b48a910a07d8d6299e461a4032243605195e32b4",
    "casing": "7ef6a5c626bdbb2df4ae1bc887ffebe72c8e1a57457b56963c834cd91b44f779",
    "indent": "4c7f5fae01a1096252b2f8587646c4f90925f7c2da5ddeff078c5516a98c925f",
    "comments": "4b68665f5ca58dfe5e52bd1f4cca9d16a212f5110a9e1841f97250ae7f7db3af",
    "pairs": "c13ba5a876c3042b62dc96b344c41053bb5f7dc74f3db2166f38da5333473d6e",
    "selections": "74373c96b299cf8404a2ee2af976e11ba44554e1b3a79de32d752860743cf761",
    "objects": "7e996230e3224e0a91d95ee26126364339e3abab4f1cdf852234470b58115619",
    "wrap": "dc0b5b45ee07ad7f45b04d3c048755342c9cee4af97cb455abfa849bad924b08",
    "movement": "1ff0f68bb2ea88ae6fec9f25f4b6d3c6abe44684e0901fbb9ae5590054b3ba8d",
    "regex": "45fabf354957e7c8ac6edb72d1913b82a5ce8dab4913096eb139aa6afa273062",
    "unicode": "54a6f04bacb9e00395ae82c1d0f75fd4cdd5830c06ead3d7bc510a45075d287e",
    "extended": "91f5848c7e81a438440e7b2e3b892e1c6cee81ac9fb7211d17ab60b33ded4159",
    "fuzzy": "8d9268cee4b0bec2f2b0bbb381a695e0e7b63407d5902eaf04de703395309e5d",
    "prefix": "37e0cc3cd8061e120fe8aef2031b64cfe334ec593b25744b34128243a8a96ce4",
    "paths": "203b43a05b2ecf15d28a3c5032a43b7482effdbee327062b3be41119ba6a2c02",
    "ranking": "91a711a162838241e44167bdf29ce31895d61348fd092e9a4345299bc67859cd",
    "fixed": "894a46e057c1219847b109ae8bb463639950105f93a6501db8139ae87184dfc1",
    "runs": "77cef573248ad3b8b8687707ffa8a991b5fceef1beb7f3cac8249031d66e0b91",
    "classes": "7e682595bbf1fbb123be99aec722d73950fb90cbf886d014ac323ce886b6184a",
    "limits": "37667f597a5ae948e842a60263c667f75eaea63364d7071306d7f1c565023130",
}


# Keep combinations of test characters and operators grouped for readability.
# fmt: off
def wrap():
    rng = random.Random(741)
    cases = []
    for i in range(6000):
        width = rng.randint(1, 60)
        prefix = rng.choice(["", "", "", "> ", "- ", "* ", "#", "// ", "    ", "- [x] ", "\t"])
        words = [
            "a", "b", "foo", "---", "café", "f🎏o", "fa\u0301", "好", "é",
            "\x1b[31mfoo\x1b[0m", "👩🏿‍🎤", "     ", "quick", "\t", "one-two",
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
            "", "\n", "\r\n", "\n\n", "aa\n\n", " \n \n", " - ", "--", ">>", "a\n\nb",
            "\nfoo", "\n\n> foo\n> bar", "a  ", "a  b  c  ", "\t\thello  world",
            "漢字\t word", "🇮🇸 sdf", "jolly-fast-tree",
        ]:
            cases.append(f"W\t{width}\t{text}")
    return cases


def wrap_unicode():
    # textwrap pins unicode-width 0.2.0 separately from the editor's
    # display library. Exercise every differing scalar, including the
    # three-cell Khmer sign and the zero-cell soft hyphen.
    differences = [
        0xAD, 0x605, 0x70F, 0x890, 0x891, 0x8E2, 0xD4E, 0x17A4, 0x17D8, 0x2D7F,
        0xA8FA, 0x111C2, 0x111C3, 0x1193F, 0x11941, 0x11A3A, 0x11A84, 0x11A85,
        0x11A86, 0x11A87, 0x11A88, 0x11A89, 0x11D46, 0x11F02,
    ]
    rng = random.Random(12388)
    cases = []
    for cp in differences:
        for width in range(1, 13):
            for word in ["a{x}bc", "{x}{x}", "{x}漢", "a{x}b{x}c{x}d{x}"]:
                text = "ab " + word.format(x=chr(cp)) + " e fg"
                cases.append(f"W\t{width}\t{text}")
    ordinary = ["a", "foo", "aé", "漢字", "é", "🐉", "👩‍❤️‍💋‍👨", "a\tb", "abc", "aa", " "]
    colored = [
        "\x1b[31mred\x1b[0m", "\x1b[31", "\x1b]link here\x07", "\x1b]url;x\x1b\\",
        "abc\x1b", "\x1b[2 K", "\x1b]long description\x1b\\", "a\x1bñ", "\x1b[",
    ]
    while len(cases) < 8192:
        if len(cases) < 6144:
            special = [chr(rng.choice(differences)) for _ in range(8)]
        else:
            special = colored
        words = [
            "".join(rng.choices(ordinary + special, k=rng.randint(1, 4)))
            for _ in range(rng.randint(1, 10))
        ]
        prefix = rng.choice(["", "", "  ", "* ", "// ", "> ", "- "])
        text = prefix + " ".join(words) + rng.choice(["", "", "\n", "\r\n"])
        cases.append(f"W\t{rng.randint(1, 28)}\t{text}")
    return cases


def wrap_trace():
    # Cross 64-bit trace boundaries in both directions. Vary the first
    # and continuation widths independently, including a prefix wider
    # than the line and a zero-width control at a candidate boundary.
    rng = random.Random(543687)
    cases = []
    prefixes = ["", "> ", " " * 7, "# " * 11, "---    ", "/", " " * 64]
    atoms = ["a", "x", "\t", " ", "   ", "á", "🔥", "漢字", "·", "Ω", "\x1b[31m", "\u034f"]
    for i in range(4096):
        size = rng.choice([62, 63, 64, 65, 66, 126, 127, 128, 129, 130, 256, 511])
        width = rng.choice([0, 1, 2, 4, 8, 63, 64, 65, 126, 127, 128, 129, rng.randint(1, size)])
        initial = rng.choice(prefixes)
        prefix = rng.choice(prefixes)
        if i % 4:
            body = "".join(rng.choices(atoms,k=size))
        else:
            body = rng.choice(["x", "a ", "v\t", "x\u034f", "漢"])*size
        text = initial + body
        if i % 3:
            text += rng.choice(["\n", "\r\n"]) + prefix + rng.choice(["x", "word ", "α", " "])*size
        text += rng.choice(["", "", "\n", "   ", "\r\n"])
        cases.append(f"W\t{width}\t{text}")
    return cases


def wrap_pressure():
    rng = random.Random(772291)
    cases = []
    words = [
        "a", "bc", "d" * 27, "xx", "ǎí", "\t", "á", "\u034f", "\x1b[31mfoo\x1b[0m",
        "𝔸🔥", "\x1b]link here\x07", "a\u00adb", "\u17d8", "aᇿf", "漢字", ".",
    ]
    for i in range(120):
        size = rng.randint(1090, 5096)
        prefix = rng.choice(["", "", "    ", "- ", "> ", "// "])
        indent = rng.choice(["", "  ", "// ", "> "])
        rows = [prefix + " ".join(rng.choices(words, k=size))]
        if i % 2:
            rows.append(indent + " ".join(rng.choices(words, k=size // 3)))
        text = rng.choice(["\n", "\r\n"]).join(rows) + rng.choice(["", "  ", "\n", "\r\n"])
        width = rng.choice([0, 1, 5, 23, 80, 90, 101, 173, 202, 4000, 10000])
        cases.append(f"W\t{width}\t{text}")
    return cases


def movement():
    rng = random.Random(741)
    cases = []
    for i in range(5000):
        parts = rng.choices(
            [
                "a", "b", "α", "\t", "e\u0301", "好", "1", "_", "2", "Z", "♥️",
                "👨🏽‍🚒", "!", "/", " ", "  ", "\n", "\n", "\r\n",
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
        "a", "b", "c", "A", "[ab]", "[a-z]", "[^b]", ".", r"\b", r"\B", r"\d", r"\w",
        r"\s", "^", "$", "α", "好", r"\pL", r"\p{Letter}", r"\P{ASCII}", r"[[:alnum:]]",
        "(a?)", "(a+b?)", "(a|ab|b)", "(?:a|)", "(?:|a)", "(.*)", "(.*?)", "(ab)",
        "[a-z&&[^b]]",
    ]
    opts = ["", "*", "+", "?", "*?", "+?", "{0,3}", "{1,2}", "{2,}", "{0,1}?"]
    texts = [
        "", "a", "aab", "aabc", "aa aaa", "Aa😀 αα a\n好 好", "a\r\nb\r\n", "_abc 11\nαé",
        "a\rbb\nb", "🔥t", "caba", "\r\n\r\n", "bbabbab", "aba🧑🏻‍💻ab",
    ]
    patterns = [
        r"(?i)ss", r"(?i)ſ", r"(?i)k", r"\b{start}", r"\b{end-half}", r"\b{start-half}",
        r"\b{end}", r"(?i:α+)", r"(?-u:\b)", r"(?-u:\w+)", r"[a-z~~a-c]", r"(\w+\s*)*",
        r"((a?)*)", r"(a?)*", r"((a*)*)*", r"(a*)+", r"(a+?)*", r"(a|b)+", r"a{,2}",
        r"\p{Greek}", r"\p{Scx=Greek}",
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


def alternatives():
    # Selection searches combine escaped fragments with independently
    # enabled word boundaries. Vary order, prefix length and fold width.
    rng = random.Random(310177)
    entries = [
        "a", "b", "A", "c", "aa", "ab", "ba", "ca", "aba", "abca", "bc", "B",
        "aaa", "aaba", "aaaa", "aaab", "baaa", "abcd", "bcd", "K", "Ks", "ſk",
        "s", "Ss", "k", "sk", "Σ", "ς", "σΣ", "σ", "🍣", "图", "你", "α", "Σς",
        "ﬀ", "Å", "Å", "Å", "é", "𐐒", "𐐺", "!", "_", "-", " ", ".", "1",
        "foo", "foo1", "F", "file-001", "file-002", "file",
    ]
    samples = [
        "", "foo foo1 foox foo_aaa", "aaabca aaba baa abca", "AaAbbaaabbaababaaabaab",
        "a\nb\r\naK ſk", "é🍣 ΣΣΣσς", "aaabbaaabbbbaaaccAABBCC", "ΣςσÅ👩‍💻🙂foo",
        "KKssſΣςσ SSK SK", "a foo1.file-001 file-001file-002",
    ]
    cases = []
    boundary = ["", r"\b", r"\b"]
    for i in range(4096):
        labels = rng.choices(entries[:rng.choice([19, len(entries)])], k=rng.randint(2, 10))
        text = rng.choice(samples) if i % 2 == 0 else "".join(rng.choices(labels + [" ", "..", "\n"], k=24))
        arms = [s.replace(".", r"\.") for s in labels]
        if i % 5 == 1:
            arms = [r"\b" + s + r"\b" for s in arms]
        if i % 5 == 2:
            arms = [rng.choice(boundary) + s + rng.choice(boundary) for s in arms]
        pattern = "|".join(arms)
        if i % 5 == 3:
            pattern = r"\b(?:" + pattern + r")\b"
        if i % 5 == 4:
            pattern = "(?:" + pattern + ")" + rng.choice(["a", "b", "a{1}", "s", "S", "é"])
        flags = rng.choice(["", "(?i)", "(?i)", "(?-u)", "(?i-u)"])
        cases.append(f"R\t{i % 2}\t{flags}{pattern}\t{text}")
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
        "a++", "a**", "a?+", "a+?+", "a{1,2}*", "a???", "a{2,3}{1,2}", "((a?)+?)*", "a++b",
        "a*+b", "a?{0,3}", "(?-u:.)", "(?-u:[^abc])", "(?-u:[^a-z&&[a]])", "(?-u:é)",
        "(?-u:[é])", "(?-u:\\D)", "(?-u:\\b)", "(?-u:\\B)", "(?-u:\\W)", "(?-u:\\S)",
        "(?-u:\\xFF)", "(?-u:\\x{ff})", "(?-u:\\u00ff)", "(?-u:[[:^ascii:]])",
        "(?i)[a-z]+", "(?i)[a-ſ]+", "(?i)[^ςσ]+", "(?i)[K]+", "(?i)\\P{ASCII}+",
        "(?i)\\p{Lu}+", "(?i)\\p{ASCII}+", "(?i)\\p{Greek}", "(?i)\\w+", "(?i)\\W+",
        "(?i:[[:upper:]])", "(?i)[a-z&&[^b-d]]+", "(?i)[A-Z--[c]]+", "\\p{IsGreek}",
        "\\p{sc!=Greek}", "\\p{gc=Any}", "\\p{gc=ASCII}", "\\p{White_Space}",
        "\\p{gc=Assigned}", "(?x) a #hey\n b", "[a[b]c]+", "[]]", "[--]", "[a&&]", "[a~~]",
        "[a--]", "[&&]", "[a-z&&b-d]", "[[:^alpha:]]", "[[:word:]]", "(?:(?i)a(?-i:bc))",
        "(?ii)a", "(?i-i)a", "(?i-)a", "(?-i)a", "(?i:abc)", "(?-x:a\\ b)", "a{foo}",
        "a{}", "a{,3}", "a{1,}", "a{1, 3}", "a{ 1, 3 }", "\\<a", "a\\>", "\\b{start}a",
        "a\\b{end}", "\\b{start-half}", "\\b{end-half}", "(?sR).+", "(?s).*?", "(?-m)^.*$",
        "\\R", "\\e", "\\Z", "\\q", "\\!", "\\@", "\\_", "\\0", "\\#",
        "^(?<n>[a-zA-Z]+) (?P<x>\\w+)$", "(?P<a>a)(?P<a>b)", "(?P<é>é)", "(?<0>a)",
        "(?<.a>b)", "(?<a.b>c)", "(?P<a[1]>c)", "(?P<a_1>c)", "(?:^|$)+", "(a*)*",
        "(a?){3,}", "(a|aa)+", "(?:a|ab)+b", "(.*?)+", "(.*?)+$", "(a*?)?b", "(?:a?|b)*",
        "(a?)*?", "((a?|b)*)*",
    ]
    texts = [
        "", "a", "aaa", "aab", "abcde0a", "abc !©ß", "ΣσςßſKÅ", "\r\na\r\n", "_a╦é.",
        "a b", "a# _💣🧑🏻‍💻", "baaaaab", "\x0c\x0b -]ς",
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
        "a", "aa", "A", "ä", "café", "cafe", "café$", "🧑", "äe", "Ä", "ABC", "\\!",
        "foo\\ bar", "ß", "ss", " ",
    ]:
        for word in [
            "café", "cafe", "ß", "AaBbCc", "ÀbC", "Ä", "ä", "Äe", "👍🏿🧑🏻👩🏻‍💻", "¡!",
            "foo bar", "straße", "faß",
        ]:
            pairs.append((q, word))
    # Keep case-sensitive anchors, escaped Unicode atoms and the
    # class-sensitive folding in Nucleo's matrix covered separately.
    for q in ["^Ab","Ab$","^Ab$","!^Ab","!Ab$","'Ab","^Äb","Äb$",
              r"é\ a",r"'é\ a",r"é\q","ǆäσ", "źİé$"]:
        for word in ["Ab","Abc","cAb"," Ab ","Äbc","cÄb","é a",r"é\ a",r"é\\q",
                     "ǆä界$'0ςσ", "ǆäς","^äAλ$.,/bźİé"]:
            pairs.append((q, word))
    # Nucleo's matrix fit depends on both the prefiltered width and
    # character representation. Probe each side of the allocation limit.
    # The first occurrence has a gap and the last is a contiguous match.
    for n, ascii_limit, unicode_limit in [
        (2, 11093, 8874), (3, 10241, 8320), (4, 9510, 7832), (7, 7834, 6659),
        (12, 6059, 5332), (16, 5132, 4601), (20, 4453, 4048), (24, 3935, 3616),
        (32, 3197, 2984), (36, 2844, 2746), (48, 2133, 2133), (50, 2048, 2048),
        (52, 1969, 1969), (54, 1896, 1896), (60, 1706, 1706), (90, 1137, 1137),
        (120, 853, 853), (168, 609, 609), (212, 483, 483),
    ]:
        q = "a" + "b" * (n - 2) + "z"
        first = q[0] + "x" * 10 + q[1:]
        for marker, limit in [("x", ascii_limit), ("界", unicode_limit)]:
            for width in [limit - 1, limit, limit + 1]:
                part = first + marker + "y" * (width - len(first) - n - 2) + "/" + q
                pairs.append((q, part))
                pairs.append((q, "x" * 47 + part + "u" * 503))
    return [f"{q}\t{w}" for q, w in pairs]


def ranking():
    # Each query acts on the last completed result, including new rows
    # supplied with the query. Verify (possibly duplicate) original IDs.
    r = random.Random(3861)
    roots = ["src", "tests", "old", "A", "A", "foo bar", "café", "cafe", "猫"]
    names = ["app", "main", "app_test", "É", "a", "📚", "👩🏻‍💻", "file", "FooBar", "foo"]
    ext = [".goose", ".rs", ".rs:42", ".rs:8", ".txt", ""]
    queries = ["", "s", "sr", "src", "src f", "src fo", "src foo", "src foo !test",
               "src foo !tests", "f", "fo", "foo", "foo$", "foo$x", "!", "!f", "!fo",
               "!foo", "!foox", "c", "ca", "caf", "café", "café m", "ca", "c", ""]
    while len(queries) < 1024:
        word = r.choice(roots + names + ext)
        query = r.choice(["", "", "!", "'", "^", "a !", ".rs ", "app "]) + word
        query += r.choice(["", "", "", "$"])
        queries.extend(query[:end] for end in range(1, len(query) + 1))
        queries.extend([query, query[:-1], ""])
    cases = []
    for i, query in enumerate(queries[:1024]):
        count = 600 if i == 0 else r.choice([0, 0, 0, 0, 1, 2, 5])
        labels = [r.choice(roots) + "/" + r.choice(names) + r.choice(ext) for _ in range(count)]
        cases.append(query + "\t" + "\t".join(labels))
    return cases


def completion_scores():
    # The completion menu builds one literal fuzzy atom even for mixed
    # case, spaces and punctuation with special meaning in picker patterns.
    rng = random.Random(60823)
    examples = []
    queries = ["", "c", "C", "foo Bar", "A B", "a\\ b", "a!", "!x", "X$", "^X", "'X", "foo::",
               "AZ", "aZ", "ä", "Ä", "ǅ", "Ša", "Σ", "ς", "σ", "ŉ", "İ", "ı", "I", "K", "ß", "ẞ",
               "ł", "é", "É", "é", "Ｅ", "α", "Φ", "下", "が", "🇯🇵", "👍🏾", "👩‍💻", "०", "क्ष"]
    for query in queries:
        for label in queries + [" foo Bar ", "ab", "AAZZ", "xX", "AßßZ", "éÉva", "Åİ", "äaA", "AΒΣÉa", "🐈foo::"]:
            examples.append(query + "\t" + label)
    groups = ("abcdABCD01_. /:-$", "aébñöeÉßçÀ௨çŁźĐkİıÜÄẞæ", "ςσΣαάλχΤπЖяЯбĹǅ",
              "東京関数名変換値測試候補試験平仮名かな", "₀₁₂ⅣＡＢＣｆｉﬀﬁᾀÅK",
              ["x", "é", "́", "c", "🧑‍🍳", "🧑", "🏽", "🇯🇵", "🇺", "😀", "ب", "م", "क्ष", "क", "्", "각"])
    for i in range(24000):
        pool = groups[i % len(groups)]
        label = list(rng.choices(pool, k=rng.randrange(1, 42)))
        if i % 4:
            n = rng.randint(1, min(len(label), 9))
            query = "".join(label[j] for j in sorted(rng.sample(range(len(label)), n)))
            if i % 4 == 2:
                query = query.upper()
        else:
            query = rng.choice(queries)
        examples.append(query + "\t" + "".join(label))
    return examples + completion_controls() + completion_mixed()


def completion_controls():
    cases = []
    for c in ("\v", "\f", "\r", "\x1b", "\x7f", "\u0085", "\u00a0", "\u2007"):
        for prefix in ("", "b", "foo", "a/", "π", "aé", "ab ", "\v"):
            for name in ("", "a", "ABC", "é", "0", "ΑΒ", "示例", "é", "c🏽"):
                for q in (c, "a", "A", "B", "aB", "abc", "foo", c + name, prefix + name):
                    label = prefix + c + name
                    if label.endswith("\r"):
                        label += "x"
                    cases.append(q + "\t" + label)
    return cases



def completion_mixed():
    rng = random.Random(990118)
    groups = [
        "aáÁbΣςσὰΦψßİiẞſKＫkjǅǆđŁĺĹ", "ABCDEFxyiq0123^!\\$!#*_-+../:!", "abc/\v\f: .",
        ["a", "b", "c", "x", "E", "é", "Â", "́", "️", "👍", "👩🏼‍⚕️", "🇯🇵", "🇮", "भ", "ⴰ", "ㇰ", "漢"],
        ["a\u0301", "b", "A", "́", "ĉ", " C️", "D🏿", "e", "X", "y", "c"],
        "ÖĐẞÄÉÜÏĖĀáÍÓŚŁŊΨαεΛεİıㄅㄎ亨ßéåçčKAeÔ", "αάβαΣςσβςαΐΰΣΠΣΣσφΤĹÉχЖΙİΞ",
        ["x", "क", "्", "ष", "\u200d", "\u200c", "a", "ি", "ನ", "ನು", "ಭ", "ೊ", "ಆ", "ಕೋಟೆ", "ಿರ", "ನಾ", "ಾ"],
    ]
    cases = []
    for i in range(96000):
        pool = groups[i % len(groups)]
        label = rng.choices(pool, k=rng.randint(1, 63))
        size = rng.randint(1, min(11, len(label)))
        if (i // len(groups)) % 5 == 1:
            query = "".join(rng.choices(pool, k=size))
        else:
            query = "".join(label[j] for j in sorted(rng.sample(range(len(label)), size)))
        if rng.random() < 0.54:
            query = query.upper()
        cases.append(query + "\t" + "".join(label))
    return cases



def prefix_fuzzy():
    cases = fuzzy()
    rng = random.Random(76545)
    for _ in range(4096):
        query = "".join(rng.choices("abca bB", k=rng.randint(1, 7)))
        label = "".join(rng.choices("aabc AB-.αét", k=rng.randint(1, 25)))
        cases.append(f"{query}\t{label}")
    return cases


def objects():
    rng = random.Random(818)
    cases = []
    parts = [
        "a", "b", "α", "\t", "e\u0301", "好", "1", "_", "2", "Z", "♥️", "👨🏽‍🚒", "/", "  ",
        "\n", "\n", "\n", "\r\n",
    ]
    pairs = ["()", "[]", "{}", "<>", "«»", '""', "''", "||"]
    for i in range(5000):
        chunks = rng.choices(parts, k=rng.randint(0, 20))
        if i % 2 == 0:
            for _ in range(rng.randint(1, 4)):
                lft, rgt = sorted(rng.choices(range(len(chunks) + 1), k=2))
                a, b = rng.choice(pairs)
                chunks.insert(rgt, b)
                chunks.insert(lft, a)
        positions = [0]
        for c in chunks:
            positions.append(positions[-1] + len(c.encode()))
        a, b = rng.choices(positions, k=2)
        n = rng.randint(1, 3)
        text = "".join(chunks)
        for op in [
            rng.randrange(4),
            rng.randrange(4, 6),
            rng.randrange(6, 22),
            rng.randrange(22, 24),
        ]:
            cases.append(f"O\t{op}\t{a},{b},{n}\t{text}")
    return cases


def closest_pairs():
    # A mixed nesting stack decides which close to consider. The lookup
    # of its opening then tracks only its own bracket type. Include many
    # unbalanced inputs and the fork's special case at byte zero.
    rng = random.Random(38491)
    cases = []
    atoms = [
        "a", "π", "é", "🙂", "α", " ", ",", "]", "[", "(", ")", "{", "}", "»", "«",
        "」", "「", "‘", "’", "“", "”", "（", "）", "<", ">", "\n", "\r\n",
    ]
    for i in range(50000):
        text = "".join(rng.choices(atoms, k=rng.choice([6, 8, 12, 16, 24, 48])))
        points = [0]
        for c in text:
            points.append(points[-1] + len(c.encode()))
        a = rng.randrange(len(text) + 1)
        if i % 7 == 0:
            a = 0
        b = min(len(text), a + rng.choice([0, 1, 1, 1, 2, 3, 7, 9]))
        if i % 5 == 1:
            a, b = b, a
        n = rng.choice([1, 1, 1, 2, 3, 4])
        cases.append(f"O\t{22 + i % 2}\t{points[a]},{points[b]},{n}\t{text}")
    return cases


def selections():
    rng = random.Random(918)
    cases = []
    parts = [
        "a", "b", "α", "\t", "e\u0301", "好", "1", "_", "2", "Z", "♥️", "👨🏽‍🚒", "/", "  ",
        "\n", "\n", "\n", "\r\n",
    ]
    for i in range(2000):
        text = "".join(rng.choices(parts, k=rng.randint(0, 40)))
        positions = [0]
        for c in text:
            positions.append(positions[-1] + len(c.encode()))
        fields = []
        for _ in range(rng.randint(1, 9)):
            lo = rng.randrange(len(positions))
            hi = rng.randrange(lo, min(lo + 6, len(positions)))
            if rng.randrange(2):
                lo, hi = hi, lo
            fields.append(f"{positions[lo]},{positions[hi]}")
        params = str(rng.randrange(len(fields))) + "," + ";".join(fields)
        for op in range(5):
            cases.append(f"S\t{op}\t{params}\t{text}")
    return cases


# Lone regional indicators, prepended marks, joiners and control characters
# make graphemes of uneven size, and CR, NEL and U+2028 end no line here.
UNEVEN = [
    "a", "b", "Z", "1", "_", "α", "Σ", "ǅ", "好", "ｱ", "e\u0301", "\u0301", "\u200b", "\u200d",
    "\ufe0f", "♥️", "👨🏽‍🚒", "🇫🇷", "🇫", "\u1100", "\u1161", "각", "\u0600", "क्षि", "\u00ad",
    "\ufeff", " ", "  ", "\t", "\u00a0", "\u3000", "\u2028", "\v", "\f", "\x85", "\r", "\n",
    "\n", "\r\n", "!", "-", "(", ")", "\x01", "\U000e0001", "ำ",
]


def positions():
    rng = random.Random(5108)
    planes = [(32, 0x3000), (0x300, 0x370), (0x3000, 0xD800), (0xE000, 0x10000), (0x10000, 0x20000),
              (0x1F000, 0x1FB00), (0x1F3FB, 0x1F400), (0x200D, 0x200E), (0xFE0E, 0xFE10), (0xE0000, 0xE0200)]
    cases = []
    for i in range(4000):
        text = "".join(rng.choices(UNEVEN, k=rng.randint(0, 25)))
        if i % 2:
            text = "".join(chr(rng.randrange(*rng.choice(planes))) for _ in range(rng.randint(1, 10)))
        at = len(text[: rng.randint(0, len(text))].encode())
        rows = text.count("\n") + 1
        row = rng.randrange(rows)
        past = rng.choice([row, row, rows, rows + 4])
        for op, a, b in [(0, 0, 0), (1, at, 0), (2, row, rng.randrange(12)), (3, past, rng.randrange(12)),
                         (4, past, rng.randrange(20)), (5, rng.randrange(3), rng.randrange(3))]:
            cases.append(f"Q\t{op}\t{a},{b}\t{text}")
    return cases


def edits():
    # Adjacent edits form one replacement, whether they arrive in order or
    # not. That decides which cursors stay inside the inserted text.
    rng = random.Random(5109)
    words = ["a", "b", "ab", "α", "好", "é", ".", "-", "\n", "\r\n", "\r", "e\u0301", "\u0301", " "]
    uneven = [c for c in UNEVEN if c != "\x01"]
    cases = []
    for i in range(20000):
        alphabet = rng.choice([uneven, uneven, words, ["a"], ["a", "b", "好"], ["a", "."]])
        text = "".join(rng.choices(alphabet, k=rng.randint(0, 16)))
        places = [len(text[:k].encode()) for k in range(len(text) + 1)]
        last = len(text)
        changes = {}
        at = 0
        for _ in range(rng.randint(1, 5)):
            start = min(last, at + rng.choice([0, 0, 0, 1, 2, 5]))
            at = min(last, start + rng.choice([0, 0, 1, 2, 3, 5]))
            insert = "".join(rng.choices(words, k=rng.choice([0, 1, at - start, at - start, 2, 3])))
            changes.setdefault(start, []).append((f"{places[start]}:{places[at]}", insert))
        order = list(changes)
        if i % 3 == 0:
            rng.shuffle(order)
        batch = [change for start in order for change in changes[start]]
        points = ",".join(str(rng.choice(places)) for _ in range(6))
        ranges = []
        for _ in range(rng.randint(1, 4)):
            a = rng.randint(0, last)
            b = min(last, a + rng.choice([0, 1, 1, 2, 4]))
            a, b = rng.choice([(a, b), (b, a)])
            ranges.append(f"{places[a]},{places[b]}")
        code = ";".join(place for place, _ in batch) + f"|{points}|0,{';'.join(ranges)}"
        cases.append(f"T\t0\t{code}\t" + "\x01".join([text, *(insert for _, insert in batch)]))
    return cases


def sessions():
    # Type into, delete and leave the placeholders of a snippet, also while
    # unrelated edits move it and another snippet expands inside. Only the
    # first tabstop of each list contains others. The fork can lose track of
    # parents otherwise, and a definition it discards has no selection.
    rng = random.Random(5110)
    nested = ["", "", "${1:f ${4:ch}}", "${2:${5:x} y}", "${3:$1}", "${2:a${1:b}}"]
    flat = ["a", "foo", " ", "\n", "\n  ", "$0", "$1", "$2", "$3", "${1:foo}", "${2:b}", "${3:}", "${1|x,y|}", "(", ")"]
    cases = []
    for i in range(20000):
        text = "".join(rng.choices(["a", "b", " ", "\n", "  ", "(", ")"], k=rng.randint(0, 10)))
        starts = sorted({rng.randint(0, len(text)) for _ in range(rng.choice([1, 1, 2, 3]))})
        inner = i % 3 == 0
        first = "" if inner else rng.choice(nested)
        ops = ["I" + first + "".join(rng.choices(flat, k=rng.randint(1, 6)))]
        for _ in range(rng.randint(1, 7)):
            edit = f"R{rng.randrange(200)}," + rng.choice(["0,q", "0,zz", "1,", "2,", "4,"])
            ops.append(rng.choice(["N", "N", "N", "P", "D", "Tx", "Tyz", "T(", edit]))
            if inner and rng.randrange(4) == 0:
                ops.append("I" + "".join(rng.choices(flat, k=rng.randint(1, 5))))
                inner = False
        cases.append(f"N\t0\t{','.join(map(str, starts))}\t" + "\x01".join([text, *ops]))
    return cases


def batches():
    # Many cursors share one scan. Each must end up where it would alone.
    rng = random.Random(5107)
    brackets = ["(", ")", "[", "]", "{", "}", "<", ">", "«", "»", '"', "'", "|", "a", "好", " ", "\n"]
    alphabets = [UNEVEN, UNEVEN, brackets, ["(", ")", "a"], ["a", " ", "\n"], ["\n", "\r\n", "a"]]
    cases = []
    for _ in range(20000):
        text = "".join(rng.choices(rng.choice(alphabets), k=rng.randint(0, 40)))
        positions = [0]
        for c in text:
            positions.append(positions[-1] + len(c.encode()))
        fields = []
        for _ in range(rng.randint(1, 10)):
            lo = rng.randrange(len(positions))
            hi = min(lo + rng.choice([0, 0, 1, 1, 1, 2, 5]), len(positions) - 1)
            if rng.randrange(2):
                lo, hi = hi, lo
            fields.append(f"{positions[lo]},{positions[hi]}")
        # A closer at the start can pair with itself, which docs/core.md covers.
        op = rng.randrange(66 if text[:1] in (")", "]", "}", ">", "»") else 67)
        cases.append(f"B\t{op}\t{rng.choice([1, 1, 1, 2, 3, 7])},0,{';'.join(fields)}\t{text}")
    return cases


def comments():
    rng = random.Random(919)
    cases = []
    for i in range(2000):
        chunks = []
        selections = []
        pos = 0
        for line in range(rng.randint(1, 7)):
            start = pos
            indent = rng.choice(["", "  ", "\t", " \t ", "\u2002"])
            body = rng.choice(
                [
                    "//", "// a", "//b", "/// hello", "1", "α", "é", "👩🏻‍💻",
                    "§", "§ b", "§c", "e\u0301", "", "   ", "/* ff */",
                    "/** a*/", "<!-- a -->", "/**/", "/* */",
                ]
            )
            eol = rng.choice(["\n", "\r\n"])
            chunks.append(indent + body + eol)
            pos += len(chunks[-1].encode())
            if rng.randrange(3):
                selections.append((start, pos))
        if not selections or i % 3 == 0:
            selections = [(0, pos)]
        if rng.randrange(2):
            selections = [(b, a) for a, b in selections]
        if i % 7 == 0:
            selections.append((pos, pos))
        text = "".join(chunks)
        params = "0," + ";".join(f"{a},{b}" for a, b in selections)
        for op in range(4):
            cases.append(f"C\t{op}\t{params}\t{text}")
    return cases


def pairs():
    rng = random.Random(921)
    cases = []
    parts = [
        "a", "b", "α", "\t", "e\u0301", "好", "1", "_", "2", "Z", "♥️", "👨🏽‍🚒", "/", " ",
        "\n", "\r\n", "'", '"', "(", ")", "[", "]", "{", "}",
    ]
    for i in range(6000):
        chunks = rng.choices(parts, k=rng.randint(0, 20))
        at = rng.randrange(len(chunks) + 1)
        if i % 2 == 0:
            a, b = rng.choice(["''", '""', "[]", "()", "{}"])
            middle = [a, b] if i % 4 == 0 else [a, " ", " ", b]
            chunks[at:at] = middle
            at += len(middle) // 2
        chunks.append("\n")
        positions = [0]
        for c in chunks:
            positions.append(positions[-1] + len(c.encode()))
        a = positions[at]
        b = positions[at + 1]
        if rng.randrange(4) == 0:
            a = positions[rng.randrange(at + 1)]
        if rng.randrange(2):
            a, b = b, a
        text = "".join(chunks)
        for op in [0, ord(rng.choice("(){}[]'\" \t"))]:
            cases.append(f"P\t{op}\t{a},{b}\t{text}")
    return cases


def increment_boundaries():
    # Keep asymmetric limits of the signed decimal and unsigned radix paths.
    # Repeated separators can survive a carry, borrow, or change of sign.
    rng = random.Random(4809)
    amounts = [
        -(2**63), -(2**63) + 1, -(2**32) - 1, -(2**32), -10001, -999, -12, -2, -1,
        0, 1, 2, 13, 999, 10001, 2**32, 2**32 + 1, 2**63 - 2, 2**63 - 1,
    ]
    edges = [2**n + d for n in (0, 31, 32, 63, 64, 95, 96, 127, 128) for d in (-1, 0, 1)]
    cases = []
    for i in range(22528):
        radix = rng.choice(["x", "X", "b", "o", "d", "d"])
        value = rng.choice(edges) if i % 2 else 10 ** rng.randrange(1, 39) + rng.randrange(-5, 6)
        digits = format(value, radix).zfill(rng.randrange(1, 84))
        size = rng.randint(1, 12)
        width = rng.randint(1, 5)
        groups = [digits[j : j + size] for j in range(0, len(digits), size)]
        number = groups[0]
        for group in groups[1:]:
            number += "_" * (width if i % 3 else rng.randrange(7)) + group
        sign = rng.choice(["+", "-", "", "", ""]) if radix == "d" else rng.choice(["", "", "+"])
        prefix = "" if radix == "d" else "0" + radix.lower()
        number = prefix + sign + rng.choice(["", "", "_", "___"]) + number
        cases.append(f"I\t{rng.choice(amounts)}\t{number}")
    # Midnight and the minimum/maximum chrono time delta for each unit.
    formats = [
        "0000-01-01", "0000/02/29", "9999-12-31", "Sat Jan 01 2000", "Fri Jan 01 2000",
        "01-Jan-2000", "1999 Dec 31", "Feb 29, 2000", "Feb 29, 1900", "11:59 AM",
        "11:59:59 pm", "12:00 am", "12:00:00 PM", "00:00", "23:59", "23:59:59",
        "23:59:60", "00:01 am", "00:59:59 pm", "24:00", "0000/01/01 00:01",
        "9999-12-31 23:59:59", "2000-02-29 12:00", "2024/01/01 00:01:02",
    ]
    limits = [
        1440, 365, 366, 36524, 146097, 100000000,
        (2**63 - 1) // 60000, (2**63 - 1) // 86400000,
    ]
    amounts += [s * n + d for n in limits for d in (-1, 0, 1) for s in (-1, 1)]
    for text in formats:
        cases.extend(f"I\t{amount}\t{text}" for amount in amounts)
    return cases


def increments():
    rng = random.Random(935)
    cases = []
    for i in range(2000):
        amount = rng.choice([1, -1, 100, -999, 1234567, -1234567, 2**40, -(2**40)])
        if i % 4 == 0:
            date = f"{rng.randint(0, 9999):04}-{rng.randint(0, 13):02}-{rng.randint(1, 32):02}"
            time = f"{rng.randint(0, 24):02}:{rng.randint(0, 60):02}"
            value = rng.choice(
                [date, time, f"{date} {time}", f"{date.replace('-', '/')} {time}:59"]
            )
        else:
            width = rng.randrange(1, 130)
            number = rng.getrandbits(width)
            base = rng.choice(["x", "X", "b", "o", "d"])
            prefix = {"x": "0x", "X": "0x", "b": "0b", "o": "0o", "d": rng.choice(["-", "", "+"])}[
                base
            ]
            digits = format(number, base).zfill(rng.randrange(1, 20))
            size = rng.randint(1, 5)
            sep = rng.choice(["", "_", "__"])
            value = (
                prefix
                + sep.join(digits[::-1][j : j + size] for j in range(0, len(digits), size))[::-1]
            )
        cases.append(f"I\t{amount}\t{value}")
    return cases


def scalar_chunks():
    # The wire format reserves NUL as the record separator. Skip it
    # and the surrogate range, which does not encode Unicode scalars.
    for start in range(0, 0x110000, 1024):
        if not 0xD800 <= start < 0xE000:
            yield range(max(1, start), start + 1024)


def all_casing():
    cases = []
    for chunk in scalar_chunks():
        text = "".join(map(chr, chunk))
        cases.extend(f"K\t{op}\t{text}" for op in range(4))
    return cases


def sigma_contexts():
    # Context-sensitive lowercase checks both cased letters and
    # case-ignorable characters on either side of capital sigma.
    cases = []
    for chunk in scalar_chunks():
        text = " ".join(f"A{chr(c)}Σ{chr(c)}" for c in chunk)
        cases.append(f"K\t2\t{text}")
    return cases


def casing():
    rng = random.Random(935)
    cases = []
    parts = [
        "a", "b", "α", "\t", "e\u0301", "好", "1", "_", "2", "Z", "♥️", "👨🏽‍🚒", "/", " ",
        "\n", "\r\n", "ß", "ǅ", "Σ", "ς", "σ", "İ", "Ł", "ſ", "K", "Å", "ǆ", "ﬃ", "ﬁ", "º",
    ]
    for _ in range(500):
        text = "".join(rng.choices(parts, k=rng.randint(0, 50)))
        for op in range(4):
            cases.append(f"K\t{op}\t{text}")
    return cases


def indent():
    rng = random.Random(937)
    cases = []
    for i in range(2000):
        lines = []
        unit = rng.choice(["\t", " ", "  ", "   ", "    ", "        "])
        for _ in range(rng.randint(1, 24)):
            indent = unit * rng.randint(0, 3)
            if rng.randrange(4) == 0:
                indent += rng.choice(["\t", "   ", "\u2002", " \t", " " * 257])
            lines.append(indent + rng.choice(["x", "α", "", ""]))
        eol = rng.choice(["\n", "\r\n"])
        text = eol.join(lines) + rng.choice(["", eol])
        cases.append(f"D\t0\t{text}")
    return cases


def fixed_literals():
    # Include partial overlaps, Unicode folds of varying UTF-8 widths,
    # adjacent line endings and independent word boundaries at each end.
    rng = random.Random(4377)
    letters = [
        "σ", "Σ", "ς", "K", "k", "ſ", "s", "É", "é", "Ā", "ā", "ß", "ẞ", "界",
        "?", "α", "a", "A", ".", " ", "/", "👩🏻‍💻", "\u0301", "\r", "\n", "_", "中", "!",
    ]
    targets = [
        "α", "é", "k", "s", "σ", "ς", "界", "Ā", "ẞ", "👩🏻‍💻", "αΣ", "αẞ", "kś",
        "kſ", "ßſ", "é/", "ss", "aaa", "aA", "KK", "a界z", "αα", "éKé", "ſßΣ",
        "é́", "é\né", "中", "σ.", "ααα", "ßß", "α-", "é-é",
    ]
    cases = []
    for i in range(5000):
        lit = rng.choice(targets)
        head, tail = [rng.choice(["", r"\b"]) for _ in range(2)]
        prefix = rng.choice(["(?i)", "(?i)", "(?i)", "(?i-u)", "(?-i)", ""])
        pattern = prefix + head + lit.replace(".", r"\.") + tail
        begin = lit[:max(1, len(lit) - 1)] * rng.randint(0, 7) + lit
        middle = "".join(rng.choices(letters, k=rng.randint(1, 30)))
        text = " ".join((begin + middle, lit, lit.upper(), lit.lower()))
        cases.append(f"R\t{i % 2}\t{pattern}\t{text}")
    return cases


def regex_classes():
    # Compare folded properties, nested unions and binary set operations
    # across UTF-8 byte lengths. ASCII mode also probes invalid complements.
    rng = random.Random(1703)
    atoms = [
        "a", "Z", "β", "Σ", "ς", "é", "K", "✨", " ", r"\w", r"\W", r"\s", r"\S",
        r"\d", r"\D", r"\pL", r"\p{Greek}", r"\p{Upper}", r"\p{Any}", r"\p{Z}",
        r"\p{XID_Start}", r"\p{age=1.1}", r"\p{age=16.0}", r"\P{scx=Greek}",
        "[:lower:]", "[:upper:]", "[:word:]", "[:^word:]", "[:alpha:]", "[:^alpha:]",
        "[:ascii:]", "[:digit:]", "[:alnum:]", "[:^upper:]", "[:xdigit:]", "[:space:]",
        "a-z", "A-z", "α-ω", "Ä-Å", "Ϊ-σ", "K-Å", "A-Z", "A-K", "J-l", r"\x61",
        r"\u{61}", r"\r", r"\n",
    ]
    examples = [
        "abAéβςΣſKk .\r\n9_?]*-✨汉字𓀀ÄΔμΜµกỴyYẞßΩΩÅÅℹ⚨🤦",
        "AaBb cKzⅠΩωKςΣσſİıμΜßẞµ",
        "\x0b\x0c\x0d\x1c\x1f\x20\x7f\x80\x85\xa0\u2028\u2029\U0010ffff",
    ]

    def expression(depth):
        pieces = ["[^" if rng.random() < 0.3 else "["]
        for i in range(rng.choice([1, 1, 2, 2, 3])):
            if i:
                pieces.append(rng.choice(["", "", "&&", "--", "~~"]))
            if depth and rng.random() < 0.45:
                pieces.append(expression(depth - 1))
            else:
                pieces.append(rng.choice(atoms))
        return "".join(pieces) + "]"

    cases = []
    for i in range(1024):
        flags = rng.choice(["", "(?i)", "(?x)", "(?-u)", "(?i-u)", "(?i)"])
        cases.append(f"R\t{i % 2}\t{flags}{expression(2)}+\t{rng.choice(examples)}")
    return cases


def class_boundaries():
    # Extended mode has separate lookahead for a trailing dash. Compare
    # comment bodies that begin with an operator, a delimiter or a word.
    sample = "aAbcÉΑαΒ-+9_\u00a0#  ]\r\n\n🦉0😀éſK𐐷$!^"
    gaps = ["", " ", "\u2003", " #name\n", "#\r\n", " #one\n#two\n",
            " # -\n", "# ]\n", "\u3000##\n", "\n#\u2003#\n"]
    cases = []
    for mode in ["(?x)", "(?ix)", "(?x-u)"]:
        for first in ["a", "-a", "!", "0", r"\x10", r"\d", "[:digit:]", "Α"]:
            for gap in gaps:
                for tail in ["]", "-b]", r"\w]", "a]", "z]", "]]", "-]", "#\n-]",
                             " b]", "\n]]", "--a]", "\n]\\]]", "[a-c]]"]:
                    pattern = f"{mode}[{first}-{gap}{tail}"
                    cases.append(f"R\t{len(cases)%2}\t{pattern}\t{sample}")
    # Deduplication of aliases, complements and ages must preserve the
    # semantics of surrounding class operators and case folding.
    for props in [r"\w\d\w", r"\w\W", r"\W\w", r"\s\S", r"\pL\p{Letter}",
                  r"\p{Lu}\P{Uppercase_Letter}", r"\p{age=6.0}\P{age=6.0}",
                  r"\p{age=6.0}\p{age=6.0}", r"\p{gc!=Lu}\p{Lu}",
                  r"\p{Greek}\p{Script=Greek}", r"\p{any}\p{any}"]:
        for mode in ["", "(?i)", "(?-u)"]:
            for inv in ["", "^"]:
                for operator in ["", "&&", "--", "~~"]:
                    pattern = f"{mode}[{inv}[{props}]{operator}[Ka-z]]+"
                    cases.append(f"R\t{len(cases)%2}\t{pattern}\t{sample}")
    return cases


def regex_runs():
    # Confirm the direct scalar-run scanner and the capture-preserving
    # Thompson path handle skipped rows, overlapping windows and anchors.
    rng = random.Random(1703)
    cases = []
    for pattern in [
        "^.?$", "^(.?)$", "^(a?)$", "^(?:a?|b)$", "^([a-z]?)$", "^a{0,2}$",
        "^(a{0,2})$", r"^(\w{0,2})$",
    ]:
        for i, body in enumerate([
            "aa\n", "aaa\r\n", "aaa\n\n", "aaa\r\n\r\n", "abc\n\na\n", "abc\r\n\r\na\r\n",
            "xβΣ\n\n\n", "abc\n\nb\nc\n",
        ]):
            cases.append(f"R\t{i % 2}\t{pattern}\t{body}")
    looks = [
        "", "", "", "", "", "^", "$", r"\A", r"\z", r"\b", r"\B", r"\b{start}",
        r"\b{end}", r"\b{start-half}", r"\b{end-half}",
    ]
    atoms = [
        ".", ".", "a", "Σ", "β", r"\w", r"\W", r"\d", r"\s", "[a-z]", "[[:lower:]]",
        r"\pL", r"\p{Greek}", r"\P{scx=Greek}", "[α-ω]", r"[\w--\d]", "[^b]",
    ]
    repeats = [
        "?", "??", "*", "*?", "+", "+?", "{0}", "{3}", "{0,}", "{1,}?",
        "{0,3}?", "{2,4}", "{2,4}?", "{7,15}", "{0,1}", "{1,2}", "{1,}",
    ]
    inputs = [
        "", "a" * 19, "abcde fgh", "ab\r\nabc\r\na\n", "aAaBb cKzⅠΩωKςΣσſİıμΜßẞµ",
        "\r\n", "     a\n \r\n   b", "aβγδεζ!", "abaA 123 - ωΩ, 世😀\n\nΣΣΣσ",
        "ΔδÉéẞſK 1-2\n🏳️‍🌈\nABCabc",
    ]
    while len(cases) < 2048:
        atom = rng.choice(atoms)
        if rng.random() < 0.2:
            atom = rng.choice(["(?:", "(?i:", "(?-i:"]) + atom + ")"
        flags = rng.choice(["", "(?i)", "(?-u)", "(?i-u)", "(?s)", "(?iUs)", "(?-m)", "(?-R)"])
        pattern = flags + rng.choice(looks) + atom + rng.choice(repeats) + rng.choice(looks)
        cases.append(f"R\t{len(cases) % 2}\t{pattern}\t{rng.choice(inputs)}")

    for atom, maximum in [
        (r"(?-u)\w", 109224), (r"(?-u)\s", 131069), (r"(?-u)\d", 145632),
        ("[a-z]", 145632), ("[0-9_A-Z]", 119154), ("[a]", 327673), ("[é]", 163836),
    ]:
        cases.extend(f"R\t0\t{atom}{{{count}}}\tq" for count in (maximum, maximum + 1))
    for atom, maximum in [(".", 10082), ("(?s).", 10443), ("(?R).", 9744), ("[a-z]", 93620)]:
        cases.extend(f"R\t0\t{atom}{{0,{count}}}\tq" for count in (maximum, maximum + 1))
    return cases


def regex_limits():
    # Maximum exact-repeat count for the forward and reverse Thompson
    # builders in the fork. The target rejects each pattern immediately.
    limits = [
        ("x", 327673), ("(?i)x", 131069), ("(?i)k", 44430), ("(?i)s", 51400),
        ("é", 163836), ("(?i)é", 62414), ("界", 109224), ("(?i)σ", 52428),
        ("(?i)Ā", 79436), ("(?i)ẞ", 45196), (r"\bx", 327672),
        (".", 10485), ("(?R).", 10121), ("(?s).", 10877),
        (r"\w", 209), (r"\W", 225), (r"\d", 2046), (r"\D", 822),
        (r"\s", 15419), (r"\S", 5448), (r"\pL", 244), (r"\p{Alphabetic}", 222),
        (r"\pN", 1074), (r"\p{Lu}", 395), (r"\p{Ll}", 379),
        (r"\p{Han}", 2890), (r"\p{Greek}", 4667), (r"[\w--\d]", 216),
        (r"(?i)\p{Lu}", 982), ("[^a-z]", 10485), (r"[^\s\d]", 770),
    ]
    # regex-syntax merges literals, turns alternatives into classes and
    # lifts common prefixes first. The compiler then builds tries.
    simplified = [
        ("(a|b){%d}", 77099), ("(?:a|b|c|d){%d}", 145632), ("(?:a|é){%d}", 62414),
        ("(?:abc|abd){%d}", 27024), ("(?:a|ab|a){%d}", 56987), ("(?:foo|fo|f){%d}", 39125),
        ("(?:x.a|x.b){%d}", 9497), ("(?:x.|x.b){%d}", 8977), ("(?:(a)b|(a)c){%d}", 31968),
        (r"(?:a|\d){%d}", 2005), ("(?:[ab]|[c-e]|é){%d}", 36920), ("(?:[ab]|私){%d}", 43689),
        ("(?:a|){%d}", 77099), ("(?:|a|bc){%d}", 51399), ("(?:a*){%d}", 145632),
        ("(?:a?b){%d}", 77099), ("(?:a*|b){%d}", 59577), ("(?:a+)*{%d}", 93621),
        ("(?:a|bc)+{%d}", 46810), ("(?:a{3}){%d}", 109224), ("(?:a{0,2}){%d}", 50411),
        ("(?:a{2,}?){%d}", 100822), (r"(?:\ba){%d}", 163836), ("(?:^a|^b){%d}", 100822),
        ("x{0,%d}", 145631), ("x{5,%d}", 145635), ("(?:xy){%d,}", 163836),
        ("(?i)(?:k|s){%d}", 27887), ("(?i)(?:ka|ks){%d}", 20479), ("(?i)ß{27}{%d}|x", 1673),
        ("私{26}{%d}|x", 4200), ("(?:ab|私){%d,}|x", 32766), (r"\A(?:ab){%d}", 163837),
        (r"\Aa{%d}|\Ab", 327671), (r"a{%d}\z", 327672), (r"(?:a|b\z){%d}", 62414),
        ("(?:.|a){%d}", 9497), ("(?:a.){%d}", 10160), (r"(?:\w|é){%d}", 209),
        (r"\w{3}{%d}", 69), ("(?:()a){%d}", 81918), ("(?:a{0}b){%d}", 327673),
        (r"(?:[^\d\D]a){%d}", 109224), (r"(?:a\pLb|c){%d}", 243), ("(?s)(?:.a|.b){%d}", 10121),
        ("(?-m)^a{%d}$", 327674), ("(?:私|秘|x){%d}", 44430),
    ]
    simplified += [(f"{pat}{{%d}}", n) for pat, n in limits]
    return [f"R\t0\t{pat % (n + i)}\tq" for pat, n in simplified for i in [0, 1]]


def regex_captures():
    rng = random.Random(18399)
    patterns = [
        r"(a)", r"(\b)((a)(a))(\b)", r"((a){3})", r"((a{2})(b))", r"()a()",
        r"(a){0}(b)(c){0}", r"((a)|(ab))", r"((?:a|ab|b))", r"((a|ab))",
        r"(?P<whole>\bfoo\b|foo1|foo)", r"(?P<one>k)(s)", r"(?P<one>K)(ſ)",
        r"(?:((ẞ|ß|ss)))", r"(σ)(Σ)", r"(ẞ)(ß)", r"(𐐒)(𐐺)", r"((k)(s)){2}",
        r"(k()s)", r"((Σ){2})", r"((?:k|s){2})", r"((ab){0}k)(s)",
        r"(\w+)", r"(\w{0,3}?)", r"(\W+?)", r"(?:((a+)))", r"(^.*$)", r"(.{2})",
        r"((\b.{2,4}\b))", r"(\p{Greek}{1,3})", r"(([^a-z]+))", r"((?i:σ+))",
    ]
    texts = [
        "", "a", "aaaaa", "aabbaba", "A AaAA ab aa bbaba", "a\r\nb\r\n", "aΣσςβ\n",
        "Ks kſ KſKſ", "ſkkſ KSKs", "ßẞ ẞßẞ ss", "𐐒𐐺𐐺𐐒", "foo1 foox foo foo",
    ]
    cases = []
    for i in range(4096):
        if i < 2048:
            pattern = patterns[i % len(patterns)]
            text = rng.choice(texts)
        else:
            pieces = rng.choices(["a", "b", "s", "k", "Σ", "ß", "𐐒", "文"], k=rng.randint(1, 5))
            pattern = "".join("(" + p + ")" for p in pieces)
            repeat = rng.randint(1, 4)
            pattern = f"({pattern}){{{repeat}}}"
            variants = {"s": "ſ", "k": "K", "Σ": "ς", "ß": "ẞ", "𐐒": "𐐺"}
            word = "".join(rng.choice([p, variants.get(p, p)]) for p in pieces * repeat)
            text = rng.choice(texts) + word + " " + word + rng.choice(texts)
        flags = rng.choice(["(?i)", "(?i)", "", "(?iU)"])
        cases.append(f"R\t{i % 2}\t{flags}{pattern}\t{text}")
    for n in [109224, 109225]:
        cases.append(f"R\t0\t(x){{{n}}}\tq")
    for n in [327671, 327672]:
        cases.append(f"R\t0\t(x{{{n}}})\tq")
    return cases


def regex_repeated_captures():
    rng = random.Random(14491)
    cases = []
    atoms = ["a", "s", "k", "Σ", "ß", "[a-c]", "[^0-9]", r"\w", r"\pL", r"\s", ".", "(?s:.)"]
    texts = [
        "", "aaa", "a bc \r\n\r\n", "a\nb\n!!!\n123\n", " KkſsſKſ Kſkkſ KSKs",
        "Σςσςα\nßẞ ẞßẞ ss", "𐐒𐐺𐐺𐐒", "a👩🏿‍🎤bβé_1 a🙃 987",
    ]
    limits = ["+", "?", "*?", "*", "{1,3}", "{2}", "{2,}", "{0,5}?", "{3,4}?"]
    for i in range(4096):
        atom = rng.choice(atoms)
        if i % 4:
            # Empty repetitions leave inner captures unset. A successful
            # repetition captures just the last scalar in the original text.
            body = f"(?P<last>({atom}))" + rng.choice(limits)
        else:
            body = f"(({atom}){{2}}){{{rng.randint(1, 4)}}}"
        left = rng.choice(["", "", "^", r"\A", r"\b", r"\B", r"\b{start}"])
        right = rng.choice(["", "", "$", r"\z", r"\b", r"\B", r"\b{end}"])
        if rng.randrange(2):
            pattern = f"{left}(?P<whole>{body}){right}"
        else:
            pattern = f"(?P<whole>{left}({body}){right})"
        flags = rng.choice(["", "(?m)", "(?i)", "(?s)", "(?iU)", "(?-m)", "(?R)"])
        cases.append(f"R\t{i % 2}\t{flags}{pattern}\t{rng.choice(texts)}")
    for n in [1024, 1025, 2048]:
        for atom in ["(x)", "(.)", "(a|x)"]:
            cases.append(f"R\t0\t{atom * n}\t{'x' * n}")
        groups = "".join(f"(?P<g{i}>x)" for i in range(n))
        cases.append(f"R\t0\t{groups}\t{'x' * n}")
        cases.append(f"R\t0\t{groups}(?P<g42>x)\tx")
    return cases


def regex_large_captures():
    # Probe the exact repetition cutoffs for captures and classes. The
    # limiting direction depends on forward saves and shared UTF-8 states.
    cases = []
    for pattern, maximum in [
        ("([A-Z])", 77099), ("([A-Z]{2})", 50411), ("(.)", 10485), ("((.))", 10485),
        ("(?i)(é)", 56986), ("(?i)(s)", 51400), ("(?i)(x)", 72816), ("([a])", 109224),
        ("([é])", 81918), ("([aé])", 56986), ("([a-zé])", 56986), ("([α-β])", 59577),
        ("([αβγΩ])", 56986), (r"(\p{Greek})", 4667), (r"(\w)", 209), (r"(\s)", 15419),
        ("(?:x(y)z)", 65534), ("([^a-z])", 10485),
    ]:
        cases.extend(f"R\t0\t{pattern}{{{n}}}\tq" for n in [maximum, maximum + 1])
    for n in [32767, 50000, 150000]:
        for pattern in [f"a{{{n}}}b+", f"a{{{n}}}(b)+", f"(?:ax){{{n}}}(b)+", f"(a|b){{{n}}}x"]:
            cases.append(f"R\t0\t{pattern}\tq")
    # Reach the same instruction with distinct capture histories. Compare
    # every surviving slot after pruning, compaction and anchored replay.
    for n in [128, 256, 512]:
        for atom in ["(a?)", "(a?b?)", "(a??)", "(a|aa)", "(?:(a)|a)"]:
            for text in ["a" * n, "a" * (n // 2)]:
                cases.append(f"R\t0\t{atom * n}x\t{text}x")
    return cases


def regex_nesting():
    patterns = []
    for p in [
        "", "a", "ab", "(?i)a", "a+", "a+*", "(a)+", "a|b", "ab|cd", "a|b+c",
        "a?", "a{0}", r"\b", r"\w", r"\pL", "[a]", "[ab]", "[--]", "[a--b]",
        "[a--bc]", "[ab[cd]]", "[a[b[c[d]]]]", "[a-z&&[a-c]--b]", "a[ab]+",
        "a{0}(?x)b", "(?x) a* ?", "([a-z]+|xy)+", "(?:)|", "([a-z]?)??",
    ]:
        for n in range(242, 252):
            patterns.append("(?:" * n + p + ")" * n)
    for n in range(246, 253):
        patterns.extend([
            "a" + "+" * n, "(a)" + "+" * n, "[" * n + "ab" + "]" * n,
            "[a" + "&&a" * n + "]", "[ab" + "&&a" * n + "]",
            "x" + "[" * n + "a" + "]" * n, "(?i)" + "(?:" * n + "a" + ")" * n,
        ])
    for atom in [
        "^", "$", r"\A", r"\z", r"\b", "()", "(?:(^)|($))", "(?:a{0})",
        "(b{0})", "(?:^$)", "(?:a?)", "(?:)", "(?:|)", r"(\b)",
    ]:
        for n in ["{0}", "{1}", "{0,3}", "{999999}", "{0,4294967295}", "{4294967295,}", "{4294967296}"]:
            patterns.append(atom + n)
        patterns.append(atom + "{999999}{0}")
    return [f"R\t{i % 2}\t{pat}\ta\n" for i,pat in enumerate(patterns)]


def grammar():
    rng = random.Random(1376)
    cases = []

    def add(patterns):
        text = "aAAaabc123.9\né_EfgΣσςßſKÅΩ😀\r\n\nb\ra #$ []@!x%$&+-~|<>/ā\ufeff0123456789"
        batch = [f"R\t{i % 2}\t{pat}\t{text}" for i, pat in enumerate(dict.fromkeys(patterns))]
        cases.extend(batch)

    pats = []
    for f in ["", "(?x)", "(?-u)", "(?i)", "(?i-u)"]:
        for c in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ~!@#$%^&*()[]{}\\|:,./<>?-_+=😀éΣΔ͜œℝ ":
            pats.extend([f + "\\" + c, f + "[\\" + c + "]"])
    for pre in ["", "(?x)", "(?i)", "(?-u)"]:
        for pat in [
            r"\u{41}", r"\x{0000000041}", r"\U{0061}", r"\x{}", r"\p", r"\p{}",
            r"\P{Latin1}", r"\p{Latin 1}", r"\p{gc=letter}", r"\p{IsCased}",
            r"\p{Script_Extensions:Latin}", r"\p{block=Basic_Latin}", r"\p{ascii}",
            r"\p{IsAscii}", r"\p{age=16.0}", r"\p{GCB=LV}",
            r"\p{General_Category=Letter}", r"\p{GeneralCategory=Ll}",
            r"\p{^lowercase}", r"\p{^L}", r"\p{lower}", r"\p{sc=Latn}", r"\p{word}",
            r"\p{IsDigit}", r"\p{InGreek}", r"\p{IS}", r"\p{White_Space}",
            r"\p{space}", r"\p{IsSpace}", r"\p{isc}", r"\p{ISO_Control}",
            r"\p{Emoji_Presentation}", r"\p{alpha}", r"\p{InBasicLatin}", r"\b{}",
            r"\b{1}", r"\b{ start }", r"\b{start-half}", r"\b{end-half}", r"\B{start}",
            r"\B{end}", r"(?P<é>\w)", r"(?P<१>\w)", r"(?P<¹>\w)", r"(?P<A.0>a)",
            r"(?P<a-a>a)", r"(?P<a[0]>a)", r"(?<a:b>a)", r"a{ 1, }", r"a{1,2 }",
            r"a{1 }", r"a{1,  }", r"a{0,3} ?", r"a* ?", r"a* #foo" + "\n" + r"?",
            r"(? i)a", r"(?i :a)", r"(? i : a)", r"(?i)a (?m)b", r"(?-u:\x{F0})",
            r"(?-u:\u{FF})", r"(?-u:é)", r"(?-u:[\x00-\x7F])", r"(?-u:[\x00-\xFF&&a])",
            r"(?-u:[a-z&&[^b]])", r"(?-u:[^a&&b])", r"(?-u:[\D&&\w])",
            r"(?-u:[\w--\S])", r"(?-u:[\xFF&&\w])", r"(?-u:[\x{fe}&&\w])",
            r"(?-u:[\xFF--\xFF])", r"^$", r"[]", r"[^]", r"[]]", r"[^]]", r"[a-]",
            r"[a--]", r"[-]", r"[-a-z]", r"[a-b-c]", r"[a-[]]", r"[]-a]", r"[-a-]",
            r"[a--a--a]", r"[a~~b--c&&d]", r"[a-[:alpha:]]", r"[a-[x]]", r"[[:zz:]]",
            r"[[a]--[b]]", r"[a&&&&b]", r"[&&a]", r"[a&&]", r"[---]", r"[a----b]",
            r"[a~~]", r"[a~~~~b]", r"[a||b]", r"[a-z-0-9]", r"[a-b-c-d]", r"[-a&&-b]",
            r"[ab--bc]", r"[a[b]c]", r"[[:ascii:]&&[:^lower:]]", r"[a-\xFF]", r"[!-~]",
            r"[\W]", r"[\W&&\w]", r"[^\D]", r"[[:alpha:]]", r"[[:^alpha:]]",
            r"[\p{Greek}]", r"[\b]", r"[\B]", r"\x{1F600}", r"\o{77}",
        ]:
            pats.append(pre + pat)
    add(pats)

    atoms = [
        "a", "b", "c", "0", "A-Z", "a-z", "é", "-", "--", "&&", "~~", r"\b", r"\d", r"\w",
        r"\D", r"\s", r"\p{ASCII}", r"[:word:]", r"[:digit:]", r"[:^ascii:]", "[a-z]",
        "[^A-Z]", "[a]", "[b]", "^", "]", "[", "&", "~", " ", r"\x00", r"\x7f", r"\xFF",
    ]
    pats = []
    for i in range(4500):
        pre = rng.choice(["", "", "(?i)", "(?x)", "(?-u)", "(?i-u)"])
        pats.append(pre + "[" + "".join(rng.choices(atoms, k=rng.randint(1, 5))) + "]")
    add(pats)

    atoms = [
        "a", "b", ".", "α", "Σ", "[ab]", r"\b", r"\B", r"\d", "^", "$", "[a-z]", "(a*)",
        "(b|ab)", "(|a)", "(a|)", "(?:a?)", "(?:a|ab|b)", "(a+?)", "(?:)", "()", "(?:^|$)",
        "(?:(a)|(b))",
    ]
    operators = [
        "", "+", "*", "?", "??", "*?", "+?", "{0,1}", "{0,0}", "{1,2}", "{1,2}?", "{0,3}?",
        "{1,}", "{0,}",
    ]
    pats = []
    for i in range(3500):
        pre = rng.choice(["", "", "(?i)", "(?U)", "(?x)", "(?s)", "(?-m)"])
        pats.append(
            pre
            + "".join(
                rng.choice(atoms) + "".join(rng.choices(operators, k=rng.randint(1, 2)))
                for _ in range(rng.randint(1, 3))
            )
        )
    add(pats)

    return cases


# fmt: on
def matcher_mappings(reference):
    # Both programs emit only nonidentity pairs, in code point order.
    command = [ROOT / "build/test_core_fuzzy", "--allow-files", "/", "--allow-env", "*", "--"]
    actual = subprocess.check_output([*command, "--mappings"])
    if reference:
        output = subprocess.check_output([reference[True], "--mappings"])
        assert output == actual, "Nucleo case folding or normalization differs"
    assert hashlib.sha256(actual).hexdigest() == MATCHER_MAPPINGS
    print("1112064 Nucleo folding and normalization pairs passed", flush=True)


def batch(name, cases, reference):
    picker = name in ("fuzzy", "paths", "prefix", "ranking", "completion")
    separator = b"\n" if picker else b"\0"
    data = separator.join(case.encode() for case in cases) + separator
    binary = ROOT / "build" / ("test_core_fuzzy" if picker else "test_core_parity")
    args = [binary, "--allow-files", "/", "--allow-env", "*", "--"]
    options = {
        "paths": "--path-indices", "prefix": "--prefix-indices",
        "fuzzy": "--indices", "ranking": "--ranking", "completion": "--completion",
    }
    mode = [options[name]] if picker else []
    args.extend(mode)
    actual = subprocess.check_output(args, input=data)
    assert actual.count(separator) == len(cases), f"{name} returned a partial batch"
    wanted = EXPECTED[name]
    if reference:
        output = subprocess.check_output([reference[picker], *mode], input=data)
        digest = hashlib.sha256(output).hexdigest()
        # Nucleo's debug build asserts that the first prefiltered
        # column still matches after class-sensitive case folding. A
        # Greek final sigma can violate that assumption. Always verify
        # the Goose scores against the digest of all release results.
        debug = name == "completion" and digest == COMPLETION_DEBUG
        if debug:
            count = output.split(separator).count(b"panic")
            print(f"{count} Nucleo debug assertions, comparing those rows with release scores")
        if output != actual:
            for i, (case, expected, received) in enumerate(
                zip(cases, output.split(separator), actual.split(separator))
            ):
                if debug and expected == b"panic":
                    continue
                assert expected == received, (
                    f"{name} case {i} {case!r}\nHelix {expected!r}\nGoose {received!r}"
                )
        assert debug or digest == wanted, f"{name} reference result changed to {digest}"
    got = hashlib.sha256(actual).hexdigest()
    assert got == wanted, (
        f"{name} produced {got}, expected {wanted}. Run with --reference-dir for details."
    )
    print(f"{len(cases)} {name} cases passed", flush=True)


def verify_property_table():
    # The original generated property runs expanded in code point order.
    # Includes unassigned values and the surrogate range.
    expected = "7f0ab5f63149d2b91ce4cd204000c20d8b13f6380f3a496b8a063699a0edb504"
    binary = ROOT / "build" / "test_core_parity"
    raw = subprocess.check_output([binary, "--"], input=b"properties")
    assert len(raw) == 4 * 0x110000
    actual = hashlib.sha256(raw).hexdigest()
    assert actual == expected, f"Unicode property digest changed to {actual}"
    print(f"{len(raw) // 4} Unicode property lookups passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference-dir", type=Path, help="Cargo deps directory of a built Helix checkout"
    )
    args = parser.parse_args()
    subprocess.run(
        ["make", "build/test_core_parity", "build/test_core_fuzzy"], cwd=ROOT, check=True
    )
    verify_property_table()
    with tempfile.TemporaryDirectory() as tmp:
        reference = None
        if args.reference_dir:
            from core_reference import compile_adapters

            reference = compile_adapters(args.reference_dir.resolve(), Path(tmp))
        matcher_mappings(reference)
        for name, build in [
            ("wrap", wrap),
            ("wrap_unicode", wrap_unicode),
            ("wrap_pressure", wrap_pressure),
            ("wrap_trace", wrap_trace),
            ("movement", movement),
            ("selections", selections),
            ("objects", objects),
            ("batches", batches),
            ("positions", positions),
            ("edits", edits),
            ("sessions", sessions),
            ("closest", closest_pairs),
            ("comments", comments),
            ("pairs", pairs),
            ("increments", increments),
            ("boundaries", increment_boundaries),
            ("casing", casing),
            ("all_casing", all_casing),
            ("sigma_contexts", sigma_contexts),
            ("indent", indent),
            ("regex", regex),
            ("fixed", fixed_literals),
            ("classes", regex_classes),
            ("class_boundaries", class_boundaries),
            ("runs", regex_runs),
            ("limits", regex_limits),
            ("alternatives", alternatives),
            ("unicode", unicode_properties),
            ("extended", extended),
            ("grammar", grammar),
            ("nesting", regex_nesting),
            ("captures", regex_captures),
            ("repeated", regex_repeated_captures),
            ("large", regex_large_captures),
            ("fuzzy", fuzzy),
            ("paths", fuzzy),
            ("ranking", ranking),
            ("prefix", prefix_fuzzy),
            ("completion", completion_scores),
        ]:
            batch(name, build(), reference)


if __name__ == "__main__":
    main()
