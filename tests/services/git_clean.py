"""Verify worktree rename inputs against the pinned gix check-in pipeline."""

import argparse
from hashlib import sha256
import os
from pathlib import Path
import struct
import subprocess
import tempfile

from git_filters import BLOBS, PROFILES, ROOT, compile_adapter, unpack

SERVICES = Path(os.environ.get("GOOSELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()
EXPECTED = "8283adc64738240d067840786eebe0bc277346eebeb559e924bd27473c29a962"
REFERENCE = r"""
use std::io::{self, Read, Write};
use std::path::Path;

fn record<'a>(src: &mut &'a [u8]) -> &'a [u8] {
    let n = usize::from(u16::from_le_bytes(src[..2].try_into().unwrap()));
    let (result, tail) = src[2..].split_at(n);
    *src = tail;
    result
}

fn main() -> io::Result<()> {
    let repo = gix::open(".").unwrap();
    let (mut pipeline, index) = repo.filter_pipeline(None).unwrap();
    let mut buffer = vec![];
    io::stdin().read_to_end(&mut buffer)?;
    let mut data = buffer.as_slice();
    let mut out = io::BufWriter::new(io::stdout().lock());
    while !data.is_empty() {
        let path = Path::new(std::str::from_utf8(record(&mut data)).unwrap());
        let src = record(&mut data);
        let mut bytes = vec![];
        match pipeline.convert_to_git(src, path, &index) {
            Ok(mut converted) => {
                converted.read_to_end(&mut bytes)?;
                out.write_all(&u16::try_from(bytes.len()).unwrap().to_le_bytes())?;
                out.write_all(&bytes)?;
            }
            Err(_) => out.write_all(&u16::MAX.to_le_bytes())?,
        }
    }
    out.flush()
}
"""

INPUTS = BLOBS + [
    b"abc\0def\r\n", b"a\r\nb\nc\rd\r\n", b"\x7f\r\n", b"a" * 127 + b"\x01\r\n",
    b"a" * 128 + b"\x01\r\n", b"abc\r\n\x1a", b"$Id: test $\r\n", b"$Id:$",
    b"$Id:  not a hash  $", b"$Id:a\n$ $Id:b$ $Id:c$\r\n", b"$Id:$x$Id:second$",
    b"$Id:x\ry$", b"$Id: x\n$Id: y\n$Id: z$", b"$Id: $Id: $", b"$Id: \0$\r\n",
    b"\xff\xfe", b"\xfe\xff", b"caf\xe9\r\n\x80", b"\x87\x90\r\n", b"\x81\xe0\r\n",
    "æøå\r\n$Id: café $".encode("latin-1"), "日本語\r\n$Id: abc $".encode("shift_jis"),
    "日本語\r\n$Id: abc $".encode("iso2022_jp"), "文\r\n$Id: a $".encode("gb18030"),
]
for codec in ("utf-16-le", "utf-16-be"):
    for prefix in ("", "\ufeff"):
        for value in ("hello\n", "a\r\nb\r\n", "$Id: abc $\r\nβ\n🙂", "café\r\n"):
            INPUTS.append((prefix + value).encode(codec))

RULES = PROFILES + [f"text=auto ident working-tree-encoding={label}" for label in (
    "UTF-8", "UTF-16LE", "UTF-16BE", "sjis", "windows-1252", "latin1", "gb18030", "ISO-2022-JP",
)]
SETTINGS = [
    ("false", None), ("true", None), ("input", None), ("true", ""), ("true", "UTF-16LE"),
    ("false", "latin1 SHIFT_JIS,UTF-16BE"), ("true", "ISO-2022-JP, windows-1252,gb18030"),
]
ATTRS = ["text", "crlf", "eol", "ident", "working-tree-encoding"]


def pack(data):
    return struct.pack("<H", len(data)) + data


def check(root, reference):
    repo = root / "repo"
    repo.mkdir()
    env = dict(PATH=os.environ["PATH"], HOME=str(root), XDG_CONFIG_HOME=str(root), GIT_CONFIG_NOSYSTEM="1")

    def git(*args, data=b""):
        return subprocess.check_output(["git", *args], env=env, cwd=repo, input=data)

    git("init", "-q")
    (repo / ".gitattributes").write_text("".join(
        f"p{i} {profile}\n" for i, profile in enumerate(RULES) if profile
    ))
    names = [f"p{i}".encode() for i in range(len(RULES))]
    fields = git("check-attr", "-z", "--stdin", *ATTRS, data=b"\0".join(names) + b"\0").split(b"\0")
    width = 3 * len(ATTRS)
    assert len(fields) == len(names) * width + 1
    attrs = [b"\0".join(fields[i * width:(i + 1) * width]) + b"\0" for i in range(len(names))]
    raw = b"".join(pack(name) + pack(blob) for name in names for blob in INPUTS)
    payload = b"".join(pack(a) + pack(blob) for a in attrs for blob in INPUTS)
    digest = sha256()
    checked = 0
    for auto, encoding in SETTINGS:
        git("config", "core.autocrlf", auto)
        if encoding is not None:
            git("config", "core.checkRoundtripEncoding", encoding)
        config = git("config", "-z", "--get-regexp", r"^core\.(autocrlf|checkroundtripencoding)$")
        output = subprocess.check_output([SERVICES, "--", "--git-clean"], input=pack(config) + payload)
        results = list(unpack(output))
        assert len(results) == len(names) * len(INPUTS)
        if reference:
            wanted = subprocess.check_output([reference], cwd=repo, env=env, input=raw)
            for k, (got, expected) in enumerate(zip(results, unpack(wanted), strict=True)):
                i, j = divmod(k, len(INPUTS))
                assert got == expected, (auto, encoding, RULES[i], INPUTS[j], expected, got)
        digest.update(output)
        checked += len(results)
    assert digest.hexdigest() == EXPECTED, digest.hexdigest()
    print(f"{checked} Git check-in conversions passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        reference = None
        if args.reference_dir:
            reference = compile_adapter(args.reference_dir.resolve(), root, "clean", REFERENCE, ["gix"])
        check(root, reference)


if __name__ == "__main__":
    main()
