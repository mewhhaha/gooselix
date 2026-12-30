"""Verify the disk codecs against the exact encoding_rs version used by Helix.

The document layer uses strict conversion on both input and output. Compare
individual records so invalid byte sequences have an explicit error result.
"""
import argparse
import hashlib
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "96c84f68a029cef79463bd1f9dc6e02d6a6fc22cafb762faba19b19123560764"
REFERENCE = r"""
use encoding_rs::{Encoding, EncoderResult};
use std::io::{self, Read, Write};
fn main() {
    let mut input = Vec::new();
    io::stdin().read_to_end(&mut input).unwrap();
    let mut it = input.splitn(2, |&b| b == 0);
    let codec = Encoding::for_label(it.next().unwrap()).unwrap();
    let mut data = it.next().unwrap();
    let mut output = Vec::new();
    let mut scratch = [0; 256];
    while let Some((&n, rest)) = data.split_first() {
        let (bytes, next) = rest.split_at((n & 127) as usize);
        data = next;
        if n < 128 {
            match codec.decode_without_bom_handling_and_without_replacement(bytes) {
                Some(text) => {
                    output.push(text.len() as u8);
                    output.extend_from_slice(text.as_bytes());
                }
                None => output.push(255),
            }
        } else {
            let text = std::str::from_utf8(bytes).unwrap();
            let (result, _, written) = codec.new_encoder()
                .encode_from_utf8_without_replacement(text, &mut scratch, true);
            match result {
                EncoderResult::Unmappable(_) => output.push(255),
                EncoderResult::InputEmpty => {
                    output.push(written as u8);
                    output.extend_from_slice(&scratch[..written]);
                }
                _ => panic!("reference output too large"),
            }
        }
    }
    io::stdout().write_all(&output).unwrap();
}
"""


def four(index):
    return bytes([index // 12600 + 129, index // 1260 % 10 + 48,
                  index // 10 % 126 + 129, index % 10 + 48])


def byte_sequences(codec, single):
    # Every byte, then each two-byte prefix in the multibyte encodings.
    yield from (bytes([i]) for i in range(256))
    if codec in single:
        return
    yield from (i.to_bytes(2, "big") for i in range(65536))
    if codec == "ISO-2022-JP":
        for tag in [b"(B", b"(J", b"(I", b"$B", b"$@"]:
            start = b"\x1b" + tag
            yield start
            yield start + start
            yield from (start + bytes([i]) for i in range(256))
            if tag[0] == 36:
                yield from (start + bytes([a, b]) + b"\x1b(B"
                            for a in range(32, 128) for b in range(32, 128))
    if codec == "EUC-JP":
        yield from (b"\x8f" + i.to_bytes(2, "big") for i in range(65536))
    if codec in ("GBK", "gb18030"):
        # All of the non-linear BMP, each boundary of the astral range
        # and a sample of the reserved pointers on either side.
        yield from (four(i) for i in range(39425))
        yield from (four(i) for i in range(39425, 1587600, 257))
        yield from map(four, [188999, 189000, 189001, 1237574, 1237575, 1237576])


def records(codec, single):
    for raw in byte_sequences(codec, single):
        yield False, raw
    # Exhaust the Basic Multilingual Plane. Big5 also has an index for CJK
    # Extension B and gb18030 encodes astral code points arithmetically.
    limit = 0x30000 if codec == "Big5" else 0x10000
    for cp in range(limit):
        if not 0xD800 <= cp <= 0xDFFF:
            yield True, chr(cp).encode()
    for cp in [0x10000, 0x10001, 0x1F600, 0x100000, 0x10FFFF]:
        yield True, chr(cp).encode()
    for text in ["¥abc\\¥~", "ABC日本語¥ 食~", "ｶﾅ日本語Ａ", "中文 € עברית", "東京\n日本", "a\x1bb"]:
        yield True, text.encode()


def data_for(codec, single):
    data = bytearray(codec.encode() + b"\0")
    count = 0
    for encode, record in records(codec, single):
        count += 1
        data.append(len(record) + 128 * encode)
        data.extend(record)
    return data, count


def unpack(data):
    pos = 0
    while pos < len(data):
        length = data[pos]
        pos += 1
        if length == 255:
            yield None
        else:
            yield data[pos:pos + length]
            pos += length


def check(oracle):
    table = (ROOT / "src/view/encoding_labels.goose").read_text()
    single = set(re.findall(r'if name == "([^"]+)"', table))
    codecs = single | {"ISO-2022-JP", "EUC-JP", "EUC-KR", "gb18030", "GBK", "Shift_JIS", "Big5"}
    assert len(codecs) == 36
    total = 0
    digest = hashlib.sha256()
    errors = 0
    for codec in sorted(codecs):
        data, count = data_for(codec, single)
        got = subprocess.check_output([ROOT / "build/test_codecs", "--"], input=data)
        digest.update(codec.encode() + b"\0")
        digest.update(got)
        total += count
        if oracle:
            expected = subprocess.check_output([oracle], input=data)
            if got != expected:
                bad = 0
                for item, answer, ref in zip(records(codec, single), unpack(got), unpack(expected), strict=True):
                    if answer != ref:
                        if bad < 4:
                            print(codec, item, "got", answer, "expected", ref, flush=True)
                        bad += 1
                print(codec, bad, "differences", flush=True)
                errors += bad
    assert errors == 0, errors
    assert digest.hexdigest() == DIGEST, (digest.hexdigest(), "Rerun with --reference-dir to compare records")
    print(f"{total} codec conversions across {len(codecs)} encodings passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="target/debug/deps from the reference editor")
    args = parser.parse_args()
    if not args.reference_dir:
        check(None)
        return
    deps = args.reference_dir.resolve()
    lib = max(deps.glob("libencoding_rs-*.rlib"), key=lambda f: f.stat().st_mtime)
    with tempfile.TemporaryDirectory() as work:
        exe = Path(work) / "reference"
        subprocess.run(["rustc", "--edition=2021", "-O", "-", "-L", f"dependency={deps}",
                        "--extern", f"encoding_rs={lib}", "-o", exe], input=REFERENCE.encode(), check=True)
        check(exe)


if __name__ == "__main__":
    main()
