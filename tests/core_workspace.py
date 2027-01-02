"""Check workspace regex matches and path filters against the Helix fork.

The default mode compares SHA-256 digests of the reference responses to
each complete batch. --reference-dir reruns the original Rust libraries.
"""

import argparse
import hashlib
import random
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ACCESS = ["--allow-files", "/", "--allow-env", "*", "--"]
EXPECTED = {
    "limits": "492d1d72b51979cbbca86f7c1b6c48dc818c8adc4d79fc71abaf13bc9d0b4592",
    "repeated_classes": "c98837dbf613be5d3144c70bd195658c202a6b880a50a8f6cb6e8c4ff51106bb",
    "workspace": "16ba138be68a0a405e7b5910f8daa2f2013a8712adf20f1c6dc628089960d031",
    "greedy": "dc7b9be135c163a21d4aa68fa2bf837fff84b9cb249d8c274e2436ab470e3f2c",
    "byte_workspace": "5776193c1506ec7ca6dc55a125e5a1e23f9c99db278bc9d802a5ff459958956c",
    "multi": "52efe48c24d4c6c37da383792399d20c757e0103a38cf22929df61906cee9deb",
    "gitignore": "afca6a84270c857ce84b1b8c9728d09db8d0ce9d1c4a5cc599db82a30c3a7ebe",
    "editorconfig": "2996fc542306874105a94f287cdb488751cf67cee70ab8d77b9fc955b112a0dd",
    "language": "3b5c03de8c9292553407f532968dc93f0196923e58304bdf4c75012e49c02863",
    "input_bytes": "101a93c2d55b859fbf5e4a4b421de8e405085a7e85cab3ecfe519f1b1715e071",
}

texts = [
    "",
    "x",
    "\n",
    "\n\n",
    "aa\n\nb\nc\n",
    "a\nb\nc\n",
    "A\nb\nc\n",
    "a\nA\nc\n",
    "a\r\nb\r\nA\r\n",
    "foo1\nfoo2\n\nfoo\nfoo\n",
    "a\nx\nA\n",
    "\ra\r\n\r\nA\r",
    "abc",
    "abc\n\ndef\n\nabc",
    "ΑΒΓ\nαβγ\nΣςσ\n",
    "ſ\nS\ns\nK\nK\nk\n",
    "aβ\nbβ\ncβ\n",
    "AAa\nΩaΩ\n_a\n.aa\n_123",
    "好\n好\n壹２\n好\n好",
    "🏃🏼‍♂️\n人\n👩‍👩‍👦\n\n©",
    "\n\n\n\n",
    "b\nb",
    "\ufeffx\nx\n",
    "Aİ\nIı\nΙι\nİx\n",
    "fn add(a: i32) {\n  if a > 0 {\n    out(a);\n  }\n}\nfn sub(b: i32) {\n  out(b);\n}\n",
]
patterns = [
    "a",
    "A",
    ".",
    r"\b",
    r"\B",
    r"\w",
    r"\W",
    "^",
    "$",
    "^a",
    "a$",
    "^.*$",
    "^$",
    "^|$",
    "(?:^|$)+",
    "(?-m)^",
    "(?-m)$",
    r"\A",
    r"\z",
    r"\A.*",
    r".*\z",
    r"\r",
    r"\n",
    r"\r?\n",
    r"\n+",
    r"[^\n]+",
    r"\s+",
    r"[^\r\n]*",
    r"^\w",
    r"^\w+",
    r"[[:lower:]]",
    r"[[:upper:]]",
    r"(?i)ABC",
    r"a.*",
    r"A.*",
    r"\w*",
    r"\w+",
    r"(?s).*",
    r"(?s).+",
    r"(?s).+?",
    r"(?s).?",
    r"(?s).*?",
    r"(?s).*\n",
    r"(?s)\n.",
    r".*?\n",
    r"\n\w",
    r"(a\nb)+",
    r"(?m)^a$",
    r"(?R)^.*$",
    r"(?R)^",
    r"(?R)$",
    r"(?R)\r?\n",
    r"(?R)^a$",
    r"\A|^a",
    r"(a|b)",
    r"(?:)",
    r"a?",
    r"a*",
    r"a+",
    r"a{0,2}",
    r"a|",
    r"|a",
    r"\b{start}",
    r"\b{end}",
    r"(?i:k)",
    r"(?i:s)",
    r"(?i)α",
    r"(?i)σ",
    r"(?i)ß",
    r"(?P<N>x)",
    r"(?P<Word>a)",
    r"\p{Greek}",
    r"\pL+",
    r"\p{Ll}",
    r"\p{Lu}",
    r"\p{Lowercase}",
    r"\p{Greek}+a",
    r"\p{Letter}*a",
    r"\P{ASCII}*a",
    r"a\W",
    r"\W?a",
    r"\Aa",
    r"a\z",
    r"a\B",
    r"\Ba",
    r"\x41",
    r"\x61",
    r"\u{0041}",
    r"\x{212a}",
    r"\x{017f}",
    r"[\x61-\x7A]",
    r"[\x41-\x5a]",
    r"(?x) a # UPPER",
    r"(?-u:\b)",
    r"(?-u:\B)",
    r"(?-u:\w)",
    r"(?-u:\W)",
    r"(?-u:.)",
    r"(?-u:[^a])",
    r"(?-u:\xF0)",
    r"(?-u:\xFF)",
    r"a\n.*?",
    r".*\n.*?",
    r".*\n.*",
    r"\n.*",
    r"\n.*?",
    r"[\s\S]+?",
    r"(?:\n)?",
    r"(?:\n)*",
    r"(?s)^.*?$",
    r"(?s)fn\s+(\w+)\([^)]*\)\s*\{.*?\n\}",
    r"\bfn\s+\w+\(.*\) \{\n(?:  .*\n)+\}",
    r"\bfn\b",
    r"\s*$",
    r"\n$",
    r"\w+",
    r"\p{Emoji}",
    r"\p{Number}+",
    r"\p{Alphabetic}",
    r"\p{gc=ll}",
    r"\p{script=latin}",
    r"(?x)a # A" + "\n" + r" .*",
    r"(?<X>a)|b",
    r"S|s",
    r"S|\n",
    r"[\nA-Z]",
    r"[\na-z]",
    r"a|[\W]",
    r"\d+|a",
    r"\D|a",
    r"\d|a",
    r"\s|A",
    "(",
    "[",
    "(?=a)",
    r"(\w+)\1",
    r"\p{NoSuchProperty}",
    r"\R",
    r"(?-u:\x00-\xff)",
    r"(?-u:\xC3\xA9)",
]


