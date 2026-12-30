"""Compare the editor's unmarked-input encoding probe with chardetng 1.0."""

import argparse
import hashlib
import random
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = {
    "small": "aed43cacacbb7f512b35ec6f6e407881618ba0396aa41612040b9b4ebbeb430c",
    "scripts": "00b66893e7cc9be3544dc93668d0baa9311edc04f3ae3f0cda983a1791cae7e1",
    "malformed": "23931750471dd1bdba20a9256822105dda1157c5c2f2d0987a0c226d496abf64",
    "cjk": "47154831c5f251c22d079287f82023ebf9fea0d8adb28371b1a42779346e55bb",
    "boundary": "37a26e9f5ebe22d74d98d7e685443b8fbac96ec8d58e9cda025d1e458cc36dbd",
}

# This reproduces the no-BOM, no-override branch of read_and_detect_encoding
# in helix-view/src/document.rs. Helix gives the detector the full buffer.
REFERENCE = r"""
use chardetng::{EncodingDetector, Iso2022JpDetection, Utf8Detection};
use std::io::{self, Read, Write};

fn main() -> io::Result<()> {
    let mut raw = Vec::new();
    io::stdin().read_to_end(&mut raw)?;
    let mut out = io::BufWriter::new(io::stdout().lock());
    for line in raw.split(|&b| b == b'\n').filter(|line| !line.is_empty()) {
        let mut sample = [0u8; 8192];
        for (byte, hex) in sample.iter_mut().zip(line[1..].chunks_exact(2)) {
            *byte = u8::from_str_radix(std::str::from_utf8(hex).unwrap(), 16).unwrap();
        }
        let mut detector = EncodingDetector::new(Iso2022JpDetection::Allow);
        detector.feed(&sample, line.len() == 1);
        writeln!(out, "{}", detector.guess(None, Utf8Detection::Allow).name())?;
    }
    out.flush()
}
"""


def small():
    yield b""
    for b in range(256):
        yield bytes([b])
    for n in range(65536):
        yield n.to_bytes(2, "big")


def scripts():
    texts = [
        ("cp1252", "Ce matin, près de la rivière, Élodie a préparé un café au lait."),
        ("cp1252", "Þetta er íslenskur texti með bókstöfunum ö, á, þ og ð."),
        ("cp1250 iso8859_2", "Łódź jest pięknym miastem. Zażółć gęślą jaźń."),
        ("cp1257 iso8859_13 iso8859_4", "Šodien ārā spīd saule un putni dzied dārzā."),
        (
            "cp1251 iso8859_5 cp866 koi8_u",
            "Сегодня утром за окном начался сильный дождь.",
        ),
        ("cp1251 koi8_u", "Сьогодні країна вітає своїх нових друзів."),
        ("cp1253 iso8859_7", "Καλημέρα σε όλους τους φίλους από την Αθήνα."),
        ("cp1254", "İstanbul Boğazı bugün güneşli ve rüzgârlı."),
        ("cp1255 iso8859_8", "שלום עולם! בוקר טוב, איך אפשר לעזור לך היום?"),
        ("cp1255 iso8859_8", "שלום עולם! בוקר טוב, איך אפשר לעזור לך היום?"[::-1]),
        ("cp1256 iso8859_6", "مرحبا بكم في هذه المدينة الجميلة في فصل الربيع."),
        ("cp1256", "اين يک متن فارسي است و مي‌توان آن را خواند."),
        ("cp1258", "Tiệng Việt có nhiều nguyên âm và thanh điệu."),
        ("cp874", "วันนี้ท้องฟ้าสดใสและมีแสงแดดอ่อนในตอนเช้า"),
        ("gbk gb18030", "今天早上北京的天气很好，大家都在公园里散步。"),
        ("big5 cp950", "這是一份繁體中文文件，記錄今天早上的天氣。"),
        ("euc_jp cp932 iso2022_jp", "日本語の文章です。今日はとても良い天気ですね。"),
        ("cp932 euc_jp", "ｶﾞｯｺｳ ｺﾝﾆﾁﾊ ｳﾞｧｲｵﾘﾝ はんかくカタカナ"),
        ("euc_kr cp949", "오늘 서울은 하늘이 맑고 아주 좋은 날씨입니다."),
    ]
    for names, text in texts:
        for codec in names.split() + ["utf8"]:
            data = text.encode(codec)
            for i in range(1, len(data) + 1):
                yield data[:i]
            yield b"Title\n\n" + data * 5 + b"\r\n"
    for prefix in ("", "N", "n", "N.", "n.", "M", "D", "S", "3", "100", "IV", "X"):
        for symbol in ("ª", "º", "©"):
            for tail in (" ", "3", "abc", "\r\n"):
                yield f" {prefix}{symbol}{tail}".encode("cp1252")


