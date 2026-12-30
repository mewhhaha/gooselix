"""Interactive LSP bursts, stale reports and shutdown with incomplete input."""
import json
import os
from pathlib import Path
import sys
import time
import traceback
import unittest

from peer import read, write


COUNT = 8000


def diagnostics(mode, uri, version):
    def item(i):
        line, col = (35, 4 * i) if mode == "long" else (i + 1, 0)
        return dict(range=dict(start=dict(line=line, character=col), end=dict(line=line, character=col + 3)),
                    severity=1, source="fixture", message=f"problem {i} 🚀")

    params = dict(uri=uri, version=version, diagnostics=[item(i) for i in range(COUNT)])
    return dict(jsonrpc="2.0", method="textDocument/publishDiagnostics", params=params)


def persistent_report(uri, version, updated=False):
    message = diagnostics("persistent", uri, version)
    rows = message["params"]["diagnostics"]
    for i, item in enumerate(rows):
        item["source"] = "clippy" if i % 2 else "rustc"
        item["range"]["start"]["line"] = item["range"]["end"]["line"] = i * 2 + 1
        item["data"] = dict(related=[i, 1 if updated and i == 1 else 0])
    if updated:
        rows.reverse()
    return message


def large_source():
    return "head\n" + (" " * 116 + 'x"\\🪿abc\\\n') * 16384


def completion_item(index):
    def edit(line, end, text):
        return dict(range=dict(start=dict(line=line, character=0), end=dict(line=line, character=end)),
                    newText=text)

    return dict(label=f"candidate{index:04}", kind=3, textEdit=edit(0, 4, "replacement"),
                additionalTextEdits=[edit(1, 3, "import")],
                data=dict(index=index, nested=[None, "🪿\\\n", False, dict(ids=list(range(70)))]))


def save_peer(log):
    def send(**fields):
        write(dict(jsonrpc="2.0", **fields))

    original = large_source()
    expected = ["x", "xy", "xyz"]
    saved = False
    version = 0
    while message := read():
        method = message.get("method")
        print(method, file=log, flush=True)
        if method == "initialize":
            caps = dict(textDocumentSync=dict(change=1, openClose=True, save=dict(includeText=True)))
            send(id=message["id"], result=dict(capabilities=caps))
        elif method == "textDocument/didOpen":
            doc = message["params"]["textDocument"]
            assert doc["text"] == original
            version = doc["version"]
            send(method="window/showMessage", params=dict(type=3, message="OPENED"))
            # Stop reading after the first packet has started. The editor
            # must process more input and finish a save under backpressure.
            assert sys.stdin.buffer.peek(1)
            send(method="window/showMessage", params=dict(type=3, message="BLOCKED"))
            deadline = time.monotonic() + 15
            while not Path("resume").exists():
                assert time.monotonic() < deadline
                time.sleep(0.005)
        elif method == "textDocument/didChange":
            params = message["params"]
            assert params["textDocument"]["version"] > version
            version = params["textDocument"]["version"]
            assert params["contentChanges"] == [dict(text=expected.pop(0) + original)]
            if not expected:
                assert saved
                send(method="window/showMessage", params=dict(type=3, message="ALLCHANGES"))
        elif method == "textDocument/didSave":
            assert not saved and expected == ["xyz"]
            assert message["params"]["text"] == "xy" + original
            saved = True
        elif method == "exit":
            Path("closed").touch()
            return
        elif "id" in message:
            send(id=message["id"], result=None)


