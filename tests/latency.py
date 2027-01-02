"""Measure interactive insert and selection latency using synchronized terminal frames."""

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

from terminal import Frames

ROOT = Path(__file__).resolve().parents[1]
FRAME_END = b"\x1b[?2026l"
SYNC_QUERY = b"\x1b[?2026$p"
MIB = (b"x" * 63 + b"\n") * 16384
MIXED_MIB = ("红色α🙂a" * 4 + "abcdefghijk\n").encode() * 16384
assert len(MIXED_MIB) == len(MIB) == 1 << 20
# Edit inside comments to preserve the grammar's structure at both ends.
PYTHON_MIB = (b"# " + b"x" * 2045 + b"\n") * 512


def frame(master, keys=b"", screen=None):
    start = time.monotonic()
    if keys:
        os.write(master, keys)
    data = bytearray()
    while FRAME_END not in data:
        remaining = max(0, 30 - (time.monotonic() - start))
        if not select.select([master], [], [], remaining)[0]:
            raise TimeoutError(f"Missing frame after {keys!r}, last output {data[-160:]!r}")
        data.extend(os.read(master, 65536))
        # Only terminals that announce synchronized output get the marker.
        if SYNC_QUERY in data:
            os.write(master, b"\x1b[?2026;2$y")
    elapsed = 1000 * (time.monotonic() - start)
    if screen is not None:
        screen.feed(data)
    return elapsed


def parsers(pid):
    """Forked parsers look like the editor, but have no terminal."""
    result = subprocess.run(["ps", "--ppid", str(pid), "-o", "pid="], text=True, capture_output=True)
    if result.returncode and result.stderr:
        result.check_returncode()
    children = result.stdout.split()
    found = set()
    for child in children:
        try:
            if os.readlink(f"/proc/{child}/fd/0") == "/dev/null":
                found.add(child)
        except (FileNotFoundError, ProcessLookupError):
            pass
    return found


def measure_selection(master, screen, length, count):
    """Select the entire file, then move one edge between the last two scalars."""
    def sample(keys, expected):
        elapsed = frame(master, keys, screen)
        # The status line is one row above the command bar.
        status = "".join(screen.rows[26])
        assert status.startswith(f" {expected} chars "), (keys, status, expected)
        return elapsed

    first = sample(b"%", length)
    sample(b"v", length)
    samples = [sample(b"h", length - 1) if i % 2 == 0 else sample(b"l", length)
               for i in range(count)]
    return first, samples


def measure_regex(master, screen, count, place):
    """Time a complete regex prompt, including broad intermediate matches."""
    def mode(keys, wanted):
        start = time.monotonic()
        frame(master, keys, screen)
        for _ in range(32):
            if wanted in "".join(screen.rows[26]):
                return 1000 * (time.monotonic() - start)
            frame(master, screen=screen)
        raise RuntimeError(f"Missing {wanted} after {keys!r}")

    keys = {"regex": br"%s\A.|.\n\z", "forward": br"gg/.Z\n\z", "reverse": br"gg?\A.|.\n\z"}
    samples = []
    for i in range(count):
        if i:
            mode(b"\x1b[27u", "NOR")
        samples.append(mode(keys[place] + b"\ri", "INS"))
    return samples


def measure_dense(master, screen, size, count):
    """Wait for each visible state so Enter never races an unfinished preview."""
    def sample(keys, mode, primary, prompt=False):
        start = time.monotonic()
        frame(master, keys, screen)
        for _ in range(32):
            status = "".join(screen.rows[26])
            command = "".join(screen.rows[27])
            if (mode in status and f"{primary}/{total} sels" in status
                    and ("select:" in command) == prompt):
                return 1000 * (time.monotonic() - start)
            frame(master, screen=screen)
        raise RuntimeError(f"Missing dense selection after {keys!r}: {status!r} {command!r}")

    total = size * MIB.count(b"x")
    times = {key: [] for key in ("preview", "enter", "rotate", "select", "escape")}
    for _ in range(count):
        times["preview"].append(sample(b"%sx", "NOR", 1, prompt=True))
        times["enter"].append(sample(b"\r", "NOR", 1))
        times["rotate"].append(sample(b")", "NOR", 2))
        times["select"].append(sample(b"v", "SEL", 2))
        times["escape"].append(sample(b"\x1b[27u", "NOR", 2))
    return times


