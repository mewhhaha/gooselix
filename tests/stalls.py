"""Time the first frame, first key, first jump and edits of large files.

The same session drives Gooselix and, with --reference, a release build of
Helix. Each reported time ends when the screen shows the result of a key, so
it includes parsing or wrapping only if the editor waits for them. `color`
ends once the visible text has syntax colors.
"""

import argparse
import os
from pathlib import Path
import statistics
import tempfile
import time

from screen import Session

ROOT = Path(__file__).resolve().parents[1]
MIB = 1 << 20
ROWS, COLUMNS = 40, 100
CONFIG = """theme = "default"
[editor]
true-color = true
auto-completion = false
word-completion.enable = false
[editor.lsp]
enable = false
[editor.statusline]
left = ["mode", "position"]
right = []
"""

WRAP = """[editor.soft-wrap]
enable = true
"""

BLOCKS = {
    "rust": ("large.rs", """/// Adds one item, then returns the new length.
pub fn insert_%d<T: Clone>(items: &mut Vec<T>, item: &T, count: usize) -> Option<usize> {
    let mut total = 0usize;
    for index in 0..count {
        if index %% 3 == 0 { items.push(item.clone()); }
        total += match index { 0 => 1, 1..=9 => "text".len(), _ => index * 2 };
    }
    // Keep the caller informed.
    if total > 0 { Some(items.len()) } else { None }
}

"""),
    "c": ("large.c", """/* Adds one value to the table. */
static int insert_%d(struct table *t, const char *key, int value) {
    unsigned long hash = 5381;
    for (const char *p = key; *p; p++) hash = hash * 33 + (unsigned char)*p;
    struct entry *e = t->entries[hash %% t->size];
    while (e && strcmp(e->key, key) != 0) e = e->next;
    if (!e) return -1;
    e->value = value;
    return 0;
}

"""),
    "python": ("large.py", """def insert_%d(items, item, count=10):
    \"\"\"Add one item, then return the new length.\"\"\"
    total = 0
    for index in range(count):
        if index %% 3 == 0:
            items.append(item)
        total += {"name": index, "size": 2}.get("name", 0)
    # Keep the caller informed.
    return len(items) if total > 0 else None


"""),
    "json": ("large.json", None),
}
# One line that a window shows over many wrapped rows.
LINES = {"ascii": "abcdefg hijklm ", "cjk": "漢字漢字字 ", "mixed": "红色α🙂a   "}