def cases():
    for pat in patterns:
        for t in texts:
            for mode in [0, 1]:
                yield f"{mode}\t{pat}\t{t}"


def repeated_classes():
    # The workspace matcher permits larger patterns than the editor.
    # Shared classes should fit as long as both Thompson builders do.
    pats = [
        r"[\w\d]"*420, r"[\w--\d]"*470, r"[\p{Letter}&&\w]"*500,
        r"[\p{Lu}\p{Ll}]"*530, r"[\p{Greek}\w][0-9]"*420,
        r"(?i)" + r"[A-Z\w]"*420,
    ]
    text = "a"*600+"\n"+"ſ5"*600+"\n"
    yield from (f"0\t{pat}\t{text}" for pat in pats)


def limits():
    # The largest repetition that grep-regex accepts, and one more.
    for pat, n in [
        ("x{%d}", 3276793), ("(?:abc|abd){%d}", 270251), (r"\w{%d}", 2098), (r"(?-u:\xff){%d}", 3276793),
        ("(a|b){%d}", 771010), (r"(?-u:\w|\xff){%d}", 524286), ("(?i)(?:ka|ks){%d}", 204799),
        ("(?:x.a|x.b){%d}", 94979), ("(?-u:.){%d}", 1310717), ("(?-u:[^a]){%d}", 1310717),
    ]:
        for i in [0, 1]:
            yield f"0\t{pat % (n + i)}\tq"


