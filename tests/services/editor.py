"""Black-box service checks against the actual editor and its terminal loop."""
from pathlib import Path
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import terminal
from cli import Sandbox


class Motions(Sandbox):
    def git(self, *args):
        subprocess.run(["git", "-c", "user.email=hx@example.invalid", "-c", "user.name=Tests",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                       env=self.env, cwd=self.root, check=True, stdout=subprocess.PIPE)

    def test_change_commands(self):
        self.git("init", "--initial-branch=main")
        original = "alpha\nold\nstable\nsecond\ntail\n"
        path = self.file("changes.txt", original.encode())
        self.git("add", ".")
        self.git("commit", "-m", "Original")
        path.write_text("alpha\nstaged\nstable\nSECOND\ntail\n")
        self.git("add", ".")
        current = "alpha\nNEW\nstable\nSECOND\ntail\n"
        path.write_text(current)
        for keys in ("]g", "[G", "jmig", "jmag"):
            self.assertEqual(self.snapshot(keys, path.name)["selections"], [[6, 10]], keys)
        for keys in ("2]g", "]G", "]g]g"):
            self.assertEqual(self.snapshot(keys, path.name)["selections"], [[17, 24]], keys)
        self.assertEqual(self.snapshot("ge[g", path.name)["selections"], [[24, 17]])
        self.assertEqual(self.snapshot("]g<C-o>", path.name)["selections"], [[0, 1]])
        self.assertEqual(self.snapshot("]g:diffget<ret>", path.name)["text"],
                         "alpha\nold\nstable\nSECOND\ntail\n")
        self.assertEqual(self.snapshot("%:diffg<ret>", path.name)["text"], original)
        self.assertEqual(self.snapshot("%:diffg<ret>u", path.name)["text"], current)
        self.assertTrue(self.snapshot(":diffg<ret>", path.name)["error"])
        self.assertEqual(path.read_text(), current)

    def test_encoded_change(self):
        self.git("init", "--initial-branch=main")
        path = self.file("changes.txt", "a\nb\nc\n".encode("utf-16"))
        self.git("add", ".")
        self.git("commit", "-m", "Original")
        path.write_bytes("a\nB\nc\n".encode("utf-16"))
        result = self.snapshot("]g:diffg<ret>:w<ret>", path.name)
        self.assertEqual(result["text"], "a\nb\nc\n")
        self.assertEqual(path.read_bytes(), "a\nb\nc\n".encode("utf-16"))

    def test_hidden_word_completion(self):
        path = self.file("word.txt", b"shar\n")
        other = self.file("hidden.txt", b"sharedword\n")
        result = self.snapshot("A<C-x><C-y><esc>", path.name, other.name)
        self.assertEqual(result["text"], "sharedword\n")
        self.file("config/helix/languages.toml", b"[[language]]\nname='rust'\n"
                  b"word-completion.enable=false\npath-completion=false\n")
        rust = self.file("example.rs", b"shar\n")
        result = self.snapshot("A<C-x>", rust.name, other.name)
        self.assertEqual(result["status"], "No completions available")

    def test_local_completion(self):
        path = self.file("file.txt", b"prefix\npr\n")
        result = self.snapshot("jA<C-x><C-y><esc>", path.name)
        self.assertEqual(result["text"], "prefix\nprefix\n")
        self.file("blueberry.cfg")
        result = self.snapshot("i./blue<C-x><C-y><esc>", path.name)
        self.assertEqual(result["text"], "./blueberry.cfgprefix\npr\n")


class Session(terminal.Terminal):
    def setUp(self):
        super().setUp()
        self.source = self.file("main.rs", b"pr\n")
        self.other = self.file("more text.rs", b"pr();\n")
        self.env["GOOSELIX_LSP"] = str(Path(__file__).with_name("editor_peer.py").resolve())
        self.env["PYTHONDONTWRITEBYTECODE"] = "1"

    def begin(self):
        self.start(self.source.name)
        self.expect(b"Peer ready")

    def transcript(self, *methods):
        log = (self.root / "peer.log").read_text()
        self.assertNotIn("Traceback", log)
        for method in methods:
            self.assertIn(method, log)
        self.assertIn("shutdown", log)

    def test_workspace_rename(self):
        self.begin()
        self.send(b" k")
        self.expect(b"Display the argument")
        self.send(b"\x1b[27u r")
        self.expect(b"oldName")
        self.send(b"\x15newName\r")
        self.expect(b"newName")
        self.send(b":wqa\r")
        self.finish()
        self.transcript("hover", "prepareRename", "rename")
        self.assertEqual(self.source.read_text(), "newName\n")
        self.assertEqual(self.other.read_text(), "newName();\n")

    def test_rename_with_hidden_unsaved_edits(self):
        self.start(self.source.name, self.other.name)
        self.expect(b"Peer ready")
        self.send(b":bn\r")
        self.expect(b"more text.rs")
        self.send(b"A // unsaved\x1b[27u")
        self.expect(b"unsaved")
        self.send(b":bp\r")
        self.expect(b"main.rs")
        self.send(b" r")
        self.expect(b"oldName")
        self.send(b"\x15newName\r")
        self.expect(b"newName")
        self.assertEqual(self.other.read_text(), "pr();\n")
        self.send(b":wa\r")
        self.expect(b"SAVEDOTHER")
        self.send(b":qa\r")
        self.finish()
        self.transcript("didChange more%20text.rs", "didSave more%20text.rs")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("didOpen"), 2, log)
        self.assertEqual(log.count("didClose"), 2, log)
        self.assertEqual(self.source.read_text(), "newName\n")
        self.assertEqual(self.other.read_text(), "newName(); // unsaved\n")

    def test_file_notifications(self):
        self.begin()
        self.send(b":move moved.rs\r")
        self.expect(b"RENAMED")
        self.send(b":write created.rs\r")
        self.expect(b"CREATED")
        self.send(b":qa\r")
        self.finish()
        self.transcript("didRenameFiles", "didCreateFiles", "didOpen created.rs", "didClose moved.rs")
        self.assertFalse(self.source.exists())
        self.assertEqual((self.root / "created.rs").read_text(), "pr\n")

    def test_language_server_options(self):
        self.file("config/helix/config.toml", b"[editor.lsp]\nsnippets=false\n"
                  b"auto-document-highlight=true\ngoto-reference-include-declaration=false\n")
        self.env["EXPECT_OPTIONS"] = "1"
        self.begin()
        self.send(b"gr")
        self.expect(b"more text.rs")
        self.send(b":qa\r")
        self.finish()
        self.transcript("documentHighlight", "references")

    def test_signature_help(self):
        self.begin()
        self.send(b"A(")
        self.expect(b"SIGNATURE")
        self.send(b"value)\x1b[27u:wq\r")
        self.finish()
        self.transcript("signatureHelp")
        self.assertEqual(self.source.read_text(), "pr(value)\n")

    def test_snippet(self):
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x19")
        self.expect(b"input")
        self.send(b"\t\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), "print(input)\n")

    def test_placeholder_replacement(self):
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x19")
        self.expect(b"input")
        self.send(b"value\t!\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), "print(value)!\n")

    def test_document_link(self):
        self.begin()
        self.send(b" k")
        self.expect(b"Display the argument")
        self.send(b"\x1b[27ugf")
        self.expect(b"more text.rs")
        self.send(b":qa!\r")
        self.finish()
        self.transcript("documentLink")


def load_tests(loader, suite, pattern):
    result = unittest.TestSuite()
    result.addTests(loader.loadTestsFromTestCase(Motions))
    for name in Session.__dict__:
        if name.startswith("test_"):
            result.addTest(Session(name))
    return result


if __name__ == "__main__":
    unittest.main()
