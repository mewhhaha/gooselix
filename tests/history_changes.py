"""Replay composed history changes against Helix's ChangeSet::compose."""

import argparse
from hashlib import sha256
from pathlib import Path
import random
import struct
import subprocess
import tempfile

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = "72b1d41267c0860a869ffcf566e70a3729bcd58a161cf1fb81170db2073937e7"
REFERENCE = r"""
use helix_core::{ChangeSet, Rope, Tendril};
use std::io::{self, Read, Write};

fn number(data: &mut &[u8]) -> usize {
    let n = u16::from_le_bytes(data[..2].try_into().unwrap());
    *data = &data[2..];
    usize::from(n)
}

fn text<'a>(data: &mut &'a [u8]) -> &'a str {
    let n = number(data);
    let (value, rest) = data.split_at(n);
    *data = rest;
    std::str::from_utf8(value).unwrap()
}

fn main() -> io::Result<()> {
    let mut buffer = vec![];
    io::stdin().read_to_end(&mut buffer)?;
    let mut data = buffer.as_slice();
    let mut out = io::BufWriter::new(io::stdout().lock());
    while !data.is_empty() {
        let original = Rope::from_str(text(&mut data));
        let mut doc = original.clone();
        let mut combined = ChangeSet::new(doc.slice(..));
        for _ in 0..number(&mut data) {
            let count = number(&mut data);
            let changes = (0..count).map(|_| {
                let start = doc.byte_to_char(number(&mut data));
                let end = doc.byte_to_char(number(&mut data));
                let value = text(&mut data);
                let insert = (!value.is_empty()).then(|| Tendril::from(value));
                (start, end, insert)
            });
            let delta = ChangeSet::from_changes(&doc, changes);
            assert!(delta.apply(&mut doc));
            combined = combined.compose(delta);
            let mut rows = vec![];
            let (mut x, mut z) = (0, 0);
            for (from, to, replacement) in combined.changes_iter() {
                let start = original.char_to_byte(from);
                let end = original.char_to_byte(to);
                let new_start = z + (start - x);
                let new_end = new_start + replacement.map_or(0, |s| s.len());
                rows.push([start, end, new_start, new_end]);
                x = end;
                z = new_end;
            }
            out.write_all(&u16::try_from(rows.len()).unwrap().to_le_bytes())?;
            for value in rows.into_iter().flatten() {
                out.write_all(&u16::try_from(value).unwrap().to_le_bytes())?;
            }
        }
    }
    out.flush()
}
"""


def sequences():
    yield "", [[(0, 0, "猫λ")], [(0, 1, "")], [(0, 1, "")], [(0, 0, "👋")]]
    yield "abc", [[(1, 2, "β")], [(1, 2, "b")], [(1, 1, "x"), (1, 1, "y"), (1, 2, "")]]
    yield "a\r\nb\nc", [[(1, 2, "")], [(1, 1, "\r"), (2, 3, "β")], [(0, 6, "")]]
    rng = random.Random(938411)
    alphabet = ["a", "b", "q", "é", "x", "z", "\n", "β", "🙂", "\r", "\r\n", "á", "🐈‍⬛", "白"]
    for _ in range(4096):
        initial = "".join(rng.choices(alphabet, k=rng.randrange(80)))
        length = len(initial)
        steps = []
        for _ in range(rng.randint(2, 12)):
            cursor = 0
            offset = 0
            edits = []
            for _ in range(rng.randint(1, 8)):
                a = rng.randint(cursor, length)
                b = min(a + rng.randrange(6), length)
                replacement = "".join(rng.choices(alphabet, k=rng.randrange(5)))
                if a == b and not replacement:
                    replacement = "β"
                edits.append((a, b, replacement))
                offset += len(replacement) - (b - a)
                cursor = b
                if cursor == length and rng.randrange(2):
                    break
            length += offset
            steps.append(edits)
        yield initial, steps


def payload(initial, steps):
    raw = initial.encode()
    result = bytearray(struct.pack("<H", len(raw)) + raw + struct.pack("<H", len(steps)))
    text = initial
    for changes in steps:
        result.extend(struct.pack("<H", len(changes)))
        for start, end, replacement in changes:
            value = replacement.encode()
            result.extend(struct.pack("<HHH", len(text[:start].encode()), len(text[:end].encode()), len(value)))
            result.extend(value)
        for start, end, replacement in reversed(changes):
            text = text[:start] + replacement + text[end:]
    return result


def decode(raw):
    at = 0
    while at < len(raw):
        count, = struct.unpack_from("<H", raw, at)
        at += 2
        yield list(struct.iter_unpack("<HHHH", raw[at:at + count * 8]))
        at += count * 8
    assert at == len(raw)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_snapshot")
    parser.add_argument("--reference-dir", type=Path)
    args = parser.parse_args()
    cases = list(sequences())
    data = b"".join(payload(*case) for case in cases)
    actual = subprocess.check_output([args.binary, "--", "--history"], input=data)
    total = sum(len(steps) for _, steps in cases)
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as tmp:
            exe = compile_adapter(args.reference_dir.resolve(), Path(tmp), "history",
                                  REFERENCE, ["helix_core"])
            expected = subprocess.check_output([exe], input=data)
            steps = ((s, t) for s, (_, changes) in enumerate(cases) for t in range(len(changes)))
            for (i, j), want, got in zip(steps, decode(expected), decode(actual), strict=True):
                assert want == got, (i, j, cases[i], want, got)
    assert sha256(actual).hexdigest() == EXPECTED, sha256(actual).hexdigest()
    print(f"{total} composed history states passed in {len(cases)} sequences")


if __name__ == "__main__":
    main()
