"""Measure interactive insert latency. This is a local benchmark, not a time limit."""

import argparse
import fcntl
import os
from pathlib import Path
import pty
import select
import statistics
import struct
import subprocess
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[1]
FRAME_END = b"\x1b[?2026l"
MIB = (b"x" * 63 + b"\n") * 16384


def frame(master, keys=b""):
    start = time.monotonic()
    if keys:
        os.write(master, keys)
    data = bytearray()
    while FRAME_END not in data:
        remaining = max(0, 30 - (time.monotonic() - start))
        if not select.select([master], [], [], remaining)[0]:
            raise TimeoutError(f"Missing frame after {keys!r}, last output {data[-160:]!r}")
        data.extend(os.read(master, 65536))
    return 1000 * (time.monotonic() - start)


def bench(editor, root, size, place, count):
    env = dict(PATH="/usr/bin:/bin", TERM="xterm-256color", LANG="C.UTF-8", HOME=str(root),
               XDG_CONFIG_HOME=str(root), XDG_CACHE_HOME=str(root), XDG_DATA_HOME=str(root),
               GOOSELIX_LSP="", GOOSELIX_RUNTIME=str(root / "runtime"))
    master, slave = pty.openpty()
    process = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        start = time.monotonic()
        process = subprocess.Popen([editor, "-c", root / "config.toml", "large.txt"],
                                   stdin=slave, stdout=slave, stderr=slave, cwd=root, env=env)
        frame(master)
        startup = 1000 * (time.monotonic() - start)
        frame(master, b"i" if place == "start" else b"geA")
        keys = bytes(65 + i % 26 for i in range(count))
        samples = [frame(master, bytes([key])) for key in keys]
        os.write(master, b"\x1b[27u:wq\r")
        if process.wait(timeout=30):
            raise RuntimeError(f"Editor failed with exit status {process.returncode}")
        with (root / "large.txt").open("rb") as f:
            if place == "end":
                f.seek(-len(keys) - 1, os.SEEK_END)
            assert f.read(len(keys)) == keys, "Timed frames did not contain all expected inserts"
        print(f"{editor}  {size:3d} MiB {place:5}  open {startup:6.1f} ms  "
              f"first key {samples[0]:6.2f} ms  median {statistics.median(samples):7.2f} ms  "
              f"range {min(samples):6.2f} - {max(samples):6.2f} ms", flush=True)
    finally:
        if process is not None and process.poll() is None:
            process.kill()
            process.wait()
        os.close(slave)
        os.close(master)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--size-mib", nargs="+", type=int, default=[1, 8, 32, 64])
    parser.add_argument("--samples", type=int, default=13)
    parser.add_argument("--editor", type=Path, default=Path(os.environ.get(
        "GOOSELIX_TEST_BIN", ROOT / "build/hx")))
    args = parser.parse_args()
    if args.samples < 1 or min(args.size_mib) < 1:
        parser.error("sample count and file sizes must be positive")
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        (root / "config.toml").write_text(
            "[editor]\nauto-completion=false\n[editor.lsp]\nenable=false\n")
        for size in args.size_mib:
            for place in ["end", "start"]:
                with (root / "large.txt").open("wb") as file:
                    for _ in range(size):
                        file.write(MIB)
                bench(args.editor.absolute(), root, size, place, args.samples)


if __name__ == "__main__":
    main()
