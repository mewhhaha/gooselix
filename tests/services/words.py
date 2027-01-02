"""Replay edits, extraction counts and word matches against helix-view."""
import argparse
from collections import Counter
import hashlib
import itertools
from pathlib import Path
import os
import random
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
WORDS = Path(os.environ.get("GOOSE_HELIX_TEST_WORDS", ROOT / "build/test_words")).resolve()
EXPECTED = "860f9472cebcce632a1efa817d2db2a1009821019b8c013a26c56eebb4fc1949"

REFERENCE = r"""
use helix_core::{chars::char_is_word, movement, Range, Rope};
use helix_view::handlers::word_index::bench;
use std::io::{self, Read, Write};

fn main() {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input).unwrap();
    let mut out = io::BufWriter::new(io::stdout().lock());
    for row in input.split_terminator('\0') {
        let (text, patterns) = row.split_once('\x01').unwrap();
        let rope = Rope::from_str(text);
        let doc = rope.slice(..);
        let cursor = doc.len_chars();
        let mut start = cursor;
        if cursor != 0 && !doc.char(cursor - 1).is_whitespace() {
            let at = movement::move_prev_word_start(doc, Range::point(cursor), 1).head;
            if doc.get_char(at).is_some_and(char_is_word) { start = at; }
        }
        write!(out, "{}\x01", doc.char_to_byte(start)).unwrap();
        for word in bench::words(doc) {
            write!(out, "{word}\x02").unwrap();
        }
        let index = bench::WordIndex::default();
        bench::add_document(&index, &rope);
        for pattern in patterns.split('\x01') {
            out.write_all(&[1]).unwrap();
            for label in index.matches(pattern) {
                write!(out, "{label}\x02").unwrap();
            }
        }
        out.write_all(&[0]).unwrap();
    }
}
"""


def compile_reference(root, deps):
    # A target directory can contain several dependency configurations.
    def libs(crate):
        return sorted(deps.glob(f"libhelix_{crate}-*.rlib"),
                      key=lambda p: p.stat().st_mtime_ns, reverse=True)

    target = root / "words"
    src = root / "words.rs"
    src.write_text(REFERENCE)
    cmd = [os.environ.get("RUSTC", "rustc"), "--edition=2021", str(src), "-L", f"dependency={deps}",
           "-o", str(target)]
    error = ""
    for view, core in itertools.product(libs("view"), libs("core")):
        result = subprocess.run([*cmd, "--extern", f"helix_core={core}", "--extern", f"helix_view={view}"],
                                capture_output=True, text=True)
        if result.returncode == 0:
            return target
        error = error or result.stderr
    raise RuntimeError("Build helix-view with --features bench,term first.\n" + error)


def cases(corpora):
    # Pin the order as each row is an incremental update of the last one.
    patterns = ["a", "al", "alp", "alpha", "Al", "AlP", "ál", "b", "be", "", "omega"]
    yield "alpha alphabet Alpine álphabet beta almanac ALPHA omega", patterns
    yield "alpha alphabet Alpine álphabet beta almanac ALPHA omega alphonse", patterns
    yield "alphonse", patterns
    yield "", patterns
    tokens = ["alpha", "αβγ", "Ωμέγα", "ALPHA", "fôoBar", "fooBar", "foobar", "_ab", "next_42",
              "💬", "👩‍💻", "✈️", "á", "ä", "ébc", "हिन्दी", "한국어", "漢字あ", "가", "а́бв",
              "ABC", "ß", "🇦🇲", "İ", "привет", "Å", "!!!", " ", ".\n", "\r\n", "\t", "\u0301"]
    for token in tokens + ["_" * n for n in (1, 2, 3, 49, 50, 51, 5000)]:
        yield token + " - " + token, ["", token, token[:1], token[:2], "A", "α", "zz"]
    rng = random.Random(89012613)
    for _ in range(125):
        text = " ".join(rng.choices(tokens, k=18))
        for _ in range(32):
            start = rng.randrange(0, len(text) + 1)
            end = min(len(text), start + rng.randrange(0, 5))
            text = text[:start] + "".join(rng.choices(tokens, k=rng.randrange(4))) + text[end:]
            prefix = rng.choice(tokens)
            yield text, [prefix[:1], prefix[:2], prefix[:3], "a", "ab", "Al", "e", "é", "α", "Ω", ""]
    # The fork uses parallel scoring above 32,768 entries. Large lists and
    # empty matches also exercise cache admission and slot reuse.
    data = " ".join(f"parse_{'é' if n % 2 == 0 else 'ascii'}_buffer_{n}" for n in range(40000))
    yield data, ["pbf", "Pb", "é", "xyz", "pb39999"]
    yield "parse_ascii_buffer_40000", ["p", "pb", "pb4", "pb39"]
    if corpora:
        for path in sorted(corpora.glob("*.txt")):
            yield path.read_text(), ["", "the", "word", "code", "hello", "A"]


def normalized(data):
    for line in data.split(b"\0")[:-1]:
        fields = line.split(b"\1")
        # Iteration and ties follow the Rust hash table's random seed.
        yield [fields[0], *(b"\2".join(sorted(value.split(b"\2"))) for value in fields[1:])]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--corpora", type=Path, help="helix-view/benches/texts in the matching checkout")
    args = parser.parse_args()
    if args.corpora and (not args.reference_dir or not any(args.corpora.glob("*.txt"))):
        parser.error("--corpora requires --reference-dir and the directory of text fixtures")
    specs = list(cases(args.corpora))
    wire = b"".join("\1".join([text, *patterns]).encode() + b"\0" for text, patterns in specs)
    goose = subprocess.check_output([WORDS, "--allow-files", "/", "--allow-env", "*", "--"], input=wire)
    rows = list(normalized(goose))
    assert len(rows) == len(specs), (len(rows), len(specs))
    total = sum(len(row) for row in rows)
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = compile_reference(Path(work), args.reference_dir.resolve())
            reference = subprocess.check_output([exe], input=wire)
        failures = Counter()
        for (text, patterns), got, ref in zip(specs, rows, normalized(reference), strict=True):
            for i, (actual, expected) in enumerate(zip(got, ref, strict=True)):
                if actual == expected:
                    continue
                check = "cursor" if i == 0 else "counts" if i == 1 else "matching"
                if failures[check] < 2:
                    print(check, repr(text[-76:]), repr(patterns[i - 2]) if i >= 2 else "",
                          "Goose", repr(actual[:90]), "Helix", repr(expected[:90]))
                failures[check] += 1
        assert not failures, failures
    digest = hashlib.sha256(b"\0".join(b"\1".join(row) for row in rows)).hexdigest()
    if not args.corpora:
        assert digest == EXPECTED, (digest, "Run --reference-dir for a live comparison")
    print(f"{total} word-index and completion checks passed over {len(rows)} revisions")


if __name__ == "__main__":
    main()
