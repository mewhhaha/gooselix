"""Time the same tasks in Gooselix and a release build of Helix.

Each task opens a file in a terminal of 120 x 40, types keys and ends when
the editor has drawn the result. The table has the median of the rounds in
milliseconds: wall time, and the CPU time of the editor with its children.

    python3 -B scripts/bench.py --reference ../helix/target/release/hx
"""
import argparse
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import statistics
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[1]
CSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]|\x1b[\]P][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()][A-Z0-9]|\x1b[=>]")
CONFIG = """theme = "base16_default_dark"
[editor]
true-color = true
completion-trigger-len = 2
[editor.lsp]
enable = false
"""


def sources(root):
    """The files that the tasks open, the same for every editor."""
    rust = (ROOT / "../helix/helix-term/src/commands.rs").read_bytes()
    line = b"The quick brown fox jumps over the lazy dog, number %07d.\n"
    files = {
        "small.txt": b"one\ntwo\nthree\n",
        "code.rs": rust,
        "big.rs": rust * 5,
        "text.txt": b"".join(line % i for i in range(20000)),
        "huge.txt": b"".join(line % i for i in range(1200000)),
        "numbers.txt": b"".join(b"%d\n" % (i * 7919 % 100003) for i in range(100000)),
        "data.json": b"".join(b'{"id": %d, "name": "item %d", "tags": ["a", "b", null, true]}\n' % (i, i)
                              for i in range(15000)),
    }
    for name, data in files.items():
        (root / name).write_bytes(data)
    tree = root / "tree"
    for i in range(20000):
        folder = tree / f"d{i % 200:03}" / f"e{i % 7}"
        if i < 1400:
            folder.mkdir(parents=True, exist_ok=True)
        (folder / f"file_{i:05}.txt").write_bytes(b"alpha beta %d\ngamma delta\n" % i)
    return root


class Editor:
    def __init__(self, command, cwd, env):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
            os.chdir(cwd)
            os.execvpe(command[0], command, env)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
        self.data = b""
        self.cpu = 0.0

    def read(self, timeout):
        ready, _, _ = select.select([self.fd], [], [], timeout)
        if not ready:
            return False
        try:
            part = os.read(self.fd, 1 << 18)
        except OSError:
            raise RuntimeError("the editor has ended")
        if b"\x1b[c" in part:
            os.write(self.fd, b"\x1b[?2026;2$y\x1b[?62c")
        self.data += part
        return True

    def until(self, text, limit):
        """Wait until TEXT is drawn. Cells that stay the same are not sent
        again, so the texts of the tasks are new in full."""
        end = time.monotonic() + limit
        while text not in self.data and text not in CSI.sub(b"", self.data):
            if time.monotonic() > end or not self.read(max(0, end - time.monotonic())):
                raise TimeoutError(text)
        self.data = b""

    def idle(self, quiet=0.15, limit=20):
        end = time.monotonic() + limit
        while time.monotonic() < end and self.read(quiet):
            pass
        self.data = b""

    def send(self, keys):
        view = memoryview(keys)
        while view:
            r, w, _ = select.select([self.fd], [self.fd], [], 10)
            if r:
                self.read(0)
            if w:
                view = view[os.write(self.fd, view[:4096]):]

    def usage(self):
        """CPU time of the editor and all of its children, also ended ones."""
        total = 0
        pids = [self.pid]
        while pids:
            pid = pids.pop()
            try:
                fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
                total += sum(map(int, fields[11:15]))
                for task in Path(f"/proc/{pid}/task").iterdir():
                    pids += map(int, (task / "children").read_text().split())
            except (FileNotFoundError, ProcessLookupError):
                pass
        return total / os.sysconf("SC_CLK_TCK") * 1000

    def memory(self):
        total = 0
        for pid in [self.pid, *map(int, Path(f"/proc/{self.pid}/task/{self.pid}/children").read_text().split())]:
            try:
                total += int(re.search(r"^Pss:\s+(\d+)", Path(f"/proc/{pid}/smaps_rollup").read_text(), re.M)[1])
            except (FileNotFoundError, ProcessLookupError, TypeError):
                pass
        return total / 1024

    def close(self):
        for act in (lambda: os.kill(self.pid, signal.SIGKILL), lambda: os.waitpid(self.pid, 0),
                    lambda: os.close(self.fd)):
            try:
                act()
            except OSError:
                pass


