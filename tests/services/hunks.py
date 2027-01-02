"""Compare VCS hunks and UTF-8 edits with the pinned Rust checkout.

By default, compare the serialized hunk streams with previously measured
digests. Supply --reference-dir target/debug/deps from the reference build
for a per-case comparison with helix_core and its imara-diff dependency.
"""

import argparse
import hashlib
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()
EXPECTED = {
    "hunks": "4ea2c0275ec5b26fc3e1d38360466deff9bc0c6ec7cb765ba812afd47557d3ba",
    "changes": "02e0953246bed024047690bb763c9cd17563f701555c800c4aa009772d66befb",
    "multiline": "bf5117fda571c0e1cb972b0793649f6bef2621942f28e4ab34bed9d8d721e297",
}
REFERENCE = r"""
use helix_core::{diff::compare_ropes, Rope};
use imara_diff::{Algorithm, Diff, IndentHeuristic, IndentLevel, InternedInput};
use std::io::{self, Read, Write};
fn main() -> io::Result<()> {
    let changes = std::env::args().nth(1).unwrap() == "--changes";
    let mut buffer = String::new();
    io::stdin().read_to_string(&mut buffer)?;
    let mut out = io::BufWriter::new(io::stdout());
    for pair in buffer.split_terminator('\0') {
        let (a, b) = pair.split_once('\x01').unwrap();
        let before = Rope::from_str(a);
        let after = Rope::from_str(b);
        if changes {
            let tx = compare_ropes(&before, &after);
            let mut delta = 0isize;
            for (p, q, insert) in tx.changes_iter() {
                let x = before.char_to_byte(p);
                let y = before.char_to_byte(q);
                let u = (x as isize + delta) as usize;
                let v = u + insert.as_ref().map_or(0, |s| s.len());
                write!(out, "{x},{y},{u},{v};")?;
                delta = v as isize - y as isize;
            }
        } else {
            let mut input = InternedInput::default();
            input.update_before(before.lines().map(|line| line.to_string()));
            input.update_after(after.lines().map(|line| line.to_string()));
            let mut diff = Diff::compute(Algorithm::Histogram, &input);
            diff.postprocess_with_heuristic(&input, IndentHeuristic::new(|token| {
                IndentLevel::for_ascii_line(input.interner[token].bytes(), 4)
            }));
            for h in diff.hunks() {
                write!(out, "{},{},{},{};", h.before.start, h.before.end, h.after.start, h.after.end)?;
            }
        }
        writeln!(out)?;
    }
    out.flush()
}
"""


def line_pairs():
    rng = random.Random(14734)
    lines = ["", "  ", "fn f() {", "    body();", "\tfoo();", "}", "    if condition {",
             "        return;", "    }", "💡", " \tcall();", "  // note"]
    for i in range(12000):
        pool = lines[:rng.randint(3, len(lines))]
        before = [rng.choice(pool) for _ in range(rng.randrange(40))]
        after = before.copy()
        for _ in range(i % 4 + 1):
            pos = rng.randint(0, len(after))
            after[pos:pos + rng.randrange(6)] = [rng.choice(pool) for _ in range(rng.randrange(6))]
        a = "".join(s + "\n" for s in before)
        b = "".join(s + "\n" for s in after)
        yield a[:-1] if i % 11 == 0 else a, b[:-1] if i % 13 == 0 else b

    # These inputs exceed Histogram's occurrence threshold and can fall
    # back to Myers. Hunk merging still runs after the algorithm switch.
    for _ in range(200):
        before = ["same"] * rng.randint(70, 180)
        after = before.copy()
        for _ in range(3):
            before.insert(rng.randrange(len(before)), "one")
            after.insert(rng.randrange(len(after)), "two")
        yield "\n".join(before), "\n".join(after)


def char_pairs():
    rng = random.Random(14734)
    alphabet = "abcd界💡e\u0301[ ╗"
    for _ in range(12000):
        pool = alphabet[:rng.randint(2, len(alphabet))]
        a = "".join(rng.choice(pool) for _ in range(rng.randrange(45)))
        b = "".join(rng.choice(pool) for _ in range(rng.randrange(45)))
        yield a, b
    for _ in range(50):
        size = rng.randint(450, 1250)
        yield ("".join(rng.choice(alphabet) for _ in range(size)),
               "".join(rng.choice(alphabet) for _ in range(size)))

    # Nonminimal edits produced by pruning common characters surrounded
    # by unmatched ones. A shortest-edit oracle alone would miss these.
    yield "ddb", "bdbcccb"
    yield "ddd", "acabbdcd"
    yield "baddcbddbbdccadbbdbad", "cccc"
    yield "cacdcd", "abbaaa"
    yield "aaaa", "cadcbbccbcddccbcbcadccaaaddd"
    yield "bbbaba", "adccbdaadac"
    yield "dabddbbdd", "acccbca"


def check(name, pairs, reference):
    mode = "--hunks" if name == "hunks" else "--changes"
    data = "".join(a + "\x01" + b + "\0" for a, b in pairs).encode()
    args = [SERVICES, "--allow-files", "/", "--allow-env", "*", "--", mode]
    actual = subprocess.check_output(args, input=data, timeout=90)
    assert actual.count(b"\n") == len(pairs), f"{name} returned a partial batch"
    if reference:
        output = subprocess.check_output([reference, mode], input=data, timeout=90)
        if output != actual:
            for i, (a, b) in enumerate(zip(output.splitlines(), actual.splitlines(), strict=True)):
                assert a == b, f"{name} case {i} {pairs[i]!r}\nHelix {a!r}\nGoose {b!r}"
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == EXPECTED[name], f"{name} produced {digest}. Use --reference-dir for details."
    print(f"{len(pairs)} {name} cases passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps from a Helix build")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        reference = None
        if args.reference_dir:
            sys.path.insert(0, str(ROOT / "tests"))
            from core_reference import compile_adapter

            reference = compile_adapter(args.reference_dir.resolve(), Path(tmp),
                                        "diff_reference", REFERENCE, ["helix_core", "imara_diff"])
        lines = list(line_pairs())
        check("hunks", lines, reference)
        check("changes", list(char_pairs()), reference)
        check("multiline", lines, reference)


if __name__ == "__main__":
    main()