def random_cases(count=2500):
    rng = random.Random(9217)
    terms = [
        r"\A",
        r"\z",
        r"^",
        r"$",
        r"(?m)^",
        r"\b",
        r"\B",
        r"\w",
        r"\W",
        ".",
        r"\s",
        r"\d",
        r"\p{Ll}",
        r"\p{ASCII}",
        r"(?R:.)",
        r"[A-Z]",
        r"[a-z]",
        r"(?s:.)",
        "a",
        "A",
        "x",
        "β",
        r"\n",
        r"\r?\n",
        r"[\nA-Z]",
        r"[^\n]",
        r"(?i:α)",
        r"(?P<Upper>a)",
        r"(?:a|)",
        r"(?:\n|b)",
    ]
    suffix = ["", "", "+", "*", "?", "*?", "+?", "{1,2}", "{0,2}"]
    for i in range(count):
        pat = "".join(
            rng.choice(terms) + rng.choice(suffix) for _ in range(rng.randint(1, 4))
        )
        t = rng.choice(texts)
        yield f"{i % 2}\t{pat}\t{t}"


byte_texts = [
    "é",
    "😀",
    "xé\nxé\n🚀\nxx🚀🎉\n",
    "a\na\nb\n\n",
    "好é👩🏻‍💻\nCabc\nē\n",
    ".Σβ,\n👩🏻‍💻\n👩\nΣΣ",
    "I\nα\nKk\nſs\nÅÅ\n",
    "x￿\nÉê\n\x7f\nñ\n",
    "éé\néé\n",
    "a\nb\nc\n",
    "a\nb\n",
    "[\n]\n",
    "\ufeffÉ\n",
    "💡🏃\nFΩ\n",
    "\r\na\r\n\r\n",
]
byte_terms = [
    r"\xC3",
    r"\xA9",
    r"\xF0",
    r"[\x80-\xbf]",
    r"[\x00-\xff]",
    r"[^\xC0-\xFF]",
    r".",
    r"\w",
    r"\W",
    r"\d",
    r"\D",
    r"\S",
    r"\s",
    r"\b",
    r"\B",
    r"[^a]",
    r"(?:\xC3\xA9)",
    r"\pL",
    r"[é]",
    r"é",
    r"α",
    r"\x{e9}",
    r"\u00E9",
    r"\xc3\xa9",
    r"\x80",
    r"\x{80}",
    r"\x{C2}",
    r"\x{ff}",
    r"\xff",
    r"[\x{FF}-\xFF]",
    r"[\xC0-\x{ff}]",
    r"[\x00-\u00FF]",
    r"[\x00-\x{ff}]",
    r"[\x{61}]",
    r"[\xFF]",
    r"[\x{ff}]",
    r"[\xff-\xff]",
    r"[\x80-\xFF]",
    r"[\x01-\x80]",
    r"[\x7F-ÿ]",
    r"[\x80&&\w]",
    r"[[:^ascii:]]",
    r"[[:alpha:]]",
]


def byte_cases():
    scopes = [
        "(?-u:{})",
        "^(?-u:{})$",
        "(?-u:{})+",
        "(?-u:{})\n",
        "(?-u:{})" + "a",
        "(?-u:{})" + "é",
        "(?-u:{})" + "\\w*",
        "(?-u:{})" + "\\b",
        "(?i-u:{})",
    ]
    for i, term in enumerate(byte_terms):
        for j, s in enumerate(scopes):
            for k, t in enumerate(byte_texts):
                yield f"{(i + j + k) % 2}\t{s.format(term)}\t{t}"