def document(kind, size):
    if kind in LINES:
        return "large.txt", LINES[kind] * (size // len(LINES[kind].encode())) + "end.\n"
    name, block = BLOCKS[kind]
    if kind == "json":
        row = '  {"id": %d, "name": "record", "tags": ["a", "b"], "size": 12.5, "ok": true},\n'
        rows = [row % i for i in range(size // len(row % 100000))]
        return name, "[\n" + "".join(rows) + "  null\n]\n"
    count = size // len(block % 10000)
    return name, "".join(block % i for i in range(count))


class Editor(Session):
    def __init__(self, binary, root, name, env):
        self.start = time.monotonic()
        super().__init__([binary, "-c", root / "config.toml", name], root, env, ROWS, COLUMNS)

    def until(self, ready, what, start=None, timeout=60):
        start = self.start if start is None else start
        while not ready():
            if time.monotonic() - start > timeout:
                if what == "colors":
                    return float("inf")
                raise TimeoutError(f"Missing {what}, screen {self.lines()[-3:]}")
            self.poll(0.005)
        return 1000 * (self.last - start)

    def lines(self):
        return ["".join(ch for ch, _ in row) for row in self.screen.cells]

    def status(self):
        return self.lines()[-2].split()

    def colored(self):
        """Whether some visible text differs in color from the rest."""
        styles = {style[0] for row in self.screen.cells[:-2] for ch, style in row[8:] if ch != " "}
        return len(styles) > 2

    def key(self, keys, ready, what):
        start = time.monotonic()
        self.send(keys)
        return self.until(ready, what, start)

    def at(self, position):
        return lambda: position in self.status()


def peak(pid):
    """Peak memory of the editor and its workers in MiB."""
    total = 0
    pids = [str(pid)]
    children = Path(f"/proc/{pid}/task/{pid}/children")
    if children.exists():
        pids += children.read_text().split()
    for item in pids:
        try:
            for line in Path(f"/proc/{item}/status").read_text().splitlines():
                if line.startswith("VmHWM"):
                    total += int(line.split()[1]) / 1024
        except FileNotFoundError:
            pass
    return total


def wrapped(binary, root, name, text, env, keys):
    """Return the times to jump to the end of a wrapped line and move there."""
    e = Editor(binary, root, name, env)
    out = {}
    end = len(text) - 1
    try:
        out["text"] = e.until(lambda: e.status()[:1] == ["NOR"], "text")
        out["key"] = e.key(b"l", e.at("1:2"), "first motion")
        out["jump"] = e.key(b"gl", e.at(f"1:{end}"), "jump")
        moves = [e.key(key, e.at(f"1:{end - (key == b'h')}"), "motion") for _ in range(keys) for key in (b"h", b"l")]
        out["move"] = statistics.median(moves)
        e.send(b"i")
        out["edit"] = statistics.median(e.key(b"x", e.at(f"1:{end + i + 1}"), "insert") for i in range(keys))
        out["MiB"] = peak(e.process.pid)
    finally:
        e.close()
    return out


def session(binary, root, name, text, env, keys):
    """Return times in ms by step."""
    rows = text.count("\n")
    first = text[: 2 * COLUMNS].split("\n", 1)[0]
    e = Editor(binary, root, name, env)
    out = {}
    try:
        out["text"] = e.until(lambda: first[:40] in "".join(e.lines()), "text")
        out["key"] = e.key(b"j", e.at("2:1"), "first motion")
        out["color"] = e.until(e.colored, "colors", timeout=5) if env["COLORS"] == "1" else 0
        out["jump"] = e.key(b"ge", e.at(f"{rows}:1"), "jump")
        if env["COLORS"] == "1":
            start = time.monotonic()
            out["jump color"] = max(0, e.until(e.colored, "colors", start, 5)) if not e.colored() else 0
        middle = rows // 2
        e.key(b"%dgg" % middle, e.at(f"{middle}:1"), "middle")
        e.idle(0.3, 30)
        e.key(b"O", lambda: "INS" in e.status(), "insert mode")
        samples = []
        for _ in range(keys):
            row, column = map(int, e.status()[1].split(":"))
            samples.append(e.key(b"x", e.at(f"{row}:{column + 1}"), "insert"))
        out["edit"] = statistics.median(samples)
        out["edit max"] = max(samples)
        out["MiB"] = peak(e.process.pid)
    finally:
        e.close()
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--editor", type=Path, default=ROOT / "build/hx")
    parser.add_argument("--reference", type=Path, help="A release build of Helix")
    parser.add_argument("--runtime", type=Path, help="Directory with .tsg grammars. Without it files are plain")
    parser.add_argument("--reference-runtime", type=Path, help="Directory with the .so grammars of Helix")
    parser.add_argument("--languages", nargs="+", default=list(BLOCKS), choices=[*BLOCKS, *LINES])
    parser.add_argument("--size-mib", nargs="+", type=float, default=[1, 8])
    parser.add_argument("--keys", type=int, default=15)
    parser.add_argument("--rounds", type=int, default=3)
    args = parser.parse_args()
    editors = [args.editor.absolute()] + ([args.reference.absolute()] if args.reference else [])
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        empty = root / "runtime"
        env = dict(PATH="/usr/bin:/bin", TERM="xterm-256color", COLORTERM="truecolor", LANG="C.UTF-8", HOME=work,
                   XDG_CONFIG_HOME=work, XDG_CACHE_HOME=work, XDG_DATA_HOME=work, GOOSELIX_LSP="",
                   GOOSELIX_RUNTIME=str(args.runtime.resolve() if args.runtime else empty),
                   HELIX_RUNTIME=str(args.reference_runtime.resolve() if args.reference_runtime else empty),
                   COLORS="1" if args.runtime else "0")
        for kind in args.languages:
            for size in args.size_mib:
                name, text = document(kind, int(size * MIB))
                (root / name).write_text(text)
                (root / "config.toml").write_text(CONFIG + (WRAP if kind in LINES else ""))
                measure = wrapped if kind in LINES else session
                for binary in editors:
                    runs = [measure(binary, root, name, text, env, args.keys) for _ in range(args.rounds)]
                    times = {key: statistics.median(run[key] for run in runs) for key in runs[0]}
                    print(f"{kind:7} {size:5g} MiB  {binary.parent.name + '/' + binary.name:14}  " +
                          "  ".join(f"{key} {value:.1f}" for key, value in times.items()), flush=True)


if __name__ == "__main__":
    main()
