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
# Edit inside comments to preserve the grammar's structure at both ends.
PYTHON_MIB = (b"# " + b"x" * 2045 + b"\n") * 512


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


def python_parsers(pid):
    """Only count the Python document parser, excluding comment injections."""
    result = subprocess.run(["ps", "--ppid", str(pid), "-o", "pid="], text=True, capture_output=True)
    if result.returncode and result.stderr:
        result.check_returncode()
    children = result.stdout.split()
    helpers = set()
    for child in children:
        try:
            path = Path(f"/proc/{child}")
            if ((path / "exe").resolve().name.startswith("gooselix-tree-sitter-")
                    and b"tree_sitter_python" in (path / "cmdline").read_bytes().split(b"\0")):
                helpers.add(child)
        except (FileNotFoundError, ProcessLookupError):
            pass
    return helpers


def bench(editor, root, size, place, count, runtime=None, lexical=False):
    python = runtime is not None or lexical
    filename = "large.py" if python else "large.txt"
    env = dict(PATH="/usr/bin:/bin", TERM="xterm-256color", LANG="C.UTF-8", HOME=str(root),
               XDG_CONFIG_HOME=str(root), XDG_CACHE_HOME=str(root), XDG_DATA_HOME=str(root),
               GOOSELIX_LSP="", GOOSELIX_RUNTIME=str(runtime or root / "runtime"))
    master, slave = pty.openpty()
    process = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        start = time.monotonic()
        process = subprocess.Popen([editor, "-c", root / "config.toml", filename],
                                   stdin=slave, stdout=slave, stderr=slave, cwd=root, env=env)
        frame(master)
        startup = 1000 * (time.monotonic() - start)
        enter = b"li" if python else b"i"
        frame(master, enter if place == "start" else b"geA")
        before = python_parsers(process.pid) if runtime else set()
        keys = bytes(65 + i % 26 for i in range(count))
        samples = [frame(master, bytes([key])) for key in keys]
        retained = not runtime or bool(before & python_parsers(process.pid))
        os.write(master, b"\x1b[27u:wq\r")
        if process.wait(timeout=30):
            raise RuntimeError(f"Editor failed with exit status {process.returncode}")
        with (root / filename).open("rb") as f:
            if place == "end":
                f.seek(-len(keys) - 1, os.SEEK_END)
            elif python:
                f.seek(1)
            assert f.read(len(keys)) == keys, "Timed frames did not contain all expected inserts"
        status = "  lexical" if lexical else ""
        if runtime:
            status = "  native" if retained else "  fallback"
        print(f"{editor}  {size:3d} MiB {place:5}  open {startup:6.1f} ms  "
              f"first key {samples[0]:6.2f} ms  median {statistics.median(samples):7.2f} ms  "
              f"range {min(samples):6.2f} - {max(samples):6.2f} ms{status}", flush=True)
        return retained
    finally:
        if process is not None and process.poll() is None:
            process.kill()
            process.wait()
        os.close(slave)
        os.close(master)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--size-mib", nargs="+", type=int)
    parser.add_argument("--samples", type=int, default=13)
    parser.add_argument("--editor", type=Path, default=Path(os.environ.get(
        "GOOSELIX_TEST_BIN", ROOT / "build/hx")))
    syntax = parser.add_mutually_exclusive_group()
    syntax.add_argument("--grammar-runtime", type=Path,
                        help="Measure incremental parsing with an installed Python grammar")
    syntax.add_argument("--lexical", action="store_true",
                        help="Measure the same Python edits without an installed grammar")
    args = parser.parse_args()
    runtime = args.grammar_runtime.resolve() if args.grammar_runtime else None
    if runtime and not (runtime / "grammars/python.so").is_file():
        parser.error("Build the Python grammar before benchmarking")
    python = runtime is not None or args.lexical
    filename = "large.py" if python else "large.txt"
    if args.size_mib is None:
        args.size_mib = [1, 8, 24] if runtime else [1, 8, 32, 64]
    if args.samples < 1 or min(args.size_mib) < 1:
        parser.error("sample count and file sizes must be positive")
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        (root / "config.toml").write_text(
            "[editor]\nauto-completion=false\n[editor.lsp]\nenable=false\n")
        ok = True
        for size in args.size_mib:
            for place in ["end", "start"]:
                with (root / filename).open("wb") as file:
                    for _ in range(size):
                        file.write(PYTHON_MIB if python else MIB)
                ok &= bench(args.editor.absolute(), root, size, place, args.samples, runtime, args.lexical)
        if not ok:
            raise SystemExit("Some runs lost the Python parser. Check the installed helper and "
                             "the 500 ms parse deadline before comparing native timings.")


if __name__ == "__main__":
    main()
