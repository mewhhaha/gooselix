"""When completions are requested, which keys keep the menu open and what an item inserts.

Every expectation holds for the fork as well. Pass --reference to check it there.
"""
import argparse
from pathlib import Path
import time

from language_commands import Session, span
from scripted import editors, script
from workspace_edits import ESC, result

QUICK = "[editor]\ncompletion-timeout = 30\n"
C_X, C_N, C_A, DELETE = "\x18", "\x0e", "\x01", "\x1b[3~"


class Completions(Session):
    def __init__(self, s, text, editor=QUICK):
        provider = dict(resolveProvider=True, triggerCharacters=["."])
        super().__init__(s, editor, completionProvider=provider)
        s.auto["completionItem/resolve"] = lambda peer, message: peer.result(message, message["params"])
        self.write(text)

    def write(self, text):
        """Replace the document and return to its start."""
        self.press(ESC + ESC)
        (self.root / "main.probe").write_text(text)
        self.press(":rl\r")
        self.press("gg0")
        self.s.drain()

    def offer(self, *items):
        items = [dict(label=item) if isinstance(item, str) else item for item in items]
        self.on("completion", items)

    def requests(self, wait=0.3):
        """Positions of the completion requests since the last call."""
        time.sleep(wait)
        self.s.settle()
        places = [m["params"]["position"] for _, m in self.s.drain() if m.get("method") == "textDocument/completion"]
        return [(place["line"], place["character"]) for place in places]

    def rows(self):
        return [self.s.screen.row(y).split() for y in range(8)]

    def menu(self, *labels):
        """The labels below the cursor line. The fork orders equal scores freely."""
        shown = [row[1] if row[0] == "~" else row[0] for row in self.rows() if len(row) in (1, 2)
                 and (row[0] == "~" or len(row) == 1) and row != ["~"]]
        assert sorted(shown) == sorted(labels), (shown, labels, self.s.text())

    def line(self, row, *words):
        assert self.rows()[row][1:] == list(words), (words, self.s.text())


def triggers(s):
    d = Completions(s, "\nfoo\na b\n.\n")
    d.offer("foobar", "food")
    # Entering Insert mode behind a word counts, within or before one it doesn't.
    # The start of the document counts as a word.
    for keys, expected in (("2ggA", [(1, 3)]), ("2gga", []), ("2ggi", []), ("i", [(0, 0)])):
        d.press(keys)
        assert d.requests() == expected, keys
        d.press(ESC + ESC + "gg0")
        d.requests(0)
    # A trigger character asks at once, also in front of an existing one.
    d.press("4ggA")
    assert d.requests() == [(3, 1)]
    d.press(ESC + ESC + "3ggAcd")
    assert (2, 5) in d.requests()
    d.press(".")
    assert d.requests() == [(2, 6)]


def deletions(s):
    """Deleting letters after the trigger keeps it, deleting its text doesn't."""
    d = Completions(s, "\n\n", "[editor]\ncompletion-timeout = 300\n")
    d.offer("foobar", "food")
    d.press("jifood\x7f")
    assert d.requests(1) == [(1, 3)]
    d.write("\n\n")
    d.press("jifo\x7f")
    assert d.requests(1) == []


def keys(s):
    d = Completions(s, "fo bar\n")
    d.offer("foo_bar", "fooBar", "fan")
    d.press("ea" + C_X)
    d.menu("fooBar", "foo_bar")
    assert (0, 2) in d.requests()
    # Asking again and deleting forward leave the menu alone. Control keys
    # without a binding type their letter, which filters.
    d.press(C_X)
    d.press(DELETE)
    d.menu("fooBar", "foo_bar")
    d.line(0, "fobar")
    d.press("o")
    d.press("\x7f")
    d.menu("fooBar", "foo_bar")
    d.press("\x1b[C")
    d.menu()
    d.write("fo bar\n")
    d.press("ea" + C_X)
    d.press(C_A)
    d.line(0, "foa", "bar")
    d.menu("foo_bar", "fooBar")


