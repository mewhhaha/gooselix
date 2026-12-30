"""Incremental LSP edits in the actual editor, including multi-cursor ranges."""
import json
from pathlib import Path
import sys
import time
import traceback
import unittest

from peer import read, write


def offset(text, position, encoding):
    lines = text.splitlines(keepends=True)
    row, col = position["line"], position["character"]
    before = len("".join(lines[:row]))
    if row == len(lines):
        assert col == 0 and text.endswith(("\n", "\r"))
        return before
    for ch in lines[row].rstrip("\r\n"):
        if col == 0:
            return before
        col -= len(ch.encode(encoding)) // {"utf-8": 1, "utf-16-le": 2, "utf-32-le": 4}[encoding]
        before += 1
        assert col >= 0
    assert col == 0
    return before


def run_peer(log, encoding):
    def send(**params):
        write(dict(jsonrpc="2.0", **params))

    def status(text):
        send(method="window/showMessage", params=dict(type=3, message=text))

    version = -1
    text = ""
    index = 0
    while message := read():
        params = message.get("params")
        method = message.get("method")
        if method == "initialize":
            caps = dict(positionEncoding=encoding.removesuffix("-le"),
                        textDocumentSync=dict(change=2, openClose=True, save=dict(includeText=True)))
            send(id=message["id"], result=dict(capabilities=caps))
        elif method == "textDocument/didOpen":
            version = params["textDocument"]["version"]
            text = params["textDocument"]["text"]
            status("TXREADY")
        elif method == "textDocument/didChange":
            assert params["textDocument"]["version"] > version
            version = params["textDocument"]["version"]
            changes = params["contentChanges"]
            for change in changes:
                start = offset(text, change["range"]["start"], encoding)
                end = offset(text, change["range"]["end"], encoding)
                assert start <= end
                text = text[:start] + change["text"] + text[end:]
            index += 1
            print(json.dumps(dict(changes=changes, text=text)), file=log, flush=True)
            status(f"TX{index}")
        elif method == "textDocument/didSave":
            assert params["text"] == text
            status("TXSAVED")
        elif method == "textDocument/didClose" and encoding == "utf-8":
            # A peer can still be processing the final close when quit
            # arrives. It should receive shutdown and exit together.
            time.sleep(0.05)
        elif method == "shutdown":
            send(id=message["id"], result=None)
        elif method == "exit":
            Path("transactions.closed").touch()
            return


if __name__ == "__main__" and "--peer" in sys.argv:
    with Path("transactions.log").open("a") as out:
        try:
            run_peer(out, sys.argv[-1])
        except Exception:
            traceback.print_exc(file=out)
            raise
    sys.exit()

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import terminal


class Transactions(terminal.Terminal):
    def begin(self, encoding, middle="unchanged"):
        self.original = f"💡foo | foo\r\n{middle}\r\n日foo..foo\r\n"
        self.path = self.file("main.rs", self.original.encode())
        self.file("config/helix/config.toml", b"[editor]\nauto-completion = false\n")
        self.file("config/helix/languages.toml", f"""
[[language]]
name = "rust"
language-servers = ["incremental"]

[language-server.incremental]
command = {json.dumps(sys.executable)}
args = ["-B", {json.dumps(str(Path(__file__).resolve()))}, "--peer", "{encoding}"]
""".encode())
        self.start(self.path.name)
        self.expect(b"TXREADY")

    def end(self, expected):
        self.send(b":w\r")
        self.expect(b"TXSAVED")
        self.send(b":q\r")
        self.finish()
        self.assertEqual(self.path.read_bytes(), expected.encode())
        self.assertTrue((self.root / "transactions.closed").exists(), "missing LSP exit")
        events = (self.root / "transactions.log").read_text()
        self.assertNotIn("Traceback", events)
        return [json.loads(row) for row in events.splitlines()]

    def delete(self, encoding, width, second, middle="unchanged"):
        self.begin(encoding, middle)
        self.send(b"%sfoo\rd")
        self.expect(b"TX1")
        text = self.original.replace("foo", "")
        event, = self.end(text)
        self.assertEqual(event["text"], text)
        self.assertEqual(len(event["changes"]), 4)
        for change, row, pos in zip(event["changes"], [0, 0, 2, 2], [width, width + 3, second, second + 2]):
            self.assertEqual(change, dict(text="", range=dict(start=dict(line=row, character=pos),
                                                               end=dict(line=row, character=pos + 3))))

    def test_utf16(self):
        # A large unchanged region must not be sent back to the server.
        self.delete("utf-16-le", 2, 1, "x" * 32768)

    def test_utf8(self):
        self.delete("utf-8", 4, 3)

    def test_utf32(self):
        self.delete("utf-32-le", 1, 1)

    def test_reload_all_with_split_jumplist(self):
        # helix-term/tests/test/splits.rs. A jump saved in one split can
        # point past EOF after the other split reloads a shorter snapshot.
        self.begin("utf-16-le")
        self.send(b"\x17s] ")
        self.expect(b"TX1")
        self.send(b"%2Gms/")
        self.expect(b"TX2")
        self.send(b":rla\r")
        self.expect(b"TX3")
        self.send(b"%J\x17q")
        self.expect(b"TX4")
        final = " ".join(self.original.splitlines()) + "\r\n"
        first, second, reload, joined = self.end(final)
        self.assertIn("\r\n\r\n", first["text"])
        self.assertIn("/\r\n/", second["text"])
        self.assertEqual(reload["text"], self.original)
        self.assertEqual(joined["text"], final)

    def test_large_insertion(self):
        self.begin("utf-16-le")
        value = 'λ"\\🪿' * 32768
        self.send(b"li\x1b[200~" + value.encode() + b"\x1b[201~\x1b[27u")
        self.expect(b"TX1")
        self.send(b"u")
        self.expect(b"TX2")
        self.send(b"U")
        self.expect(b"TX3")
        expected = "💡" + value + self.original[1:]
        first, undo, redo = self.end(expected)
        start = dict(line=0, character=2)
        insert = dict(text=value, range=dict(start=start, end=start))
        self.assertEqual(first["changes"], [insert])
        self.assertEqual(redo["changes"], [insert])
        end = dict(line=0, character=2 + len(value.encode("utf-16-le")) // 2)
        self.assertEqual(undo["changes"], [dict(text="", range=dict(start=start, end=end))])
        self.assertEqual(undo["text"], self.original)

    def test_history(self):
        self.begin("utf-16-le")
        self.send(b"%sfoo\riX")
        self.expect(b"TX1")
        self.send("😃".encode())
        self.expect(b"TX2")
        self.send(b"\x1b[27uu")
        self.expect(b"TX3")
        self.send(b"U")
        self.expect(b"TX4")
        final = self.original.replace("foo", "X😃foo")
        first, second, undo, redo = self.end(final)
        self.assertEqual([len(first["changes"]), len(second["changes"])], [4, 4])
        self.assertEqual(first["text"], self.original.replace("foo", "Xfoo"))
        self.assertEqual(second["text"], final)
        self.assertEqual(undo["text"], self.original)
        self.assertEqual(redo["text"], final)


def load_tests(loader, suite, pattern):
    return unittest.TestSuite(Transactions(name) for name in Transactions.__dict__ if name.startswith("test_"))


if __name__ == "__main__":
    unittest.main()
