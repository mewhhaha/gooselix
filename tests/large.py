"""Edit, undo, redo, save and verify a large file without a large Python buffer."""
import argparse
import hashlib
import os
from pathlib import Path
import resource
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
EXE = Path(os.environ.get("GOOSELIX_TEST_BIN", ROOT / "build/hx")).absolute()


def sha256(file):
    digest = hashlib.sha256()
    with file.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
    return digest.digest()


def run(size):
    block = (b"word" * 31 + b"012\n") * 8192
    expected = hashlib.sha256(b"begin")
    with tempfile.TemporaryDirectory(prefix="gooselix-large-") as work:
        root = Path(work)
        path = root / "large.txt"
        output = root / "output"
        with path.open("wb") as stream:
            for i in range(size):
                stream.write(block)
                expected.update(block if i + 1 < size else block[:-1] + b"more\n")
        start = time.monotonic()
        with output.open("wb") as stream:
            subprocess.run([EXE, "--strict", "--keys", "geglAmore<esc>uUggIbegin<esc>:w<ret>", path],
                           cwd=work, env=dict(HOME=work, PATH=os.environ["PATH"], LANG="C.UTF-8"),
                           stdin=subprocess.DEVNULL, stdout=stream, timeout=300, check=True)
        elapsed = time.monotonic() - start
        peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        assert sha256(output) == expected.digest(), "unexpected stdout"
        assert sha256(path) == expected.digest(), "unexpected saved bytes"
        assert not list(root.glob(".gooselix-*")), "temporary file left behind"
        print(f"Verified {size} MiB in {elapsed:.3f}s with {peak:,} KiB peak editor RSS")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--size-mib", type=int, default=96)
    args = parser.parse_args()
    if args.size_mib < 1:
        parser.error("--size-mib must be positive")
    run(args.size_mib)
