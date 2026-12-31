"""Hold back the parser of an open document. The editor must draw, move and
edit without it, and show the same colors as ever once the parser replies."""
import contextlib
import os
from pathlib import Path
import shutil
import signal
import subprocess
import time
import unittest

from cli import EXE, Sandbox
from screen import Session

FIXTURES = Path(__file__).resolve().parent / "tree_sitter_core"
ROWS, COLUMNS = 24, 80
ESCAPE = b"\x1b"
TEXT = "d8d8d8"  # The foreground of base16_default_dark.
CONFIG = b"""theme = "base16_default_dark"
[editor]
true-color = true
auto-pairs = false
auto-completion = false
word-completion.enable = false
lsp.enable = false
"""
LANGUAGE = b"""use-grammars = { only = ["json"] }
[[grammar]]
name = "json"
source = { path = "source" }
"""


def document(lines):
    rows = [f'  "key_{i}": [{i}, true, "text {i}", null],' for i in range(lines)]
    return "{\n" + "\n".join(rows) + '\n  "last": 0\n}\n'


class PendingColors(Sandbox):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.grammar = None

    def setUp(self):
        super().setUp()
        runtime = self.root / "runtime"
        self.env.update(GOOSELIX_RUNTIME=str(runtime), TERM="xterm-256color", COLORTERM="truecolor")
        self.file("config/helix/config.toml", CONFIG)
        self.file("config/helix/languages.toml", LANGUAGE)
        self.installed = runtime / "grammars/json.tsg"
        if PendingColors.grammar is None:
            shutil.copytree(FIXTURES / "json/src", self.root / "source/src")
            subprocess.run([EXE, "--grammar", "build"], env=self.env, cwd=self.root, check=True,
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
            PendingColors.grammar = self.installed.read_bytes()
        self.installed.parent.mkdir(parents=True, exist_ok=True)
        self.installed.write_bytes(self.grammar)

    def open(self, name, text):
        path = self.root / name
        path.write_text(text)
        session = Session([EXE, path], self.root, self.env, ROWS, COLUMNS)
        self.addCleanup(session.close)
        return session

    def shown(self, session, text, timeout=5):
        lines = session.screen.lines
        self.assertTrue(session.wait(lambda: any(text in line for line, _ in lines()), timeout), (text, lines()))

    def type(self, session, keys):
        """Escape starts a sequence unless it arrives on its own."""
        for key in keys:
            if key == ESCAPE:
                self.shown(session, "INS", 2)
            session.send(key)
            if key == ESCAPE:
                self.shown(session, "NOR", 2)

    def body(self, session):
        """The text and colors of the document, without the statusline."""
        return session.screen.lines()[: ROWS - 2]

    def undisturbed(self, text, keys):
        """Type the same keys once the parser is done with the previous one."""
        session = self.open("reference.json", text)
        self.shown(session, "NOR")
        session.idle()
        for key in keys:
            self.type(session, [key])
            session.idle(0.1)
        return session

    def signal(self, workers, number):
        for worker in workers:
            # Some children only live for one short task.
            with contextlib.suppress(ProcessLookupError):
                os.kill(worker, number)

    def stop(self, session):
        pid = session.process.pid
        workers = list(map(int, Path(f"/proc/{pid}/task/{pid}/children").read_text().split()))
        # A stopped child would outlive the editor of a failed test.
        self.addCleanup(self.signal, workers, signal.SIGCONT)
        self.signal(workers, signal.SIGSTOP)
        return workers

    def color(self, session, text):
        """The foreground of the first letter of TEXT."""
        for y in range(ROWS):
            if text in session.screen.text(y):
                return session.screen.cells[y][session.screen.text(y).index(text)][1][0]

    def settles(self, session, reference, word):
        """Both show the same colors in the end, also for the new WORD."""
        def done():
            reference.poll(0)
            return self.color(reference, word) != TEXT and self.body(session) == self.body(reference)

        session.wait(done)
        session.idle()
        reference.idle()
        self.assertNotIn(self.color(reference, word), (None, TEXT))
        self.assertEqual(self.body(session), self.body(reference))

    def test_draws_and_edits_before_the_first_parse(self):
        text = document(20000)
        keys = [b"j", b"i", b' "new": [1, "two"],', ESCAPE, b"ge", b"gg"]
        session = self.open("slow.json", text)
        self.shown(session, '"key_3": [3, true, "text 3", null],')
        workers = self.stop(session)
        session.idle(0.1)
        # A fast machine can be done with the parse by now.
        plain = self.color(session, "key_3") == TEXT
        self.type(session, keys[:4])
        self.shown(session, '"new": [1, "two"],', 2)
        session.send(keys[4])
        self.shown(session, '"last": 0', 2)
        session.send(keys[5])
        self.shown(session, '"key_3"', 2)
        if plain:
            # The lexer takes over after a while.
            self.assertTrue(session.wait(lambda: self.color(session, "key_3") != TEXT))
        self.signal(workers, signal.SIGCONT)
        self.settles(session, self.undisturbed(text, keys), 'new": [')

    def test_carries_colors_through_edits(self):
        text = document(400)
        keys = [b"5gg", b"i", b' "new": [1, "two"],', ESCAPE, b"3ggxd", b"/key_6\r", b"i", b"longer_", ESCAPE]
        session = self.open("slow.json", text)
        session.idle()
        key, number = self.color(session, "key_3"), self.color(session, "3, true")
        self.assertNotIn(TEXT, (key, number))
        workers = self.stop(session)
        self.assertTrue(workers)
        self.type(session, keys)
        self.shown(session, "longer_key_6", 2)
        for word, color in (("key_3", key), ("3, true", number), ("longer_key_6", key), ("6, true", number)):
            self.assertEqual(self.color(session, word), color, word)
        self.signal(workers, signal.SIGCONT)
        self.settles(session, self.undisturbed(text, keys), 'new": [')
        session.send(b":wq\r")
        self.assertEqual(session.process.wait(5), 0)
        lines = text.splitlines()
        lines[4] = ' "new": [1, "two"],' + lines[4]
        del lines[2]
        lines[6] = lines[6].replace("key_6", "longer_key_6")
        self.assertEqual((self.root / "slow.json").read_text().splitlines(), lines)

    def test_lexes_a_long_file_in_steps(self):
        # C has no grammar here. Only the first line tells that the last is
        # inside a comment.
        count = 400000
        session = self.open("long.c", "/* open\n" + "int number = 12;\n" * count)
        self.shown(session, "int number")
        session.idle(0.1)
        comment = self.color(session, "number")
        self.assertNotIn(comment, (None, TEXT))
        session.send(b"ge")
        self.shown(session, f"{count + 1} ", 2)
        for word in ("int", "number", "12;"):
            self.assertTrue(session.wait(lambda: self.color(session, word) == comment), word)
        # The states up to here are still good after an edit.
        self.type(session, [b"i", b"char", ESCAPE])
        self.shown(session, "charint", 2)
        self.assertEqual(self.color(session, "charint"), comment)

    def test_survives_a_lost_parser(self):
        session = self.open("lost.json", document(400))
        session.idle()
        workers = self.stop(session)
        session.send(b"i[1, 2],")
        self.shown(session, "[1, 2],", 2)
        self.signal(workers, signal.SIGKILL)
        self.type(session, [ESCAPE, b"2ggi[3, 4],", ESCAPE])
        self.shown(session, "[3, 4],", 2)
        self.assertTrue(session.wait(lambda: self.color(session, "4],") not in (None, TEXT)))
        session.send(b":q!\r")
        self.assertEqual(session.process.wait(5), 0)


if __name__ == "__main__":
    unittest.main()