WRAP_UNITS = {"wrap-ascii": b"abcdefghijklmnop", "wrap-cjk": "漢字漢字字 ".encode(),
              "wrap-mixed": "红色α🙂a   ".encode()}
WRAP_MIDDLE = b"    @     "
WRAP_END = b"        _.X\n"


def measure_wrap(master, screen, size, place, count):
    """Measure the first seek and nearby rows separately on a single line."""
    def sample(keys, expected=None):
        before = "".join(screen.rows[26]).strip()
        elapsed = frame(master, keys, screen)
        for _ in range(10):
            after = "".join(screen.rows[26]).strip()
            if (after != before and (expected is None or after.endswith(expected))
                    and (keys != b"gli" or "INS" in after)):
                return elapsed
            elapsed += frame(master, screen=screen)
        raise RuntimeError(f"No cursor update after {keys!r}, saw {after!r}")

    half = size * 32768 * len(WRAP_UNITS[place].decode())
    end = 2 * half + len(WRAP_MIDDLE) + len(WRAP_END) - 1
    jump = sample(b"gl", f"1:{end}")
    horizontal = [sample(key, f"1:{end - (key == b'h')}") for _ in range(count) for key in (b"h", b"l")]
    vertical = [sample(key) for _ in range(count) for key in (b"k", b"j")]
    middle = half + WRAP_MIDDLE.index(b"@") + 1
    sample(b"/@\r", f"1:{middle}")
    # Repeated left steps here previously measured from the line origin.
    left = []
    for _ in range(count):
        left.append(sample(b"h", f"1:{middle - 1}"))
        sample(b"l", f"1:{middle}")
    sample(b"gli", f"1:{end}")
    assert "INS" in "".join(screen.rows[26])
    typing = [sample(b"Q", f"1:{end + i + 1}") for i in range(count)]
    return jump, {"horizontal": horizontal, "vertical": vertical, "middle left": left, "typing": typing}


