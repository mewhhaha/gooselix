"""Hunk commands and gutters in a real repository while the baseline is late, huge or decoded differently.

Every expectation holds for the fork as well. Pass --reference to check it there.
"""
import argparse
from pathlib import Path
import subprocess

from scripted import editors, script

CONFIG = """[editor.statusline]
left = ["file-name", "version-control"]
right = []
[editor.gutters]
layout = ["diff", "line-numbers"]
"""
MARK = "▍"
NOT_YET = "Diff is not available in current buffer"


def git(s, *args):
    identity = ["-c", "user.name=a", "-c", "user.email=a@example.com"]
    subprocess.run(["git", *identity, *args], cwd=s.base, env={**s.env, "GIT_CONFIG_NOSYSTEM": "1"}, check=True,
                   capture_output=True)


def begin(s, text, **files):
    """Commit text as f.txt and open it. Other files only exist in the worktree."""
    s.configure("", CONFIG)
    (s.base / "f.txt").write_text(text)
    git(s, "init", "-qb", "main")
    git(s, "add", "f.txt")
    git(s, "commit", "-qm", "base")
    for name, content in files.items():
        (s.base / name).write_text(content)
    s.start("f.txt")


def press(s, keys):
    s.keys(keys)
    s.settle(0.4)


def marked(s, *rows):
    found = [y for y in range(20) if s.screen.row(y).startswith(MARK)]
    assert found == list(rows), (found, s.text())


def other_encoding(s):
    """:encoding alone doesn't read the committed text again. :reload does, together with the file."""
    begin(s, "é\nü\nx\n")
    press(s, ":encoding latin1\r")
    marked(s)
    press(s, "2ggd")
    marked(s, 1)
    press(s, ":reload\r")
    marked(s)
    assert s.screen.row(0).endswith("1Ã©"), s.text()
    press(s, ":encoding utf-8\r")
    marked(s)
    press(s, ":reload\r")
    marked(s)
    assert s.screen.row(0).endswith("1é"), s.text()


def slow_filter(s):
    """A filter command can take its time. Commands say that there is no diff yet, and the keys go on."""
    begin(s, "ONE\nTWO\n", **{"f.txt": "one\nTWO\n", ".gitattributes": "*.txt filter=slow\n",
                              ".gitconfig": '[filter "slow"]\nsmudge = "until test -e go; do sleep 0.1; done; cat"\n'})
    for keys, message in (("]g", NOT_YET), ("mig", NOT_YET),
                          (":reset-diff-change\r", "'reset-diff-change': Diff is not available in the current buffer")):
        press(s, keys)
        s.expect_status(message)
    press(s, "x")
    assert "main" not in s.screen.row(22), s.text()
    (s.base / "go").touch()
    s.wait(lambda: s.screen.row(0).startswith(MARK), "late baseline")
    assert "main" in s.screen.row(22), s.text()
    press(s, ":reset-diff-change\r")
    s.expect_status("Reset 1 change")
    marked(s)


def too_many_lines(s):
    """A file that is too long to compare has a baseline without changes."""
    begin(s, "\n" * (64 * 65535 + 5))
    press(s, "xd")
    press(s, ":w\r")
    for keys in ("]g", "]G", "mig"):
        press(s, keys)
        assert s.status != NOT_YET and not any(s.screen.row(y).startswith(MARK) for y in range(20)), s.text()
    press(s, ":reset-diff-change\r")
    s.expect_status("'reset-diff-change': There are no changes under any selection")


CASES = (other_encoding, slow_filter, too_many_lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    for exe in editors(args.reference):
        for case in CASES:
            with script(exe) as s:
                case(s)
        print(f"{len(CASES)} Git command sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