def server(mode, log):
    if mode == "save":
        return save_peer(log)

    def send(**fields):
        write(dict(jsonrpc="2.0", **fields))

    def barrier(name):
        send(method="workspace/configuration", params=dict(items=[]), id=name)

    remaining = b""
    published_update = False
    uri = None
    version = 0
    while message := read():
        method = message.get("method")
        print(method or message["id"], file=log, flush=True)
        if method == "initialize":
            caps = dict(textDocumentSync=dict(change=1, openClose=True))
            if mode in ("completion", "last-option"):
                caps["completionProvider"] = dict(resolveProvider=True)
            send(id=message["id"], result=dict(capabilities=caps))
        elif method == "textDocument/completion":
            # A result preceding its ID is valid. These 4096 wire items fit
            # in 16 MiB, but an expanded JSON tree exceeds the node budget.
            send(result=dict(isIncomplete=False, items=[completion_item(i) for i in range(4096)]),
                 id=message["id"])
        elif method == "completionItem/resolve":
            index = 4095 if mode == "last-option" else 0
            assert message["params"] == completion_item(index)
            reply = dict(message["params"], documentation="RESOLVED")
            if index:
                reply["label"] = "last-candidate"
                reply["textEdit"]["newText"] = "last-option"
            send(id=message["id"], result=reply)
        elif method == "textDocument/didOpen":
            doc = message["params"]["textDocument"]
            uri, version = doc["uri"], doc["version"]
            if mode in ("completion", "last-option"):
                send(method="window/showMessage", params=dict(type=3, message="BURSTSTART"))
                continue
            if mode == "persistent":
                write(persistent_report(uri, version))
                barrier("original")
                continue
            raw = json.dumps(diagnostics(mode, uri, version), separators=(",", ":")).encode()
            send(method="window/showMessage", params=dict(type=3, message="BURSTSTART"))
            # Split the frame inside the JSON payload. For edit and close,
            # the editor must send the next notification without a reply.
            sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(raw) + raw[:4096])
            sys.stdout.buffer.flush()
            if mode == "long":
                sys.stdout.buffer.write(raw[4096:])
                sys.stdout.buffer.flush()
                Path("last-byte").touch()
                barrier("long")
            else:
                remaining = raw[4096:]
        elif method == "textDocument/didChange" and mode == "persistent" and not published_update:
            params = message["params"]
            if not params["contentChanges"][0]["text"].startswith("NEW\nhead\n"):
                continue
            published_update = True
            write(persistent_report(uri, params["textDocument"]["version"], updated=True))
            barrier("mixed")
        elif method == "textDocument/didChange" and remaining:
            assert mode == "edit"
            version = message["params"]["textDocument"]["version"]
            text = message["params"]["contentChanges"][0]["text"]
            assert text.startswith("NEW head\n"), text[:60]
            sys.stdout.buffer.write(remaining)
            sys.stdout.buffer.flush()
            remaining = b""
            barrier("old")
        elif method is None:
            assert message["result"] == [], message
            if message["id"] == "original":
                send(method="window/showMessage", params=dict(type=3, message="BURSTSTART"))
            elif message["id"] == "old":
                write(diagnostics(mode, uri, version))
                barrier("new")
            else:
                Path("accepted").touch()
                send(method="window/showMessage", params=dict(type=3, message="BURSTEND"))
        elif method == "shutdown" and not remaining:
            send(id=message["id"], result=None)
        elif method == "exit":
            Path("closed").touch()
            return
        elif "id" in message and not remaining:
            send(id=message["id"], result=None)


if __name__ == "__main__" and "--peer" in sys.argv:
    with Path("burst.log").open("a") as out:
        try:
            server(sys.argv[-1], out)
        except Exception:
            traceback.print_exc(file=out)
            raise
    sys.exit()

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import terminal