def preview(s):
    """A preview marks the document as modified, a cancelled one restores its text."""
    d = Completions(s, "fo\n")
    d.offer("foobar")
    d.press("ea" + C_X)
    assert "[+]" not in s.screen.row(22)
    d.press(C_N)
    d.line(0, "foobar")
    assert "[+]" in s.screen.row(22), s.text()
    d.press("\x03")
    d.line(0, "fo")
    # The replacement and its removal stay behind as one change.
    d.press(ESC)
    assert "[+]" in s.screen.row(22), s.text()
    d.press("u")
    d.line(0, "fo")
    assert "[+]" not in s.screen.row(22), s.text()


def lists(s):
    """A malformed item spoils the list of its server."""
    d = Completions(s, "fo\n")
    for bad in (dict(nolabel=1), dict(label="fob", kind="x"), dict(label="fob", tags=5),
                dict(label="fob", documentation=dict(kind="x", value="y"))):
        d.offer("foo", bad)
        d.press("ea" + C_X)
        d.menu()
        d.write("fo\n")
    d.offer("foo", dict(label="fob", kind=99, tags=[], documentation=dict(kind="plaintext", value="y")))
    d.press("ea" + C_X)
    d.menu("foo", "fob")


def inserted(s):
    d = Completions(s, "fo x\n")

    def accept(text, **item):
        d.write("fo x\n")
        d.offer(dict(label="foo", **item))
        d.press("ea" + C_X)
        d.press(C_N + "\r")
        d.line(0, *text.split())
    accept("foo x")
    accept("x", insertText="")
    accept("a$1b x", insertText="a$1b")
    accept("ab x", insertText="a$1b", kind=15)
    accept("ab x", insertText="a$1b", insertTextFormat=2)
    accept("Fo x", textEdit=dict(range=span(0, 0, 1), newText="F"))
    # An edit outside of the document inserts nothing.
    accept("fo x", textEdit=dict(range=span(9, 0, 1), newText="F"))


def cursors(s):
    """Without a textEdit each cursor completes its own word. The primary stays the last one."""
    d = Completions(s, "xfo a\nfo b\nfo c\n")

    def accept(item, status, *lines):
        d.write("xfo a\nfo b\nfo c\n")
        d.offer(item)
        d.press("CC")
        d.press("ea" + C_X)
        d.press(C_N + "\r")
        d.press("Z")
        for i, line in enumerate(lines):
            d.line(i, *line.split())
        assert " ".join(s.screen.row(22).split()).endswith(status), s.text()
        d.press(ESC + ",")
    accept(dict(label="foo"), "3/3 sels 3:5", "fooZ a", "fooZ b", "fooZ c")
    accept(dict(label="foo", insertText="f($1)", insertTextFormat=2), "3/3 sels 3:4", "f(Z) a", "f(Z) b", "f(Z) c")


def indented(s):
    """Any white space before the word indents the lines after it. Tabs align to its width."""
    d = Completions(s, "\n")
    d.offer(dict(label="foo", insertText="a\nb\n\tc", insertTextFormat=2))
    for space, tab in (("  ", "  "), ("\u3000", "  "), ("\u00a0 ", "  "), ("\f", "   ")):
        d.write(f"{space}fo\n")
        d.press("A" + C_X)
        d.press(C_N + "\r" + ESC + ":w\r")
        saved = (d.root / "main.probe").read_text()
        assert saved == f"{space}a\n{space}b\n{space}{tab}c\n", ascii(saved)


CASES = (triggers, deletions, keys, preview, lists, inserted, cursors, indented)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    parser.add_argument("names", nargs="*")
    args = parser.parse_args()
    cases = [case for case in CASES if not args.names or case.__name__ in args.names]
    for exe in editors(args.reference):
        for case in cases:
            with script(exe) as s:
                case(s)
        print(f"{len(cases)} completion sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
