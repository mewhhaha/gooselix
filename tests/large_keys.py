"""Time single keys in very large files, in goose-helix and in Helix.

Both editors get the same keys on the same file. A time ends with the frame
that shows the result in the status line, so it includes everything that the
editor does between two keys. The file has numbered lines and a marker every
32 KiB, which puts one cursor at each marker of the whole file. The first and
the last line have a marker of their own.
"""

import argparse
import functools
import os
from pathlib import Path
import statistics
import tempfile

from stalls import MIB, ROOT, Editor, peak

CONFIG = """theme = "default"
[editor]
true-color = true
auto-pairs = false
%s[editor.lsp]
enable = false
[editor.statusline]
left = ["mode", "position", "total-line-numbers", "selections"]
right = []
"""
QUIET = """auto-completion = false
word-completion.enable = false
"""
WORDS = " the quick brown fox jumps over a lazy dog and 1,2 (3) \n"
SPACING = 512
LINE = len("%08d" % 0 + WORDS)
# A lone Escape makes some editors wait for the rest of a sequence.
ESCAPE = b"\x1b[27u"


def write(path, size):
    """Write SIZE MiB of lines and return how many there are."""
    lines = size * MIB // LINE
    with path.open("w") as file:
        for first in range(0, lines, SPACING):
            file.write("".join("%08d%s" % (i, WORDS.replace("quick", "@mark") if i % SPACING == SPACING // 2 else
                                           WORDS.replace("brown", "@edge") if i in (0, lines - 1) else WORDS)
                               for i in range(first, min(first + SPACING, lines))))
    return lines