ESC = b"\x1b"
# A name, the file, keys before the clock starts, the keys that are timed and
# the text that ends the task. Without one, `:echo` tells when it is done.
TASKS = [
    ("start with an empty file", "small.txt", None, None, b"three"),
    ("start with 250 KB of Rust", "code.rs", None, None, b"NOR"),
    ("start with 75 MB of text", "huge.txt", None, None, b"0000020"),
    ("type 200 letters", "code.rs", b"100ggO", b"x" * 200 + ESC, None),
    ("type 200 letters, 75 MB, middle", "huge.txt", b"600000ggO", b"x" * 200 + ESC, None),
    ("jump to the end, 75 MB", "huge.txt", b"", b"ge", None),
    ("hold down for 1000 lines", "code.rs", b"", b"j" * 1000, None),
    ("half pages through the file", "code.rs", b"", b"\x04" * 200, None),
    ("select a regex, 1.2 MB", "text.txt", b"%", b"s[a-z]+\r", None),
    ("select a regex, 75 MB", "huge.txt", b"%", b"snumber 0[0-9]+7\\.\r", None),
    ("search a late word, 75 MB", "huge.txt", b"", b"/1199999\r", None),
    ("replace with 20,000 cursors", "text.txt", b"%sfox\r", b"ccat" + ESC, None),
    ("type 20 letters with 20,000 cursors", "text.txt", b"%sfox\ri", b"abcdefghij" * 2 + ESC, None),
    ("indent and undo 20,000 lines", "text.txt", b"%", b">u>u>u", None),
    ("sort 100,000 lines", "numbers.txt", b"%_" + b"\x1bs" + b"_", b":sort\r", None),
    ("split 100,000 lines", "numbers.txt", b"%", b"\x1bs", None),
    ("join 20,000 lines", "text.txt", b"%", b"J", None),
    ("replay a macro 1,000 times", "text.txt", b"Qwd;jgsQ", b"1000q", None),
    ("expand the selection 20 times", "code.rs", b"6000gg", b"\x1bo" * 20, None),
    ("type in the middle of 1.2 MB of Rust", "big.rs", b"16000ggO", b"let a = b(c);" * 8 + ESC, None),
    ("pick among 20,000 files", "tree", b" f", b"file_19999", b"beta 19999"),
    ("search 20,000 files", "tree", b" /", b"beta 19999\r", b"file_19999"),
]


def prepare(path, runtime):
    config = path / "config/helix"
    config.mkdir(parents=True)
    (config / "config.toml").write_text(CONFIG)
    return {**os.environ, "HOME": str(path), "XDG_CONFIG_HOME": str(path / "config"),
            "XDG_CACHE_HOME": str(path / "cache"), "TERM": "xterm-256color", "COLORTERM": "truecolor",
            **({"HELIX_RUNTIME": str(runtime), "GOOSELIX_RUNTIME": str(runtime)} if runtime else {})}


def run(editor, task, root, env, limit):
    _, name, before, keys, end = task
    target = root / name
    cwd = target if target.is_dir() else root
    start = time.monotonic()
    session = Editor([str(editor)] + ([] if target.is_dir() else [str(target)]), cwd, env)
    try:
        if keys is None:
            session.until(end, limit)
            return (time.monotonic() - start) * 1000, session.usage(), session.memory()
        session.until(b"NOR" if target.is_file() else b"~", limit)
        session.idle()
        if before:
            session.send(before)
            session.idle(0.4)
        used, start = session.usage(), time.monotonic()
        session.send(keys)
        if end is None:
            if keys.endswith(ESC):
                # A key right after it would be read as Alt.
                session.until(b"NOR", limit)
            else:
                session.send(b":echo ZQXJKV\r")
                session.until(b"ZQXJKV", limit)
        else:
            session.until(end, limit)
        wall = (time.monotonic() - start) * 1000
        return wall, session.usage() - used, session.memory()
    finally:
        session.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--editor", type=Path, action="append", help="also several, to compare builds")
    parser.add_argument("--reference", type=Path, help="a release build of Helix")
    parser.add_argument("--runtime", type=Path, help="runtime with .tsg and .so grammars")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--limit", type=float, default=20, help="seconds for one task")
    parser.add_argument("--only", default="", help="tasks whose name has this regular expression")
    args = parser.parse_args()
    editors = [path.resolve() for path in args.editor or [ROOT / "build/hx"]]
    if args.reference:
        editors.append(args.reference.resolve())
    with tempfile.TemporaryDirectory(dir="/dev/shm") as folder:
        root = sources(Path(folder))
        print(f"{'':38}" + "".join(f"{'/'.join(path.parts[-3:-1])[-24:]:>28}" for path in editors))
        for task in TASKS:
            if not re.search(args.only, task[0]):
                continue
            row = f"{task[0]:38}"
            for editor in editors:
                # Rounds share a home, like the sessions of a user, so later ones find
                # what the editor keeps in its cache.
                try:
                    with tempfile.TemporaryDirectory() as home:
                        env = prepare(Path(home), args.runtime)
                        runs = [run(editor, task, root, env, args.limit) for _ in range(args.rounds)]
                    wall, cpu, memory = (statistics.median(column) for column in zip(*runs))
                    row += f"{wall:9.1f} {cpu:7.0f} cpu {memory:4.0f} MB"
                except (TimeoutError, RuntimeError) as error:
                    row += f"{type(error).__name__ + ' ' + str(error)[:14]:>28}"
            print(row, flush=True)


if __name__ == "__main__":
    main()
