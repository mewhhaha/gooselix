"""Check both Rust Debug quote styles on every Unicode scalar."""

import argparse
import hashlib
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "26a7d93ab44c6ec322e2e4c208aaf981afa8c0e9bcd17d28b4f4a81ae84a3b51"
REFERENCE = r"""
use std::io::{self, Write};

fn main() -> io::Result<()> {
    let mut out = io::BufWriter::new(io::stdout().lock());
    for x in 0..=0x10ffff {
        let Some(c) = char::from_u32(x) else { continue };
        let mut buf = [0; 4];
        writeln!(out, "{c:?} {:?}", c.encode_utf8(&mut buf))?;
    }
    Ok(())
}
"""


def compare(actual, work):
    path = work / "reference.rs"
    path.write_text(REFERENCE)
    reference = work / "reference"
    subprocess.run(["rustc", "--edition", "2024", "-O", path, "-o", reference], check=True)
    expected = subprocess.check_output([reference])
    if expected != actual:
        # One record per scalar. Surrogates have no Rust char value.
        for i, (want, got) in enumerate(zip(expected.splitlines(), actual.splitlines(), strict=True)):
            if want != got:
                scalar = i if i < 0xD800 else i + 0x800
                raise AssertionError(f"U+{scalar:04X} produced {got!r}, expected {want!r}")
        raise AssertionError("Mismatched record endings")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rust", action="store_true", help="compare directly with the Rust toolchain on PATH")
    args = parser.parse_args()
    subprocess.run(["make", "-s", "build/test_debug_text"], cwd=ROOT, check=True)
    output = subprocess.check_output([ROOT / "build/test_debug_text", "--"])
    if args.rust:
        with TemporaryDirectory() as work:
            compare(output, Path(work))
    assert output.count(b"\n") == 0x110000 - 0x800
    assert hashlib.sha256(output).hexdigest() == DIGEST, "Unexpected quoting. Recheck with --rust."
    print("Both quote styles matched for all 1,112,064 Unicode scalars")


if __name__ == "__main__":
    main()
