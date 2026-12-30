"""Compare built-in Git worktree conversions with Helix's Git provider."""

import argparse
from hashlib import sha256
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()
sys.path.insert(0, str(ROOT / "tests"))
from core_reference import compile_adapter

EXPECTED = "463bfebac31832a7e0b2c7adbfb22bd5259e5625cfd3502b12ec07b0d0a34768"
REFERENCE = r"""
use helix_vcs::DiffProviderRegistry;
use std::io::{self, BufRead, Write};

fn main() -> io::Result<()> {
    let registry = DiffProviderRegistry::default();
    let dir = std::env::current_dir()?;
    let mut out = io::BufWriter::new(io::stdout().lock());
    for name in io::stdin().lock().lines() {
        let path = dir.join(name?);
        for trust in [false, true] {
            match registry.get_diff_base(&path, trust) {
                Some(blob) => {
                    let size = u16::try_from(blob.len()).unwrap();
                    out.write_all(&size.to_le_bytes())?;
                    out.write_all(&blob)?;
                }
                None => out.write_all(&u16::MAX.to_le_bytes())?,
            }
        }
    }
    out.flush()
}
"""

BLOBS = [
    b"", b"\n", b"a\nb\n", b"a\nb", b"a\r\nb\r\n", b"a\r\nb\n", b"a\rb\n",
    b"a\0b\n", b"\x7f\n", b"\x08\x0c\x1b\t\n", b"a" * 127 + b"\x01\n",
    b"a" * 128 + b"\x01\n", b"abc\n\x1a", b"$Id$ and $Id$\n", b"$Id: original$\n",
    "café €\n".encode(), "頑張って\n".encode(), "👩🏿‍💻\n".encode(), b"\xef\xbb\xbftext\n",
    b"bad \xff\xfe\n", b"bad \xe2\x82\n", b"bad \xf0\x90\x80", b"\xe0\xa0x",
]
PROFILES = [
    "", "text", "-text", "text=auto", "text=input", "text=other", "crlf", "-crlf",
    "crlf=auto", "crlf=input", "text -crlf", "-text crlf", "text=other crlf",
    "eol=lf", "eol=crlf", "text eol=crlf", "text=auto eol=crlf", "text=auto eol=lf",
    "-text eol=crlf", "crlf=input eol=crlf", "text eol=other",
    "ident", "-ident", "ident=value", "ident text eol=crlf",
    "filter=unconfigured", "working-tree-encoding", "-working-tree-encoding",
    *["working-tree-encoding=" + label for label in (
        "UTF-8", "utf-16", "utf-16be", "windows-1252", "ISO-8859-1", "Shift_JIS",
        "replacement", "gb18030", "ISO-2022-JP", "unknown", "",
    )],
    "ident text eol=crlf working-tree-encoding=utf-16le",
]
SETTINGS = [
    ("false", "native"), ("false", "crlf"), ("input", "crlf"), ("true", "lf"),
    ("true", "native"), ("yes", "native"), ("on", "native"), ("1", "native"),
    ("YES", "native"), ("On", "native"), ("True", "native"),
    ("+01", "native"), ("2", "native"), ("-1", "native"), ("00", "crlf"),
    ("-9223372036854775808", "native"), ("9223372036854775807", "native"),
]
ATTRS = ["crlf", "ident", "filter", "eol", "text", "working-tree-encoding"]


def pack(data):
    return struct.pack("<H", len(data)) + data


def unpack(data):
    pos = 0
    while pos < len(data):
        size, = struct.unpack_from("<H", data, pos)
        pos += 2
        if size == 65535:
            yield None
        else:
            assert pos + size <= len(data)
            yield data[pos:pos + size]
            pos += size


def check(root, reference):
    repo = root / "repo"
    repo.mkdir()
    env = dict(PATH=os.environ["PATH"], HOME=str(root), XDG_CONFIG_HOME=str(root), GIT_CONFIG_NOSYSTEM="1",
               GIT_AUTHOR_NAME="Fixture", GIT_AUTHOR_EMAIL="fixture@example.org",
               GIT_COMMITTER_NAME="Fixture", GIT_COMMITTER_EMAIL="fixture@example.org")

    def git(*args, data=b""):
        return subprocess.check_output(["git", *args], env=env, cwd=repo, input=data)

    git("init", "-q")
    git("config", "maintenance.auto", "false")
    # Write raw blobs before introducing the attributes. Neither Git's clean
    # filters nor the editor's document decoder should change these inputs.
    ids = [git("hash-object", "-w", "--stdin", data=blob).strip() for blob in BLOBS]
    names = [f"p{i}-{j}".encode() for i in range(len(PROFILES)) for j in range(len(BLOBS))]
    index = b"".join(b"100644 " + ids[k % len(ids)] + b"\t" + name + b"\0"
                     for k, name in enumerate(names))
    git("update-index", "-z", "--index-info", data=index)
    git("commit", "-qm", "base")
    (repo / ".gitattributes").write_text("".join(
        f"p{i}-* {profile}\n" for i, profile in enumerate(PROFILES) if profile
    ))
    attrs = git("check-attr", "-z", "--stdin", *ATTRS, data=b"\0".join(names) + b"\0").split(b"\0")
    width = 3 * len(ATTRS)
    assert len(attrs) == width * len(names) + 1
    inputs = []
    for k in range(len(names)):
        blob = k % len(BLOBS)
        row = b"\0".join(attrs[k * width:(k + 1) * width]) + b"\0"
        inputs.append(pack(row) + pack(ids[blob]) + pack(BLOBS[blob]))

    digest = sha256()
    checked = 0
    for auto, eol in SETTINGS:
        git("config", "core.autocrlf", auto)
        git("config", "core.eol", eol)
        config = git("config", "-z", "--get-regexp", r"^core\.(autocrlf|eol)$")
        data = b"".join(pack(config) + row for row in inputs)
        output = subprocess.check_output([SERVICES, "--", "--git-filters"], input=data)
        rows = list(unpack(output))
        assert len(rows) == len(names)
        if reference:
            raw = subprocess.check_output([reference], cwd=repo, input=b"\n".join(names) + b"\n", env=env)
            expected = list(unpack(raw))
            assert len(expected) == 2 * len(names)
            for k, actual in enumerate(rows):
                reduced, full = expected[k * 2:k * 2 + 2]
                if reduced != actual or full != actual:
                    i, j = divmod(k, len(BLOBS))
                    raise AssertionError((auto, eol, PROFILES[i], BLOBS[j], reduced, full, actual))
        checked += len(rows)
        digest.update(output)
    assert digest.hexdigest() == EXPECTED, (checked, digest.hexdigest())
    print(f"{checked} Git worktree conversions matched across {len(SETTINGS)} line-ending settings")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="directory with Helix's compiled dependencies")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        reference = None
        if args.reference_dir:
            reference = compile_adapter(args.reference_dir.resolve(), root, "filters", REFERENCE, ["helix_vcs"])
        check(root, reference)


if __name__ == "__main__":
    main()
