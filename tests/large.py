"""Edit, undo, redo, save and verify a large file without a large Python buffer."""

import argparse
import hashlib
import os
import resource
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXE = Path(os.environ.get("GOOSE_HELIX_TEST_BIN", ROOT / "build/gx")).absolute()


def sha256(file):
    digest = hashlib.sha256()
    with file.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
    return digest.digest()


def exercise(path, expected, keys, label):
    root = path.parent
    work = str(root)
    output = root / "output"
    start = time.monotonic()
    with output.open("wb") as stream:
        subprocess.run(
            [EXE, "--strict", "--keys", keys, path],
            cwd=work,
            env={"HOME": work, "PATH": os.environ["PATH"], "LANG": "C.UTF-8"},
            stdin=subprocess.DEVNULL,
            stdout=stream,
            timeout=300,
            check=True,
        )
    elapsed = time.monotonic() - start
    peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    assert sha256(output) == expected.digest(), "unexpected stdout"
    assert sha256(path) == expected.digest(), "unexpected saved bytes"
    assert not list(root.glob(".goose-helix-*")), "temporary file left behind"
    print(f"Verified {label} in {elapsed:.3f}s with {peak:,} KiB peak child RSS so far")


def run(size):
    block = (b"word" * 31 + b"012\n") * 8192
    expected = hashlib.sha256(b"begin")
    with tempfile.TemporaryDirectory(prefix="goose-helix-large-") as work:
        root = Path(work)
        path = root / "large.txt"
        with path.open("wb") as stream:
            for i in range(size):
                stream.write(block)
                expected.update(block if i + 1 < size else block[:-1] + b"more\n")
        exercise(path, expected, "geglAmore<esc>uUggIbegin<esc>uU:w<ret>", f"{size} MiB")


def multi_edit(size):
    # Alternate positive and negative shifts between untouched 1 MiB spans.
    # Select a short number at each marker, then decrement, undo and redo.
    numbers = [
        (b"0", b"-1"),
        (b"3", b"2"),
        (b"10", b"9"),
        (b"100", b"99"),
        (b"02", b"01"),
        (b"0", b"-1"),
    ]
    body = (b"word" * 31 + b"abc\n") * 8191
    expected = hashlib.sha256()
    with tempfile.TemporaryDirectory(prefix="goose-helix-multi-") as work:
        root = Path(work)
        path = root / "numbers.txt"
        with path.open("wb") as stream:
            for i in range(size):
                before, after = numbers[i % len(numbers)]
                tail = b" " * (126 - len(before)) + b"\n"
                stream.write(b"#" + before + tail)
                stream.write(body)
                expected.update(b"#" + after + tail)
                expected.update(body)
        exercise(
            path,
            expected,
            "%s#<ret>lmiw<C-x>uU:w<ret>",
            f"{size} cursors in {size} MiB",
        )


def select_edges(size):
    block = (b"x" * 63 + b"\n") * 16384
    expected = hashlib.sha256(b"Q")
    with tempfile.TemporaryDirectory(prefix="goose-helix-select-") as work:
        path = Path(work) / "edges.txt"
        with path.open("wb") as stream:
            for i in range(size):
                stream.write(block)
                expected.update(block if i + 1 < size else block[:-2] + b"Qx\n")
        exercise(
            path,
            expected,
            r"%s\A.|.\n\z<ret>iQ<esc>uU:w<ret>",
            f"two edge selections in {size} MiB",
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--size-mib", type=int, default=96)
    args = parser.parse_args()
    if args.size_mib < 1:
        parser.error("--size-mib must be positive")
    run(args.size_mib)
    multi_edit(args.size_mib)
    select_edges(args.size_mib)