def malformed():
    rng = random.Random(873969)
    for _ in range(4096):
        lo, hi = rng.choice([(0, 256), (128, 256), (0xA1, 0xFF), (0x80, 0xA0)])
        data = bytes(rng.randrange(lo, hi) for _ in range(rng.randrange(2, 61)))
        yield (
            rng.choice([b"", b"a", b"0 ", b"M", b"=" * 30])
            + data
            + rng.choice([b"", b" ", b" abc ", b"\r\n"])
        )
    escapes = [b"\x1b(" + bytes([c]) for c in b"IJB0"]
    escapes += [b"\x1b$" + bytes([c]) for c in b"BJI@"]
    escapes += [b"ABC", b"!!", b"\n", b"$3$3", b"~", b"\0", b"\x0e", b"\x0f"]
    for _ in range(512):
        yield b"".join(rng.choice(escapes) for _ in range(rng.randrange(2, 8)))


def cjk():
    rng = random.Random(129452)
    # Alternate kana, extensions, private-use code points and ASCII. Several
    # bytes double as single-byte punctuation before a possible ideograph.
    specials = [
        bytes.fromhex(h)
        for h in [
            "8140",
            "94ef",
            "eefa",
            "e340",
            "8faaa1",
            "8fa1ee",
            "81308130",
            "80",
            "fe",
            "ff",
            "fd",
            "fffa",
            "c9a1",
            "fefe",
            "874a",
            "cdde",
            "a37c",
            "c4cf",
            "ff9f",
            "8eb3",
            "b3",
            "20",
            "616263",
            "21",
            "8740",
            "95e5",
            "9a77",
            "90a1",
            "a9e2",
            "a341",
            "8446",
            "c9c9",
            "9ff0",
            "a1f5",
            "81a1",
            "eefe",
            "8ffc",
            "cff7",
            "f1f5",
        ]
    ]
    sets = [specials]
    for codec in (
        "big5",
        "cp950",
        "gbk",
        "gb18030",
        "euc_kr",
        "cp949",
        "euc_jp",
        "cp932",
    ):
        units = [b"! ", b" ", b"abc", b"Z", b"0"]
        for _ in range(1000):
            unit = chr(rng.randrange(0x3000, 0xE000)).encode(codec, errors="ignore")
            if unit:
                units.append(unit)
        sets.append(units)
    for _ in range(4096):
        units = rng.choice(sets)
        yield b"".join(rng.choice(units) for _ in range(rng.randrange(2, 27)))


def boundary():
    samples = [
        b"",
        b"\x1b",
        b"\x1b(",
        b"\x1b$",
        b"\x1b$B",
        b"\x1b$B$",
        b"\x1b$\x1b",
        b"\x1b$B$A",
        b"\x1b(B\x1b",
        b"\x1b(B\x1b$",
        b"\x1b(B\x1b$B",
        b"\x1b(J",
        b"\x1b(I",
        b"\x1b(I\x1b",
        b"\x1b(If",
        b"\x1b(I~",
        b"\x1b(D",
        b"\x1b$@\x7f",
        b"\x1b$B$$\x1b(A",
        b"\x1b(I\x0f",
        b"\x1b$B$$\x1b(B",
        b"\x1b$B$A\x1b(",
        b"\xf0\x90\xbf",
        b"\x81-",
        b"\x810\x82",
        b"\x810\x820",
        b"\x8f\xa2",
        b"\x8e\xf0",
    ]
    samples += [
        bytes([x])
        for x in (128, 191, 192, 193, 194, 223, 224, 237, 239, 240, 244, 245, 255)
    ]
    samples += [
        bytes([x, y])
        for x in (224, 237, 239, 240, 244)
        for y in (127, 128, 143, 144, 159, 160, 191, 192)
    ]
    for data in samples:
        for offset in range(-2, 3):
            yield b"a" * (8192 - len(data) + offset) + data


def batch(name, cases, reference):
    cases = list(cases)
    raw = "".join(f":{data.hex()}\n" for data in cases).encode()
    got = subprocess.check_output([ROOT / "build/test_detector", "--"], input=raw)
    assert got.count(b"\n") == len(cases)
    if reference:
        wanted = subprocess.check_output([reference], input=raw)
        for i, (a, b) in enumerate(
            zip(wanted.splitlines(), got.splitlines(), strict=True)
        ):
            assert a == b, (
                f"{name} case {i} {cases[i][-64:]!r}: Helix {a!r}, Goose {b!r}"
            )
    digest = hashlib.sha256(got).hexdigest()
    assert digest == EXPECTED[name], (
        f"{name} returned {digest}. Compare with --reference-dir"
    )
    print(f"{len(cases)} {name} encoding detection cases passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference-dir", type=Path, help="Cargo deps directory of a Helix build"
    )
    args = parser.parse_args()
    subprocess.run(["make", "build/test_detector"], cwd=ROOT, check=True)
    with tempfile.TemporaryDirectory() as work:
        reference = None
        if args.reference_dir:
            from core_reference import compile_adapter

            reference = compile_adapter(
                args.reference_dir.resolve(),
                Path(work),
                "detect",
                REFERENCE,
                ["chardetng"],
            )
        for generator in (small, scripts, malformed, cjk, boundary):
            batch(generator.__name__, generator(), reference)


if __name__ == "__main__":
    main()
