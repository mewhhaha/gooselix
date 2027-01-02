"""Time :open path completion and cycling in a populated directory."""

import argparse
import fcntl
import os
from pathlib import Path
import pty
import statistics
import struct
import subprocess
import tempfile
import termios

from latency import ROOT, frame


def benchmark(editor, root, entries, samples):
    files = root / "files"
    files.mkdir()
    for i in range(entries):
        (files / f"x{i:06d}_object_in_worktree.py").touch()
    (root / "config.toml").write_text("[editor.lsp]\nenable = false\n")
    (root / "sample.txt").touch()
    env = dict(PATH="/usr/bin:/bin", TERM="xterm-256color", LANG="C.UTF-8",
               HOME=str(root), XDG_CONFIG_HOME=str(root), XDG_CACHE_HOME=str(root),
               XDG_DATA_HOME=str(root), GOOSE_HELIX_RUNTIME=str(root / "runtime"))
    master, slave = pty.openpty()
    app = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        app = subprocess.Popen([editor, "-c", root / "config.toml", "sample.txt"],
                               stdin=slave, stdout=slave, stderr=slave, cwd=root, env=env)
        frame(master)
        for ch in b":open files":
            frame(master, bytes([ch]))
        initial = frame(master, b"/")
        # All paths still match. Shift-Tab starts at the end of the list.
        filtered = [frame(master, bytes([ch])) for ch in b"xobjec"]
        backward = [frame(master, b"\x1b[Z") for _ in range(samples)]
        forward = [frame(master, b"\t") for _ in range(samples)]
        os.write(master, b"\x1b[27u:q!\r")
        if app.wait(timeout=30):
            raise RuntimeError(f"Editor failed with exit status {app.returncode}")
        print(f"{entries} paths, initial {initial:.2f} ms")
        for label, times in (("filter", filtered), ("Shift-Tab", backward), ("Tab", forward)):
            print(f"{label} median {statistics.median(times):.3f} ms, "
                  f"range {min(times):.3f}–{max(times):.3f} ms")
    finally:
        if app is not None and app.poll() is None:
            app.kill()
            app.wait()
        os.close(slave)
        os.close(master)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--entries", type=int, default=25_000)
    parser.add_argument("--samples", type=int, default=25)
    parser.add_argument("--editor", type=Path, default=Path(os.environ.get(
        "GOOSE_HELIX_TEST_BIN", ROOT / "build/gx")))
    args = parser.parse_args()
    if args.samples < 1 or args.entries < 2:
        parser.error("Use a positive sample count and at least two entries")
    with tempfile.TemporaryDirectory() as work:
        benchmark(args.editor.absolute(), Path(work), args.entries, args.samples)