class Bursts(terminal.Terminal):
    def begin(self, mode):
        self.original = "head\n" + ("\n" * 34 + "bad " * COUNT + "\n" if mode == "long" else "bad\n" * COUNT)
        if mode == "save":
            self.original = large_source()
        if mode == "persistent":
            self.original = "head\n" + "bad\n" * (2 * COUNT)
        self.path = self.file("main.rs", self.original.encode())
        self.file("config/helix/config.toml", b"""[editor]
auto-completion = false
[editor.statusline]
left = ["workspace-diagnostics"]
right = ["diagnostics"]
workspace-diagnostics = ["error"]
""")
        self.file("config/helix/languages.toml", f"""
[[language]]
name = "rust"
language-servers = ["burst"]

[language-server.burst]
command = {json.dumps(sys.executable)}
args = ["-B", {json.dumps(str(Path(__file__).resolve()))}, "--peer", "{mode}"]
""".encode())
        self.start(self.path.name)
        self.expect(b"OPENED" if mode == "save" else b"BURSTSTART", 10)

    def end(self, keys, *messages):
        self.send(keys)
        self.finish()
        log = (self.root / "burst.log").read_text()
        self.assertTrue((self.root / "closed").exists(), log)
        self.assertNotIn("Traceback", log)
        self.assertEqual(log.splitlines()[-2:], ["shutdown", "exit"])
        for message in messages:
            self.assertIn(message, log)

    def test_deferred_completion(self):
        self.begin("completion")
        self.send(b"i\x18")
        self.expect(b"candidate0000", 15)
        self.send(b"\x0e")
        self.expect(b"RESOLVED", 10)
        self.end(b"\r\x1b[27u:wq\r", "textDocument/completion", "completionItem/resolve")
        self.assertEqual(self.path.read_text(), "replacement\nimport\n" + "bad\n" * (COUNT - 1))

    def test_last_completion(self):
        self.begin("last-option")
        self.send(b"i\x18")
        self.expect(b"candidate0000", 15)
        self.send(b"\x10")  # Ctrl-P wraps to the last page
        self.expect(b"candidate4095", 10)
        self.expect(b"RESOLVED", 10)
        self.end(b"\r\x1b[27u:wq\r", "textDocument/completion", "completionItem/resolve")
        self.assertEqual(self.path.read_text(), "last-option\nimport\n" + "bad\n" * (COUNT - 1))

    def test_outgoing_snapshots(self):
        self.begin("save")
        self.send(b"ix\x1b[27u")
        self.expect(b"BLOCKED")
        self.send(b"iy\x1b[27u:w\r")
        self.expect(b"written", 10)
        self.send(b"iz\x1b[27u")
        self.expect(b"xyzhead")
        self.file("resume")
        self.expect(b"ALLCHANGES", 15)
        self.end(b":q!\r", "textDocument/didSave", "textDocument/didClose")
        self.assertEqual(self.path.read_text(), "xy" + self.original)

    def test_edit_before_publication(self):
        self.begin("edit")
        self.send(b"iNEW \x1b[27u")
        self.expect(b"BURSTEND", 15)
        self.assertIn("W ● 8000", "".join("".join(row) for row in self.frames.rows.values()))
        self.end(b"]dcfixed\x1b[27u:wq\r", "old", "new")
        self.assertEqual(self.path.read_text(), "NEW head\nfixed\n" + "bad\n" * (COUNT - 1))

    def test_mapped_diagnostics(self):
        self.begin("persistent")
        self.send(b"iNEW\r\x1b[27u")
        self.expect(b"BURSTEND", 15)
        # Reordering rustc leaves the old byte ranges mapped through the
        # new first line. A data change for Clippy replaces its whole group.
        self.end(b"gg]dcfirst\x1b[27u]dcsecond\x1b[27u:wq\r", "original", "mixed")
        self.assertEqual(self.path.read_text(), "NEW\nhead\nfirst\nsecond\n" + "bad\n" * (2 * COUNT - 2))

    def test_close_incomplete(self):
        self.begin("close")
        self.end(b":q\r", "textDocument/didClose")
        self.assertEqual(self.path.read_text(), self.original)

    def test_long_line(self):
        self.begin("long")
        start = time.monotonic()
        delays = []
        # Every command draws a distinct status during the burst. The
        # configuration response marks completion of the preceding report.
        while not (self.root / "accepted").exists():
            before = time.monotonic()
            self.assertLess(before - start, 15)
            label = f"Tick{len(delays)}!".encode()
            self.send(b":echo " + label + b"\r")
            self.expect(label)
            delays.append(time.monotonic() - before)
        self.assertTrue((self.root / "last-byte").exists())
        if os.environ.get("GOOSELIX_BURST_REPORT"):
            print(f"{COUNT} diagnostics, {len(delays)} commands, "
                  f"total {1000 * (time.monotonic() - start):.1f} ms, "
                  f"slowest command {1000 * max(delays, default=0):.1f} ms")
        self.end(b":q\r", "long")


def load_tests(loader, suite, pattern):
    return unittest.TestSuite(Bursts(name) for name in Bursts.__dict__ if name.startswith("test_"))


if __name__ == "__main__":
    unittest.main()
