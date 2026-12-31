"""Check shared byte counts used by gix for file rename detection."""

import argparse
from hashlib import sha1, sha256
from pathlib import Path
import random
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from core_reference import compile_adapter

EXPECTED = "3da533257a7a7d80572b2837edcc7d6be8d5332fbd947f2013277045168d1904"
REFERENCE = r"""
use gix_imara_diff::{Algorithm, Diff, InternedInput, sources::byte_lines};
use std::io::{self, Read, Write};

fn record<'a>(src: &mut &'a [u8]) -> &'a [u8] {
    let n = usize::from(u16::from_le_bytes(src[..2].try_into().unwrap()));
    let (result, tail) = src[2..].split_at(n);
    *src = tail;
    result
}

fn main() -> io::Result<()> {
    let mut buffer = Vec::new();
    io::stdin().read_to_end(&mut buffer)?;
    let mut src = &buffer[..];
    let mut out = io::BufWriter::new(io::stdout().lock());
    while !src.is_empty() {
        let old = record(&mut src);
        let new = record(&mut src);
        let tokens = InternedInput::new(byte_lines(old), byte_lines(new));
        for algorithm in [Algorithm::Myers, Algorithm::MyersMinimal, Algorithm::Histogram] {
            let diff = Diff::compute(algorithm, &tokens);
            let mut shared = old.len();
            for hunk in diff.hunks() {
                for &line in &tokens.before[hunk.before.start as usize..hunk.before.end as usize] {
                    shared -= tokens.interner[line].len();
                }
            }
            out.write_all(&u16::try_from(shared).unwrap().to_le_bytes())?;
        }
    }
    out.flush()
}
"""


def cases():
    atoms = [b"", b"\n", b"a", b"a\n", b"a\r\n", b"a\nb\n", b"b\na", b"a\nzzzzz", b"\n\n\n",
             b"a\r\nb\r\n", b"a\nb\r\n", b"a\n\nb", b"foo\nbar\n", b"a" * 140 + b"\nz\n"]
    for raw in atoms:
        for new in atoms + [raw + b"\n", raw.rstrip() + b"c", b"\n" + raw, b"x\n" + raw,
                            raw.rstrip(), raw.replace(b"\n", b"\r\n"), raw.replace(b"b", b"c")]:
            yield raw, new

    words = [b"\n", b"x\n", b"a\n", b"b\n", b"a\n", b"\n", b"a\n", b"y\n", b"abcdefghij\n",
             "こんにちは\n".encode(), b"   \r\n", b"b\n", b"c\n", b"abc\xffdef\n"]
    rng = random.Random(681051)
    for count, limit in ((13000, 25), (700, 150), (120, 640)):
        for _ in range(count):
            old = rng.choices(words, k=rng.randint(1, limit))
            new = old.copy()
            for _ in range(rng.randrange(1, len(old) + 1)):
                at = rng.randrange(0, len(new))
                new[at:at + rng.randint(0, 3)] = rng.choices(words, k=rng.randint(0, 3))
                if not new:
                    break
            if rng.randrange(3) == 0:
                rng.shuffle(new)
            if new and rng.randrange(3) == 0:
                new[-1] = new[-1].rstrip()
            yield b"".join(old), b"".join(new)

    # Common tokens surrounded by large blocks missing from the other
    # side. Both sides of the pruning window have a radius of 100.
    for left in [99, 100, 101, 200, 300]:
        for right in [0, 1, 25, 50, 100, 150]:
            old = b"old\n" * left + b"common\n" * 55 + b"missing\n" * right
            new = b"new\n" + b"common\n" * 100 + b"added\n" * 50
            yield old, new
            yield new, old


def check_blob_names(binary):
    # Boundaries in both the payload and the decimal length in Git's header.
    rng = random.Random(7382)
    sizes = [*range(512), 999, 1000, 1001, 4095, 4096, 4097, 9999, 10000, 10001, 65535]
    payloads = [rng.randbytes(n) for n in sizes]
    data = b"".join(struct.pack("<H", len(v)) + v for v in payloads)
    output = subprocess.check_output([binary, "--", "blob-name"], input=data)
    assert len(output) == len(sizes) * 52
    for i, payload in enumerate(payloads):
        blob = f"blob {len(payload)}\0".encode() + payload
        expected = sha1(blob, usedforsecurity=False).digest() + sha256(blob).digest()
        assert output[52 * i:52 * (i + 1)] == expected, len(payload)
    print(f"{2 * len(sizes)} Git blob names matched")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_git")
    parser.add_argument("--reference-dir", type=Path, help="directory with Helix's compiled dependencies")
    args = parser.parse_args()
    binary = args.binary.resolve()
    check_blob_names(binary)
    pairs = list(cases())
    data = b"".join(struct.pack("<H", len(v)) + v for pair in pairs for v in pair)
    output = subprocess.check_output([binary, "--", "similarity"], input=data)
    assert len(output) == len(pairs) * 6
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as tmp:
            reference = compile_adapter(args.reference_dir.resolve(), Path(tmp), "similarity",
                                        REFERENCE, ["gix_imara_diff"])
            expected = subprocess.check_output([reference], input=data)
            for pair, actual, wanted in zip(pairs, struct.iter_unpack("<HHH", output),
                                            struct.iter_unpack("<HHH", expected), strict=True):
                assert actual == wanted, (pair, wanted, actual)
    assert sha256(output).hexdigest() == EXPECTED, sha256(output).hexdigest()
    print(f"{3 * len(pairs)} Git rename similarity checks passed")


if __name__ == "__main__":
    main()
