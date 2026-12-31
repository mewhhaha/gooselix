"""Replay branch, repeat and line-boundary searches against Helix's rope matcher."""

import argparse
import hashlib
from pathlib import Path
import random
import re
import subprocess
import tempfile

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use helix_core::{Rope, RopeSlice};
use helix_stdx::rope::{Config, RegexBuilder, RopeSliceExt};
use regex_cursor::engines::meta;
use std::io::{self, Read, Write};

fn main() -> io::Result<()> {
    let mode = std::env::args().nth(1);
    let contiguous = mode.as_deref() == Some("contiguous");
    let mut builder = RegexBuilder::new();
    if mode.as_deref() == Some("unfiltered") {
        builder.configure(meta::Config::new().auto_prefilter(false));
    }
    let mut cases = String::new();
    io::stdin().read_to_string(&mut cases)?;
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    for line in cases.split_terminator('\0') {
        let mut fields = line.splitn(4, '\t');
        assert_eq!(fields.next(), Some("R"));
        let crlf = fields.next() == Some("1");
        let pattern = fields.next().unwrap();
        let text = fields.next().unwrap();
        let doc = Rope::from_str(text);
        let slice = if contiguous { RopeSlice::from(text) } else { doc.slice(..) };
        if mode.as_deref() == Some("chunks") {
            let sizes: Vec<_> = doc.chunks().map(str::len).collect();
            write!(out, "{sizes:?}\0")?;
            continue;
        }
        let config = Config::new().multi_line(true).crlf(crlf);
        if let Ok(re) = builder.syntax(config).build(pattern) {
            let mut spans = re.find_iter(slice.regex_input());
            for hit in re.captures_iter(slice.regex_input()) {
                let whole = hit.get_group(0).unwrap();
                assert_eq!(spans.next().map(|m| m.start()..m.end()), Some(whole.start..whole.end));
                for i in 0..hit.group_len() {
                    if i != 0 { write!(out, ":")?; }
                    if let Some(span) = hit.get_group(i) {
                        write!(out, "{},{}", span.start, span.end)?;
                    } else {
                        write!(out, "-1,-1")?;
                    }
                }
                write!(out, ";")?;
            }
            assert!(spans.next().is_none());
        } else {
            write!(out, "!")?;
        }
        write!(out, "\0")?;
    }
    out.flush()
}
"""


def branches():
    rng = random.Random(380163)
    atoms = [
        "", "a", "b", "abc", "A", "B", ".", "ß", "ſ", "Σ", "私", "👋", "[abc]", "[^ab]", "[[:lower:]]",
        "[a-a]", "[a&&b]", r"\b", r"\b{start-half}", r"\b{end}", r"\B", r"\d", "^", "$", "(a?)", "()",
        "(a|b)", "([Aa])", "(a)+", "K", "(a*?)", "[a-z]", "(?:|a)", r"\w", "(a*)?", "(a)?", "(a|ab|bb)",
        "(b+)", "([ab]+?)", r"\A", r"\z", "[0-9]", r"\s", "[A-Fa-f0-9]", "[q@]", "([\\n\\r])",
    ]
    repeats = [
        "", "", "?", "+", "*", "??", "*?", "+?", "{0}", "{0,}", "{0,2}", "{3,5}", "{1,}",
        "{1,3}?", "{0,3}?", "{2,}", "{2,4}?", "{2}",
    ]
    groups = ["", "", "?:", "?i:", "?m:", "?R:", "?U:", "?-m:", "?s:", "?i-u:"]

    def part(depth):
        if depth and rng.random() < 0.58:
            body = "".join(part(depth - 1) for _ in range(rng.choice([1, 1, 1, 2, 2, 3])))
            if rng.random() < 0.3:
                body += "|" + part(depth - 1)
            atom = "(" + rng.choice(groups) + body + ")"
        else:
            atom = rng.choice(atoms)
        return atom + rng.choice(repeats)

    samples = [
        "", "a", "bbbabaa", "AAbbaabAa\r\nbaa", "ababbbaaa", "aabaa", "ABaBaAbbaBB", "aabab aaaaaaaa 11\nαKſ",
        "aaabaaa\naba", "ABA\r\nΣσ", "aaaabbbb", "bbaabbaabbaa", "ba" * 16, "a" * 17, "私👋私Aba 99 q@",
    ]
    for i in range(12000):
        flags = rng.choice(["", "(?U)", "(?i)", "(?-m)", "(?mR)", "(?s)", ""])
        pattern = part(3)
        if i % 3 == 0:
            pattern += "|" + part(1)
        yield i % 2, flags + pattern, rng.choice(samples)


def long_lines():
    for pattern in [
        r"HTTP|https?://", r"(?:\$|@|Q)\w+", r"\d+", r"[A-Z]{2,6}", "^Goose", r"\bΣ+", r"\b(?i)Σα",
        "(a)?[A-C]+", "Goose|HTTP", r"(test|toast|tester)\w+", r"(?:ab)?foo|1234", r"\b(let|var|fn)\b",
        r"(?i)\b(kill|stop)\b", r"^(?:let|var|fn)\s+", r"\b[0-9A-Fa-f]{3}\b", r"\bſ+|\bK+", r"(?i)(Σα|🦆)",
        "(?:ab|ac|🤦)+", "(?:α?)*x", r"^[^ \t]+$", r"^(?:\r?\n|$)", "(*", "(?:(?:)|)*z", r"[[:upper:]]+$",
    ]:
        for i in range(48):
            filler = ["_", "τ", "♣", "🙌"][i % 4]
            n = (961 + i) // len(filler.encode())
            text = filler * n + "abc HTTP https://a\nΣα σΑ @id Kſ\nvar fn kill ααx 🦆🤦\r\n"
            text += filler * n + "1234 test3 testerX ac 10A\rGoose\nfn say() { Q9 } ABC"
            yield i // 4 % 2, pattern, text


def prefix_offsets():
    # Place the first usable byte on every 8-byte lane, on both sides
    # of the polling boundary, and at the final possible position.
    examples = [
        (r"^go[0-9]", "\n", "go2"),
        (r"^go[0-9]", "\r", "go1"),
        (r"^go[0-9]", "\r\n", "go0"),
        (r"(?:x|go)2", "gpgpgo", "go2"),
        (r"([qQ])abc", "qoQa", "qabc"),
        (r"(?i)\bkì", "kì ", "KÌ"),
        (r"(?i)s[aeiou]", "šš", "ſe"),
        (r"(?i)κλ", "αΉ", "ΚΛ"),
        (r"(?i)(?:δλ|κλ)", "ΏΈ", "Δλ"),
        (r"🦆+|🧑‍🍳", "🦅", "🦆"),
        (r"👋|🙌|私", "🦆", "🙌"),
        (r"[\r\n]{2,3}", "\r", "\n\r"),
        (r"(?i)(s|ſ)(k|K)", "S ", "ſK"),
        (r"(?i)SKx", "sKs", "ſKX"),
        (r"(?i)[a-z]+123", "?;", "Ks123"),
        (r"^x.*|$", "\rx\r\n", "x"),
        (r"(?:ß|é)Z", "äëä", "éZ"),
        (r"(?i:σ+)|\d+", "ςς", "123"),
    ]
    for pattern, before, suffix in examples:
        width = len(before.encode())
        for base in (32, 4096):
            for delta in range(-9, 9):
                text = "-" * (base + delta - width) + before + suffix
                for crlf in [0, 1]:
                    yield crlf, pattern, text


def class_runs():
    samples = [
        "", "X", "9876…123Ⅹ", "  \r\n αβ! ", "ΙΐΆα é İ 日本語 漢字", "aKkKſSσΣς", "💡🦆👋a🙌", "4567",
        "ẞßAa123_🐦 \t080,9", "\u007f\u0080\u00ff😀", "a" * 1030 + "λ" * 17 + "  012345\n",
    ]
    for atom in [
        r"\w", r"\W", r"\d", r"\s", "[a-z]", "(?i:[a-z])", "[A-Z_]", r"[\r\n]", "[🙌-🦆]",
        "[qQ]", r"[[:ascii:]]", r"\p{Greek}", "[α-ω&&[^π]]", r"(?-u:[a-z])", "[a&&b]",
    ]:
        for repeat in ["+", "+?", "{1}", "{2}", "{2,9}", "{3,8}?", "{4,}", "{1000,}"]:
            for i, text in enumerate(samples):
                yield i % 2, f"(({atom}){repeat})", text


def wildcard_spans():
    rng = random.Random(11123)
    literals = ["a", "b", "ab", "abab", "aba", "aa", "aab", "xy", "foo", "BAR", "z", "🐍", "日本", "Σ", "λ"]
    flags = ["", "(?i)", "(?s)", "(?U)", "(?si)", "(?-u:i){0}", "(?i-u:a){0}"]
    repeats = ["*", "+", "*?", "+?", "{0,}", "{2,}", "{3,}?", "{17,}", "{0,5}", "{4}"]
    middle = ["", "\r", "\n", "\r\n", "a", "λ", "🦆", "a\na", "λ" * 17, "abaaba"]
    for i in range(16000):
        a = rng.choice(literals)
        b = rng.choice(literals)
        atom = rng.choice([".", ".", ".", "(?s:.)", "(?-s:.)", "(?R:.)", "(.)"])
        gap = atom + rng.choice(repeats)
        pattern = rng.choice([f"{a}{gap}{b}", f"({a})({gap})({b})", f"(({a}){gap}{b})",
                              f"{a}({gap}{b})", f"({a}{gap}){b}", f"(?i:{a}){gap}(?-i:{b})"])
        if i % 2:
            pattern = rng.choice(flags) + pattern
        pieces = [a, b, a + b, a + a, b + b, a.swapcase(), b.swapcase(), rng.choice(middle), rng.choice(middle)]
        text = "".join(rng.choices(pieces, k=rng.randrange(1, 16)))
        yield rng.randrange(2), pattern, text
    for p in ["a.*a", "((a.*?)(a))", "(?s)(a)(.+)(aa)", "(?i)((ab){2})(.*)(ab)",
              "a(.{23,}?)b", "a(.*)(aab)", "(a.)(.*)b", "(?i)k(.*)s", "猫(.*?)(猫)", "(?i:a)(.+)(?-i:b)"]:
        for size in (1, 6, 8, 15, 970, 979, 981, 4095, 4096, 4097, 8194):
            for ch in ("a", "x", "λ"):
                yield size % 2, p, "abab猫aK" + ch * size + "aaaaaabſ猫\r\nabba\nababab"


def folded_wildcards():
    rng = random.Random(30017)
    pieces = ["K", "k", "K", "s", "S", "ſ", "kS", "Kſ", "ſK", "", "猫", "Å", "λ", "\r", "\n"]
    for _ in range(3000):
        left = rng.choice(["K", "ſ", "(s)(k)", "(K){2}", "sk", "ksk", "KkkK"])
        right = rng.choice(["S", "K", "(K)(S)", "((s){2})", "ks", "sks", "kSKk"])
        gap = rng.choice([".*", ".+?", ".{2,}", "(?s:.)*", "(?-s:.)+?", "(?R:.)+"])
        flags = rng.choice(["(?i)", "(?i)", "(?i)", "(?is)", "(?i-u)"])
        pattern = rng.choice([f"({left})({gap})({right})", f"({left}({gap}{right}))",
                              f"(({left}){gap})(){right}", f"{left}{gap}{right}"])
        yield rng.randrange(2), flags + pattern, "".join(rng.choices(pieces, k=rng.randrange(1, 120)))


def document_anchors():
    # Bound only absolute end assertions. A multiline $, nullable loop
    # or unanchored alternative can still match in the interior.
    rng = random.Random(7741321)
    patterns = [
        r"\z", r"\A|\z", r"\A.|.\n\z", r"(\A.)|((.)\r?\n\z)", r"(?-m:^.|.$)",
        r"\A(?s:.*)|.{1,2}\z", r"(?:\A|a)\z", r"(?-m:$)|(?m:^q)",
        r"(?m:^.|.\z)", r"(?m:\A.|.$)", r"(?:\A|.)*\z", r".{0,8}\z|a",
        r"(\A)?(?s:.)\z", r"\A(.{1,2})|(.{2,4})\z", r"(?i:\Ak|s\z)",
        r"((?:\A|b)\w{0,3})\z", r"((?:a?)*|b)\z", r"a\z|(?-m:b$)|\Aq",
        r"(?-m)(?:^q|(?:.|\n){0,7}$)", r"(?:\z|x\z)\b", r"(?:\Afoo|bar\z)",
    ]
    for atom in (".", "(?s:.)", "[abcſ🦆]", r"\w", "(?i:k|σ)", "(a|bb|🦆)", "[^a]", "(?:a?b?)"):
        for count in ("", "?", "{0,3}", "{2,6}?", "+"):
            patterns.append(r"(\A.{0,3})|(" + atom + count + r")\z")
    pieces = ["a", "b", "q", "\n", "\r\n", "a\u0301", "c", "k", "K", "ſ", "σ", "Σ", "私", "🦆"]
    samples = ["", "a", "K", "🦆", "\n", "\r\n", "\nq\r\n", "foo🦆bar", "x" * 2048 + "\n"]
    for _ in range(55):
        samples.append("".join(rng.choices(pieces, k=rng.randrange(1, 150))))
    for crlf in (0, 1):
        for pattern in patterns:
            for sample in samples:
                yield crlf, pattern, sample


SUITES = {
    "document anchors": (document_anchors, "ac95841f262ecce6ecde40a11cf89746328d1eeb161bb702fccb9906b0ac0bba"),
    "folded wildcards": (folded_wildcards, "089660da0e8bb46652da55dae71c5a208ac614a2990fd535e94a026c910b63b1"),
    "wildcard spans": (wildcard_spans, "f2cb611aa6fe6cc062294b937788fa0699e97a9275ca3b601f8582498d390182"),
    "class runs": (class_runs, "35793ced995e4f990792425ac0b0582e8dac8017793429e36278b13f96841bd4"),
    "prefix offsets": (prefix_offsets, "a49b51785bff1a5e77c89d9d6a6b83c980f52de838319a60a0a2076237dd85a6"),
    "branches": (branches, "5930dc667da72a68caa2ae53bf880055f54a8e1bba239b055863dd9f6bda21b7"),
    "long lines": (long_lines, "f0a9ee243a4f67d9cfa6d240e6194d1f18fcfb3793fe15707f5817abca381f0d"),
}


# Two defects of the pinned engines lose a valid match. Both come from the
# literal prefilter: the same engine without it finds every span below.
#
# regex-cursor skips a match that reaches across a chunk boundary if the
# preceding one ends a few bytes before that boundary. Ropey fills chunks
# up to 984 bytes, so the padding decides whether this happens.
CHUNKS = [
    # (pattern, padding, text, trailing filler, chunk sizes, reference, expected)
    (r"HTTP|https?://", 976, "HTTP https://", 464, [984, 469], "0,4;5,13;", "0,4;5,13;"),
    (r"HTTP|https?://", 977, "HTTP https://", 464, [984, 470], "0,4;", "0,4;5,13;"),
    (r"HTTP|https?://", 978, "HTTP https://", 464, [984, 471], "0,4;", "0,4;5,13;"),
    (r"HTTP|https?://", 979, "HTTP https://", 464, [984, 472], "0,4;5,13;", "0,4;5,13;"),
    (r"HTTP|https?://", 978, "HTTPhttps:// HTTP", 456, [984, 467], "0,4;13,17;", "0,4;4,12;13,17;"),
    (r"(?:ab)?foo|1234", 979, "foofoo", 464, [984, 465], "0,3;3,6;", "0,3;3,6;"),
    (r"(?:ab)?foo|1234", 980, "foofoo", 464, [984, 466], "0,3;", "0,3;3,6;"),
    (r"(?:ab)?foo|1234", 980, "foofoo 1234", 464, [984, 471], "0,3;7,11;", "0,3;3,6;7,11;"),
]
# regex-automata's DFA confuses the state after one iteration of a leading
# repetition with a start state. It then skips to the next candidate and
# forgets the match it already had. The regex crate shares this defect. It
# depends on neither padding nor chunks.
FORGOTTEN = [
    (r"((?:ab|ac)(A?))*a", "abA\na", "4,5:-1,-1:-1,-1;", "0,1:-1,-1:-1,-1;4,5:-1,-1:-1,-1;"),
    (r"(?s)(?:a.{0,2})*([ab]+)", "a私私私a", "10,11:10,11;", "0,1:0,1;10,11:10,11;"),
    (r"(?:abc)*a", "abca abc a", "0,4;9,10;", "0,4;5,6;9,10;"),
]

# Generated documents in the suites below that hit the chunk defect. In both
# "HTTP" ends seven bytes before the boundary, which "https" then crosses.
CHUNK_LOSSES = {"long lines": [12, 13]}


def shift(spans, offset):
    """Move spans relative to the padding to document positions."""
    return re.sub(r"\d+", lambda n: str(int(n[0]) + offset), re.sub(r"-1", "~", spans)).replace("~", "-1")


def boundary_cases():
    for pattern, padding, text, filler, chunks, lossy, expected in CHUNKS:
        document = "_" * padding + text + "_" * filler
        assert sum(chunks) == len(document)
        yield (0, pattern, document), shift(lossy, padding), shift(expected, padding), shift(expected, padding)
    for pattern, text, lossy, expected in FORGOTTEN:
        for padding in (0, 1, 977, 984, 2000):
            document = "_" * padding + text + "\n" * (padding // 2)
            yield (0, pattern, document), shift(lossy, padding), shift(lossy, padding), shift(expected, padding)


def check_boundaries(command, reference):
    cases, lossy, contiguous, expected = zip(*boundary_cases())
    data = encode(cases)

    def compare(program, wanted):
        rows = subprocess.check_output(program, input=data, timeout=30).decode().split("\0")[:-1]
        for case, got, want in zip(cases, rows, wanted, strict=True):
            assert got == want, (program[-1], case[1], case[2].strip("_\n"), got, want)

    compare(command, expected)
    if reference:
        compare([reference], lossy)
        compare([reference, "contiguous"], contiguous)
        compare([reference, "unfiltered"], expected)
        sizes = subprocess.check_output([reference, "chunks"], input=data).decode().split("\0")
        assert sizes[:len(CHUNKS)] == [str(fixture[4]) for fixture in CHUNKS]
    print(f"{len(cases)} matches lost by the reference prefilter checked")


def encode(cases):
    return "".join(f"R\t{crlf}\t{pat}\t{text}\0" for crlf, pat, text in cases).encode()


def check(name, cases, digest, command, reference):
    data = encode(cases)
    actual = subprocess.check_output(command, input=data, timeout=120)
    assert actual.count(b"\0") == len(cases)
    if reference:
        expected = subprocess.check_output([reference], input=data, timeout=240)
        records = actual.split(b"\0")
        rows = zip(expected.split(b"\0"), records, strict=True)
        mismatches = [i for i, (want, got) in enumerate(rows) if want != got]
        # Any other difference is a regression, even if both engines agree
        # with it on contiguous text.
        assert mismatches == CHUNK_LOSSES.get(name, []), (name, mismatches[:6])
        if mismatches:
            samples = encode([cases[i] for i in mismatches])
            got = b"".join(records[i] + b"\0" for i in mismatches)
            for mode in ("contiguous", "unfiltered"):
                assert subprocess.check_output([reference, mode], input=samples, timeout=30) == got, (name, mode)
            print(f"{len(mismatches)} known {name} cases lose a match at a chunk boundary in the reference")
    result = hashlib.sha256(data + actual).hexdigest()
    assert result == digest, f"{name} digest {result}. Check with --reference-dir."
    print(f"{len(cases)} rope regex comparisons passed for {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_core_parity")
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps for helix_core and helix_stdx")
    args = parser.parse_args()
    command = [args.binary, "--allow-files", "/", "--allow-env", "*", "--"]
    with tempfile.TemporaryDirectory() as work:
        ref = None
        if args.reference_dir:
            ref = compile_adapter(args.reference_dir.resolve(), Path(work), "rope_search",
                                  REFERENCE, ["helix_core", "helix_stdx", "regex_cursor"])
        check_boundaries(command, ref)
        for name, (generate, digest) in SUITES.items():
            check(name, list(generate()), digest, command, ref)


if __name__ == "__main__":
    main()
