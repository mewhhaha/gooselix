"""Exercise file, editing and undo limits using a 16 MiB stack reserve."""
import os
from pathlib import Path
import tempfile
import subprocess

EXE = Path(os.environ["GOOSELIX_TEST_BIN"]).resolve()
MIB = 1024 * 1024


def check(root, keys, *paths, data=None, message=None, expected=None):
    process = subprocess.run([EXE, "--strict", "--keys", keys, *paths], cwd=root,
                             env=dict(HOME=str(root), PATH=os.environ["PATH"], LANG="C.UTF-8"),
                             input=data, capture_output=True, timeout=60)
    if message:
        assert process.returncode == 1, (keys, paths, process.returncode, process.stderr)
        assert message in process.stderr, (keys, paths, process.stderr)
    else:
        assert process.returncode == 0, (keys, paths, process.returncode, process.stderr)
    if expected is not None:
        assert process.stdout == expected, (keys, len(process.stdout), len(expected))


def run(root):
    limit = 16 * MIB - 2 * 65536
    text = root / "text.txt"
    original = b"a" * limit
    text.write_bytes(original)
    check(root, "", text, expected=original)
    check(root, "ix", text, expected=original, message=b"Edit exceeds the document size limit")
    check(root, ":set insert-final-newline false<ret>:encoding utf-16le<ret>:w<ret>", text,
          message=b"Encoded file exceeds the document size limit")
    assert text.read_bytes() == original
    check(root, "", data=original + b"x", message=b"Could not read stdin")
    text.write_bytes(b"\xff\xfe" + "中".encode("utf-16le") * (6 * MIB))
    check(root, "", text, message=b"Decoded text exceeds the document size limit")
    # Stdin is an undoable insertion. Deleting it would double the history.
    data = b"abc\n" * (3 * MIB)
    check(root, "%d", data=data, message=b"undo history size limit", expected=data)
    a, b, c = (root / f"{name}.txt" for name in "abc")
    one = b"first file\n" * 500000
    two = b"second file\n" * 420000
    three = b"third\n" * 900000
    a.write_bytes(one)
    b.write_bytes(two)
    c.write_bytes(three)
    # A sequence of differently sized documents fragments the inactive pool.
    # Check every byte after moving back and forth and after closing a buffer.
    check(root, ":bn<ret>:bn<ret>:bn<ret>" * 3, a, b, c, expected=one)
    check(root, ":bp<ret>:bp<ret>", a, b, c, expected=two)
    text.write_bytes(b"another\n" * 500000)
    check(root, ":open text.txt<ret>", a, b, c, message=b"Open buffers exceed", expected=one)
    check(root, ":bc<ret>:open text.txt<ret>", a, b, c, expected=text.read_bytes())
    print("Document, encoding, stdin, history and fragmented buffer limits passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="gooselix-limits-") as work:
        run(Path(work))