paths = [
    "main.rs",
    "src/main.rs",
    "a/src/main.rs",
    "src/foo/lib.rs",
    "lib.rs",
    "x.js",
    "x.txt",
    "a.txt",
    "a.b",
    "a",
    "ba",
    "foo/.a",
    ".env",
    "src/.env",
    ".config/x.toml",
    "a.go",
    "x.css",
    "test.rs",
    "t/α.rs",
    "λ.rs",
    "x/λ.rs",
    "s/文.rs",
    "文.rs",
    "x/😀.rs",
    "a/é.rs",
    "foo.py",
    "lib.js",
    "test/unit/widget.spec.ts",
    "src/a/b/c/d",
    "src",
    "src/a",
    "src/α",
    ".gitignore",
    "fo/o",
    "foo",
    "a/b",
    "abc",
    "A",
    "A/B",
    "#foo",
    "!foo",
    "a ",
    "a  ",
    "a/bc",
    "a/b/c",
    "abcde",
    "a[1]",
    "dir/a[1]",
    "unclosed[",
    "unclosed[/dir",
    "[]",
    "α",
    "é",
    "界",
    "🎉",
    "foo,bar",
    "{foo}",
    "1",
    "3",
    "100",
    "test1.md",
    "main.rs.bk",
]
specs = [
    "*",
    "**",
    "***",
    "/*",
    "?",
    "??",
    "???",
    "????",
    "?.rs",
    "??.rs",
    "???.rs",
    "????.rs",
    "*.rs",
    "**.rs",
    "**/*.rs",
    "*/*.rs",
    "**/*/*.rs",
    "src/*.rs",
    "src/**.rs",
    "src/**/*.rs",
    "src/**",
    "src/***",
    "src/***/main.rs",
    "src/*",
    "/src/",
    "src/",
    "src/**/",
    "src",
    "**/src",
    "**/src/",
    "**/src/**",
    "src/**/a",
    "**/main.rs",
    "a**b",
    "a/**/b",
    "a/**/b/**/c",
    "a/b/*",
    "a/*/*",
    "a?b",
    "a[/]b",
    "a[!/]b",
    "[a-z]",
    "[[:digit:]]",
    "[!0-9]",
    "[!a]/b",
    "[a-z].rs",
    "[α-ω].rs",
    "[α].rs",
    "[!α].rs",
    "a[[]1]",
    "a\\[1\\]",
    "unclosed[",
    "unclosed[/**",
    "[]]",
    "[[]]",
    "[a-zA-Z]",
    "[^a-z]",
    "[a-z-]",
    "[--a]",
    "[z-a]",
    "[a/b].rs",
    "{src,lib}/**",
    "{a,b}",
    "*.{rs,go}",
    "*.{rs,js,}",
    "*.{rs,js}{,.bk}",
    "{,main}.rs",
    "{a,{b,c}}",
    "test{1..4}.md",
    "*.{rs,go,py,js}",
    "src/{main,lib}.rs",
    "{src/**,lib/**}",
    "{*,**/*}.rs",
    "{foo}",
    "{foo,bar}",
    "foo\\,bar",
    "\\{foo\\}",
    "\\#foo",
    "\\!foo",
    "#foo",
    "!foo",
    "a ",
    "a  ",
    "a\\ ",
    "a\\  ",
    "*.RS",
    "*.rs/",
    "!*.rs",
    "foo\\/",
    "/foo/",
    "/foo",
    "**/foo",
    "**/foo/**",
    "a/**",
    "a/**/",
    "a/**b",
    "**/*a",
    "**/**.rs",
    "*.*",
    "[!.]*",
    "*.?",
    "*.??",
    "*/.env",
    ".*/**",
    "**/.env",
    "*/**/a",
    "a/b/**",
    "*/**",
    "**/**",
    "**/**/",
    "**/**/**/",
    "**/**/main.rs",
    "**/ma*.rs",
    "**/src/m*rs",
    "src/foo/lib.rs",
    "src/f*o/lib.rs",
    "**/foo/lib.rs",
    "src/a/**/*",
    "a/src/**",
    "**/**/src",
    "**/src/**/main.rs",
    "**/**/**",
    "/main.rs",
    "*.rs\\",
]


def loaders(editor):
    modes = ["E"] if editor else ["G", "D"]
    extra = (
        []
        if editor
        else [
            "*\n!*.rs",
            "*.rs\n!src/**",
            "*.rs\n!src/*.rs",
            "*.rs\n!**/main.rs",
            "!foo\n*",
            "!a\nb",
            "**\n!/src/**",
            "src\n!src/",
            "!/.env\n.*",
            "*.rs\n!lib.rs\nsrc/lib.rs",
        ]
    )
    for spec in specs + extra:
        for path in paths:
            for mode in modes:
                yield f"{mode}\t{spec}\t{path}"


def languages():
    extra = [
        "*/main.rs",
        "/tmp/main.rs",
        "/tmp/*",
        "/tmp/src/**/*",
        "/tmp/src/**/main.rs",
        "/tmp/*/main.rs",
        "src/*/main.rs",
        "*/src/*",
        "/",
        "*/",
        "**/*/lib.*",
        "**/{src,lib}/**",
    ]
    for spec in specs + extra:
        for path in paths:
            for prefix in ["", "/tmp/", "/home/me/tmp/"]:
                yield f"L\t{spec}\t{prefix}{path}"