class Keys:
    """Press keys, wait until the status line changes as expected and keep the times."""

    def __init__(self, editor, lines, count):
        self.editor, self.lines, self.count = editor, lines, count
        self.times, self.row, self.column, self.mode, self.selections = {}, 1, 1, "NOR", 1
        # Helix counts the empty line after the last line break.
        self.total = None

    def status(self):
        words = self.editor.status()
        if len(words) < 3 or ":" not in words[1]:
            return None
        return words[0], words[1], int(words[2]), " ".join(words[3:])

    def press(self, name, keys, row=None, column=None, mode=None, selections=None, total=0):
        self.row = row or self.row
        self.column = column or self.column
        self.mode = mode or self.mode
        self.total += total

        def ready():
            status = self.status()
            return (status is not None and status[:3] == (self.mode, f"{self.row}:{self.column}", self.total)
                    and (selections is None or f"{selections} sel" in status[3]))

        elapsed = self.editor.key(keys, ready, f"{name} {(self.mode, self.row, self.column, self.total, selections)}")
        if name:
            self.times.setdefault(name, []).append(elapsed)

    def typing(self, name):
        """Insert letters at the cursors, then remove the last ones."""
        for _ in range(self.count):
            self.press(f"{name}: type", b"x", column=self.column + 1)
        for _ in range(self.count // 2):
            self.press(f"{name}: backspace", b"\x7f", column=self.column - 1)

    def edits(self, name, row):
        self.press(f"{name}: go", b"%dgg" % row, row, 1)
        self.press("", b"i", mode="INS")
        self.typing(name)
        self.press(f"{name}: leave insert", ESCAPE, mode="NOR")
        typed = self.column
        self.press(f"{name}: undo", b"u", column=1)
        self.press(f"{name}: redo", b"U", column=typed)
        self.press("", b"u", column=1)
        self.press("", b"x", column=LINE)
        self.press("", b"y")
        for _ in range(3):
            self.press(f"{name}: paste line", b"p", self.row + 1, total=1)
        for i in range(3):
            self.press(f"{name}: undo paste", b"u", self.row - 1, total=-1)
        self.press(f"{name}: delete line", b"d", total=-1, column=1)
        self.press(f"{name}: undo delete", b"u", total=1, column=LINE)
        self.press("", b"gh", column=1)


def session(binary, root, name, size, lines, env, count):
    e = Editor(binary, root, name, env)
    k = Keys(e, lines, count)
    try:
        k.times["open"] = [e.until(lambda: k.status() is not None, "text")]
        k.total = k.status()[2]
        last = lines
        for where, row in (("start", 3), ("middle", lines // 2), ("end", last - 1)):
            k.edits(where, row)
        k.press("top", b"gg", 1, 1)
        k.press("end", b"ge", last, 1)
        k.press("top", b"gg", 1, 1)
        for _ in range(count):
            k.press("motion j", b"j", k.row + 1)
        k.press("top", b"gg", 1, 1)
        # Only the last marker follows the first one within this search.
        marks = len(range(SPACING // 2, lines, SPACING))
        k.press("search, absent until the end", b"/%08d\r" % (lines - 1), last, 8)
        k.press("search, around the end", b"/%08d\r" % 4, 5, 8)
        k.press("top", b"gg", 1, 1)
        k.press("search close by", b"/mark\r", SPACING // 2 + 1, 18)
        k.press("next match", b"n", k.row + SPACING)
        k.press("previous match", b"N", k.row - SPACING)
        k.press("top", b"gg", 1, 1)
        k.press("select all", b"%", last, LINE)
        k.press("select markers", b"s@mark\r", SPACING // 2 + 1, 18, selections=marks)
        k.press("", b"i", mode="INS", column=14)
        k.typing("all markers")
        k.press("", ESCAPE, mode="NOR")
        k.press("all markers: undo", b"u", column=14)
        k.press("all markers: select lines", b"x", column=LINE)
        k.press("all markers: delete lines", b"d", column=1, total=-marks)
        k.press("all markers: undo delete", b"u", column=LINE, total=marks)
        k.press("all markers: keep one", b",", selections=1)
        k.press("", b"%", last, LINE)
        k.press("select both ends", b"s@edge\r", 1, 24, selections=2)
        k.press("", b"i", mode="INS", column=20)
        k.typing("both ends")
        typed = k.column
        k.press("", ESCAPE, mode="NOR")
        k.press("both ends: undo", b"u", column=20)
        k.press("both ends: redo", b"U", column=typed)
        k.press("", b",")
        e.send(b":w\r")
        k.times["save"] = [e.key(b"", lambda: "written" in e.lines()[-1], "save")]
    finally:
        e.close()
    return k.times


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--editor", type=Path, nargs="+", default=[ROOT / "build/gx"])
    parser.add_argument("--size-mib", nargs="+", type=int, default=[8, 32])
    parser.add_argument("--keys", type=int, default=12)
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--words", action="store_true", help="Leave the word index and completion menus on")
    parser.add_argument("--memory", action="store_true", help="Also print the peak memory in MiB")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        env = dict(PATH="/usr/bin:/bin", TERM="xterm-256color", COLORTERM="truecolor", LANG="C.UTF-8", HOME=work,
                   XDG_CONFIG_HOME=work, XDG_CACHE_HOME=work, XDG_DATA_HOME=work, GOOSE_HELIX_LSP="", COLORS="0",
                   GOOSE_HELIX_RUNTIME=str(root / "runtime"), HELIX_RUNTIME=str(root / "runtime"))
        (root / "config.toml").write_text(CONFIG % ("" if args.words else QUIET))
        for size in args.size_mib:
            table = {}
            for column, binary in enumerate(args.editor):
                samples = {}
                for _ in range(args.rounds):
                    lines = write(root / "large.txt", size)
                    run = functools.partial(session, binary.absolute(), root, "large.txt", size, lines, env, args.keys)
                    for name, times in run().items():
                        samples.setdefault(name, []).extend(times)
                for name, times in samples.items():
                    table.setdefault(name, {})[column] = statistics.median(times), max(times)
                if args.memory:
                    write(root / "large.txt", size)
                    table.setdefault("peak memory (MiB)", {})[column] = (peak(run),) * 2
            print(f"{size} MiB, median (slowest) in ms: " + ", ".join(map(str, args.editor)))
            for name, cells in table.items():
                print(f"  {name:36}" + "".join(
                    f"{cells[i][0]:10.1f} ({cells[i][1]:7.1f})" if i in cells else " " * 20
                    for i in range(len(args.editor))), flush=True)


if __name__ == "__main__":
    main()