def bench(editor, root, size, place, count, runtime=None, lexical=False, length=None, history=False):
    python = runtime is not None or lexical
    filename = "large.py" if python else "large.txt"
    env = dict(PATH="/usr/bin:/bin", TERM="xterm-256color", LANG="C.UTF-8", HOME=str(root),
               XDG_CONFIG_HOME=str(root), XDG_CACHE_HOME=str(root), XDG_DATA_HOME=str(root),
               GOOSE_HELIX_LSP="", GOOSE_HELIX_RUNTIME=str(runtime or root / "runtime"))
    master, slave = pty.openpty()
    process = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
        start = time.monotonic()
        process = subprocess.Popen([editor, "-c", root / "config.toml", filename],
                                   stdin=slave, stdout=slave, stderr=slave, cwd=root, env=env)
        multi = place == "edges" or place.startswith("top-")
        search = place in {"regex", "forward", "reverse"}
        screen = Frames() if length is not None or multi or search or place == "dense" or place in WRAP_UNITS else None
        frame(master, screen=screen)
        startup = 1000 * (time.monotonic() - start)
        if place in WRAP_UNITS:
            jump, rates = measure_wrap(master, screen, size, place, count)
            os.write(master, b"\x1b[27u:wq!\r")
            if process.wait(timeout=30):
                raise RuntimeError(f"Editor failed with exit status {process.returncode}")
            block = WRAP_UNITS[place] * 32768
            with (root / filename).open("rb") as f:
                for half in range(2):
                    if half:
                        assert f.read(len(WRAP_MIDDLE)) == WRAP_MIDDLE
                    for _ in range(size):
                        assert f.read(len(block)) == block, "Unexpected change inside the long line"
                assert f.read() == WRAP_END[:-2] + b"Q" * count + WRAP_END[-2:]
            summary = "  ".join(f"{key} {statistics.median(samples):.2f}" for key, samples in rates.items())
            print(f"{editor}  {size:3d} MiB {place:10}  first jump {jump:.2f} ms  medians in ms  {summary}", flush=True)
            return True
        if place == "dense":
            rates = measure_dense(master, screen, size, count)
            os.write(master, b":q!\r")
            if process.wait(timeout=30):
                raise RuntimeError(f"Editor failed with exit status {process.returncode}")
            summary = "  ".join(f"{key} {statistics.median(samples):.2f}" for key, samples in rates.items())
            print(f"{editor}  {size:3d} MiB dense  medians in ms  {summary}", flush=True)
            return True
        if search:
            samples = measure_regex(master, screen, count, place)
            os.write(master, b"Q\x1b[27u:wq!\r")
            if process.wait(timeout=30):
                raise RuntimeError(f"Editor failed with exit status {process.returncode}")
            with (root / filename).open("rb") as f:
                edges = place == "regex"
                assert os.fstat(f.fileno()).st_size == size * len(MIB) + (2 if edges else 1)
                assert f.read(2) == (b"Qx" if edges else b"xx")
                f.seek(-4, os.SEEK_END)
                assert f.read() == (b"QxZ\n" if place == "forward" else b"xQx\n")
            print(f"{editor}  {size:3d} MiB {place:7}  median {statistics.median(samples):7.2f} ms  "
                  f"range {min(samples):6.2f} - {max(samples):6.2f} ms", flush=True)
            return True
        if length is not None:
            first, samples = measure_selection(master, screen, length, count)
            os.write(master, b"\x1b[27u:q!\r")
            if process.wait(timeout=30):
                raise RuntimeError(f"Editor failed with exit status {process.returncode}")
            print(f"{editor}  {size:3d} MiB {place:5}  select {first:6.2f} ms  "
                  f"move median {statistics.median(samples):7.2f} ms  "
                  f"range {min(samples):6.2f} - {max(samples):6.2f} ms", flush=True)
            return True
        enter = b"li" if python else b"i"
        cursors = []
        if place == "edges":
            # The first and last text characters, separated by the entire file.
            cursors = [0, size * len(MIB) - 2]
            enter = b"%s@\ri"
        elif place.startswith("top-"):
            n = int(place[4:])
            cursors = [i * 64 for i in range(n)]
            enter = f"{n - 1}Ci".encode()
        elif place == "end":
            enter = b"geA"
        frame(master, enter, screen)
        if multi:
            for _ in range(10):
                if "INS" in "".join(screen.rows[26]):
                    break
                frame(master, screen=screen)
            else:
                raise RuntimeError("Editor did not enter insert mode")
        before = parsers(process.pid) if runtime else set()
        if history:
            keys = b"AB"
            for edit in (b"A", b"iB"):
                frame(master, edit + b"\x1b[27u", screen)
                for _ in range(10):
                    if "NOR" in "".join(screen.rows[26]):
                        break
                    frame(master, screen=screen)
                else:
                    raise RuntimeError("Editor did not finish the history step")
            samples = [frame(master, command) for _ in range(count) for command in (b"2u", b"2U")]
        else:
            keys = bytes(65 + i % 26 for i in range(count))
            samples = [frame(master, bytes([key])) for key in keys]
        retained = not runtime or bool(before) and before <= parsers(process.pid)
        os.write(master, b"\x1b[27u:wq\r")
        if process.wait(timeout=30):
            raise RuntimeError(f"Editor failed with exit status {process.returncode}")
        with (root / filename).open("rb") as f:
            if cursors:
                assert os.fstat(f.fileno()).st_size == size * len(MIB) + len(keys) * len(cursors), place
                for i, cursor in enumerate(cursors):
                    f.seek(cursor + len(keys) * i)
                    marker = b"@" if place == "edges" else b"x"
                    assert f.read(len(keys) + 1) == keys + marker, (place, i)
                f.seek(0)
            elif place == "end":
                f.seek(-len(keys) - 1, os.SEEK_END)
            elif python:
                f.seek(1)
            assert f.read(len(keys)) == keys, "Timed frames did not contain all expected inserts"
        status = "  lexical" if lexical else ""
        if history:
            status = "  paired undo and redo"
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
        "GOOSE_HELIX_TEST_BIN", ROOT / "build/gx")))
    syntax = parser.add_mutually_exclusive_group()
    syntax.add_argument("--grammar-runtime", type=Path,
                        help="Measure incremental parsing with an installed Python grammar")
    syntax.add_argument("--lexical", action="store_true",
                        help="Measure the same Python edits without an installed grammar")
    syntax.add_argument("--multi", action="store_true",
                        help="Measure typing at 8 and 256 adjacent lines and at both file edges")
    syntax.add_argument("--history", action="store_true",
                        help="Measure alternating two-step undo and redo at the multi-cursor sites")
    syntax.add_argument("--regex", action="store_true",
                        help="Measure select, search and reverse search prompt latency")
    syntax.add_argument("--dense", action="store_true",
                        help="Measure preview, Enter, rotation and mode changes at one cursor per letter")
    syntax.add_argument("--wrap", action="store_true",
                        help="Measure the first jump, nearby motion and typing on long wrapped lines")
    syntax.add_argument("--selection", action="store_true",
                        help="Measure the primary selection length on ASCII and mixed UTF-8 files")
    args = parser.parse_args()
    runtime = args.grammar_runtime.resolve() if args.grammar_runtime else None
    if runtime and not (runtime / "grammars/python.tsg").is_file():
        parser.error("Build the Python grammar before benchmarking")
    python = runtime is not None or args.lexical
    filename = "large.py" if python else "large.txt"
    if args.size_mib is None:
        args.size_mib = [1, 8, 24] if runtime else [1, 8, 32, 64]
        if args.dense:
            args.size_mib = [1, 4, 8]
        if args.wrap:
            args.size_mib = [1, 4, 16]
    if args.samples < 1 or min(args.size_mib) < 1:
        parser.error("sample count and file sizes must be positive")
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        config = "[editor]\nauto-completion=false\n[editor.lsp]\nenable=false\n"
        if args.dense:
            config += '[editor.statusline]\nleft=["mode","selections"]\nright=[]\n'
        if args.wrap:
            config += '[editor.soft-wrap]\nenable=true\n[editor.statusline]\nleft=["mode","position"]\nright=[]\n'
        if args.selection:
            config += '[editor.statusline]\nleft=["primary-selection-length","mode","position"]\nright=[]\n'
        (root / "config.toml").write_text(config)
        ok = True
        block = PYTHON_MIB if python else MIB
        scenarios = [("end", block), ("start", block)]
        if args.dense:
            scenarios = [("dense", MIB)]
        if args.regex:
            scenarios = [(p, MIB) for p in ("regex", "forward", "reverse")]
        if args.multi or args.history:
            scenarios = [("top-8", MIB), ("top-256", MIB), ("edges", MIB)]
        if args.selection:
            scenarios = [("ascii", MIB), ("mixed", MIXED_MIB)]
        if args.wrap:
            scenarios = [(key, unit * 65536) for key, unit in WRAP_UNITS.items()]
        for size in args.size_mib:
            for place, data in scenarios:
                with (root / filename).open("wb") as file:
                    if args.wrap:
                        half = data[:len(data) // 2]
                        for part in range(2):
                            if part:
                                file.write(WRAP_MIDDLE)
                            for _ in range(size):
                                file.write(half)
                        file.write(WRAP_END)
                    else:
                        for _ in range(size):
                            file.write(data)
                    if place == "forward":
                        file.seek(-2, os.SEEK_END)
                        file.write(b"Z")
                    if place == "edges":
                        file.seek(0)
                        file.write(b"@")
                        file.seek(-2, os.SEEK_END)
                        file.write(b"@")
                length = len(data.decode()) * size if args.selection else None
                ok &= bench(args.editor.absolute(), root, size, place, args.samples, runtime, args.lexical, length,
                            args.history)
        if not ok:
            raise SystemExit("Some runs lost the Python parser. Check the installed helper and "
                             "the 500 ms parse deadline before comparing native timings.")


if __name__ == "__main__":
    main()