# B records carry raw input as hex, including embedded NUL and invalid UTF-8.
def encodings():
    bodies = [
        "",
        "a",
        "foo1\nFoo2\r\nfoo3",
        "α\nÉ\nαα\n",
        "\ufefffoo\nfoo\n",
        "a\x00foo\n",
        "foo\n\x00\nfoo\n",
        "foo\nfoo\n",
        "foo\nα\n🚀\nfoo\n",
        "👩‍👩‍👦\n\n⌛",
        "foo\n\nfoo\n",
        "\r\n\n\r",
        "a\nb\nc\n",
        "...\n\nfoo\nfoo",
        "a\nééé\nαβγ\né\n",
        "🎉🌜\nß\n",
        "foo\n\r\n",
    ]
    samples = [
        b"\xff\xfe",
        b"\xfe\xff",
        b"foo\n\xff\nfoo\n",
        b"\x80\nfoo\n",
        b"\xfffoo\nfoo\n",
        b"foo\n\xfffoo\nfoo\n",
        b"foo\nxx\n\xfffoo\nfoo\n",
        b"fo\xe2\x82\nfoo\n",
        b"\xef\xbb\xbf\xef\xbb\xbffoo\n",
        b"\xef\xbb\xbf\xff\nfoo\n",
        b"\xff\xfe\x00\xd8",
        b"\xfe\xff\xdb\xff",
        b"\xff\xfe\x00\xd8a\x00",
        b"\xfe\xff\xdb\xff\x20",
        b"\xff\xfe\x00\xd8a",
        b"\xff\xfe\x00",
        b"\xff\xfe\xff\xfe\x00\xd8",
        b"\xff\xfe\xff\xfe\x61\x00",
    ]
    for s in bodies:
        samples.extend(
            [
                s.encode(),
                s.encode("utf-8-sig"),
                b"\xff\xfe" + s.encode("utf-16le"),
                b"\xfe\xff" + s.encode("utf-16be"),
            ]
        )
    for pattern in [
        "foo",
        "^foo",
        r"foo\nfoo",
        "foo$",
        "α",
        "🚀",
        "a",
        "é",
        "ß",
        ".",
        "(?s).+",
        "^.",
        "�",
        "�+",
        r"^\u{FEFF}",
        r"\b",
        r"\B",
        "(?-u:.+)",
        r"(?-u:\xFF)",
        r"^$",
        r"^",
        r"\s+",
    ]:
        for payload in samples:
            yield f"B\t{pattern}\t{payload.hex()}"


def malformed_bytes():
    randomizer = random.Random(77325)
    chars = [
        b"a",
        b"\n",
        b"foo",
        b"foo\n",
        b"\xff",
        b"\xe2",
        b"\xc3\xa9",
        b"\x80",
        b"\x80\x80",
        b"\xef\xbb\xbf",
        b"\n\n",
        b"x",
        b"\t",
        b"\x00",
        b"\x00\xd8",
        b"\x00\xdc",
        b"b\x00",
        b"\n\x00",
        b"\r\x00",
        b"\x00\n",
        b"\x00a",
    ]
    payloads = []
    for i in range(600):
        payloads.append(
            randomizer.choice(
                [b"", b"", b"", b"\xef\xbb\xbf", b"\xff\xfe", b"\xfe\xff"]
            )
            + b"".join(
                randomizer.choice(chars) for _ in range(randomizer.randint(1, 16))
            )
        )
    for pat in [
        r".",
        r"\b",
        r"\B",
        r"\b{start-half}",
        r"\b{end-half}",
        r"(?-u:.)",
        r"\w+",
        r"foo",
        r"^foo",
        r"(?s).+",
        r"(?-u:\x80)",
        r"�",
        r"�{2}",
        r"\n",
        r"^",
        r"$",
        r"[a-z]",
        r"\s+",
        r"\pL",
    ]:
        for payload in payloads:
            yield f"B\t{pat}\t{payload.hex()}"


# Z records use a fresh searcher for each 64 KiB boundary check.
def binary_blocks():
    for pat in ["foo", r"^foo"]:
        for n in [65534, 65536, 65552, 65568, 65570, 131077]:
            for payload in [
                b"foo\n" + b"X" * (n - 4) + b"\nfoo\n\0\nfoo\n",
                b"foo\n" + b"X" * (n - 4) + b"\nfoo\0foo\nfoo\n",
                b"foo\n" + b"X" * (n - 4) + b"\nfoo\nX\nfoo\n",
            ]:
                yield f"Z\t{pat}\t{payload.hex()}"
        # A UTF-16 read publishes complete lines after each 8 KiB
        # transcode buffer, regardless of the resulting UTF-8 width.
        for bom, encoding in [(b"\xff\xfe", "utf-16le"), (b"\xfe\xff", "utf-16be")]:
            for n in [4089, 4090, 4091, 4092, 4095, 4096, 8187, 8192]:
                for fill in ["X", "嗨"]:
                    for tail in ["foo\n\0\nfoo\n", "foo\0foo\nfoo\n", "🌾\nfoo\n\0"]:
                        text = "foo\n" + fill * (n - 4) + "\n" + tail
                        payload = bom + text.encode(encoding)
                        yield f"Z\t{pat}\t{payload.hex()}"

    # B records share a worker. Force a larger line buffer for the next
    # two binary files, then check a fresh worker on the same bytes.
    yield f"B\tfoo\t{(b'X' * 65537 + b'foo').hex()}"
    for size in [69000, 200000]:
        data = b"foo\n" + b"a" * size + b"\0"
        for mode in ["B", "Z"]:
            yield f"{mode}\tfoo\t{data.hex()}"


def multiline():
    for i, data in enumerate([*cases(), *random_cases(10_000)]):
        yield f"R\t{i % 2}\t{data.split(chr(9), 1)[1]}"


def batch(name, source, reference, tmp):
    cases = list(source)
    raw = b"\0".join(case.encode() for case in cases) + b"\0"
    binary = "test_core_parity" if name == "multi" else "test_core_workspace"
    actual = subprocess.check_output(
        [ROOT / "build" / binary, *ACCESS],
        input=raw,
        cwd=tmp,
    )
    assert actual.count(b"\0") == len(cases), f"{name} returned a partial batch"
    if reference:
        # Keep EditorConfig::find's fixture and all native build products
        # inside the temporary directory.
        output = subprocess.check_output(
            [reference[name == "multi"]], input=raw, cwd=tmp
        )
        assert output.count(b"\0") == len(cases), (
            f"{name} reference batch was truncated"
        )
        for i, (case, expected, received) in enumerate(
            zip(cases, output.split(b"\0"), actual.split(b"\0"))
        ):
            assert expected == received, (
                f"{name} case {i} {case!r}\nHelix {expected!r}\nGoose {received!r}"
            )
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == EXPECTED[name], (
        f"{name} produced {digest}, expected {EXPECTED[name]}. "
        "Run with --reference-dir to compare individual cases."
    )
    print(f"{len(cases)} {name} cases passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference-dir",
        type=Path,
        help="Cargo deps directory of a built Helix checkout",
    )
    args = parser.parse_args()
    subprocess.run(
        ["make", "build/test_core_parity", "build/test_core_workspace"],
        cwd=ROOT,
        check=True,
    )
    with tempfile.TemporaryDirectory() as work:
        tmp = Path(work)
        reference = None
        if args.reference_dir:
            from core_reference import CORE, WORKSPACE, compile_adapter

            deps = args.reference_dir.resolve()
            reference = (
                compile_adapter(
                    deps,
                    tmp,
                    "workspace",
                    WORKSPACE,
                    [
                        "helix_core",
                        "grep_regex",
                        "grep_searcher",
                        "ignore",
                        "serde_json",
                    ],
                ),
                compile_adapter(deps, tmp, "core_cases", CORE, ["helix_core", "helix_stdx"]),
            )
        for name, source in [
            ("workspace", cases()),
            ("repeated_classes", repeated_classes()),
            ("limits", limits()),
            ("greedy", random_cases()),
            ("byte_workspace", byte_cases()),
            ("multi", multiline()),
            ("input_bytes", [*encodings(), *malformed_bytes(), *binary_blocks()]),
            ("gitignore", loaders(False)),
            ("editorconfig", loaders(True)),
            ("language", languages()),
        ]:
            batch(name, source, reference, tmp)
        # A search by several processes finds what a single one finds.
        subprocess.run(
            [ROOT / "build/test_core_workspace", *ACCESS, tmp / "tree"], check=True
        )


if __name__ == "__main__":
    main()
