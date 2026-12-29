"""Black-box service checks against the actual editor and its terminal loop."""
from pathlib import Path
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import terminal
from save import LANGUAGES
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

    def save_case(self, flags, expected, actions, formatting):
        self.file("config/helix/languages.toml", LANGUAGES.encode())
        save = self.file("save.rs", b"value\n")
        helper = self.file("helper.rs", b"helper\n")
        self.env["GOOSELIX_TEST_SAVE"] = str(self.root)
        self.env["GOOSELIX_LSP"] = str(Path(__file__).with_name("save.py").resolve())
        self.start(save.name, helper.name)
        self.expect(b"SAVEREADY")
        self.send(b":w " + flags + b"\r")
        self.expect(b"SAVEDMAIN")
        self.assertEqual(save.read_text(), expected)
        if "SAVE_APPLY" in self.env:
            self.assertFalse(helper.exists())
            helper = self.root / "renamed helper.rs"
        self.assertEqual(helper.read_text(), "helper\n")
        if actions:
            self.send(b":wa --no-format --no-code-actions\r")
            self.expect(b"SAVEDHELPER")
            self.assertEqual(helper.read_text(), "updated\n" if "SAVE_APPLY" in self.env else "fixedhelper\n")
        self.send(b":qa\r")
        self.finish()
        log = (self.root / "save.log").read_text()
        self.assertNotIn("Traceback", log)
        self.assertEqual(log.count("textDocument/codeAction"), 2 if actions else 0, log)
        self.assertEqual(log.count("codeAction/resolve"), 1 if actions else 0, log)
        self.assertEqual(log.count("textDocument/formatting"), int(formatting), log)

    def test_format_after_code_actions(self):
        self.save_case(b"", "ORDERED\n", True, True)

    def test_apply_during_save(self):
        self.env["SAVE_APPLY"] = "1"
        self.save_case(b"", "ORDERED\n", True, True)
        self.assertIn("reply:on-save", (self.root / "save.log").read_text())

    def test_save_without_formatting(self):
        self.save_case(b"--no-format", "ordered\n", True, False)

    def test_save_without_code_actions(self):
        self.save_case(b"--no-code-actions", "VALUE\n", False, True)

    def rename_action(self, via_request=False, open_other=True, reject=False):
        self.env["RENAME_HELPER"] = "1"
        if via_request:
            self.env["APPLY_REQUEST"] = "1"
        new = self.root / "renamed helper.rs"
        if reject:
            self.env["REJECT_RENAME"] = "1"
            new.write_text("existing\n")
        if open_other:
            self.start(self.source.name, self.other.name)
        else:
            self.start(self.source.name)
        self.expect(b"Peer ready")
        self.send(b" a")
        self.expect(b"Code actions")
        self.send(b"\r")
        try:
            self.expect(b"APPLIED" if via_request else b"AFTERRENAME")
        except AssertionError as error:
            self.fail(f"{error}\n{(self.root / 'peer.log').read_text()}")
        if reject:
            self.assertEqual(self.other.read_text(), "pr();\n")
            self.assertEqual(new.read_text(), "existing\n")
            self.send(b":qa\r")
            self.finish()
            self.transcript("reply:rename/helper")
            self.assertNotIn("didRenameFiles", (self.root / "peer.log").read_text())
            return
        self.assertFalse(self.other.exists())
        self.assertEqual(new.read_text(), "pr();\n")
        self.assertEqual(self.source.read_text(), "pr\n")
        self.send(b":wa --no-code-actions --no-format\r")
        self.expect(b"SAVEDOTHER")
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(new.read_text(), "helper();\n")
        self.assertEqual(self.source.read_text(), "helper\n")
        self.transcript("codeAction", "didRenameFiles", "didOpen renamed%20helper.rs",
                        "workspace/executeCommand", "didSave renamed%20helper.rs")
        log = (self.root / "peer.log").read_text()
        if open_other:
            self.assertLess(log.index("didClose more%20text.rs"), log.index("didOpen renamed%20helper.rs"), log)
        if via_request:
            self.assertIn("reply:rename/helper", log)
        else:
            self.assertLess(log.index("didOpen renamed%20helper.rs"), log.index("workspace/executeCommand"), log)

    def test_rename_action(self):
        self.rename_action()

    def test_rename_action_unopened(self):
        self.rename_action(open_other=False)

    def test_server_apply_edit(self):
        self.rename_action(via_request=True)

    def test_rejected_server_edit(self):
        self.rename_action(via_request=True, reject=True)

    def file_resources(self, overwrite=False, reject=False):
        self.env["FILE_RESOURCES"] = "1"
        target = self.root / "modules/new file.rs"
        if overwrite:
            self.env["OVERWRITE"] = "1"
            self.file("modules/new file.rs", b"preexisting\n")
        if reject:
            self.env["REJECT_RESOURCES"] = "1"
        self.start(self.source.name, self.other.name)
        self.expect(b"Peer ready")
        self.send(b" a")
        self.expect(b"Code actions")
        self.send(b"\r")
        self.expect(b"APPLIED")
        if reject:
            self.assertFalse(target.exists())
            self.assertEqual(self.other.read_text(), "pr();\n")
            self.send(b":qa\r")
            self.finish()
            self.transcript("reply:rename/helper")
            return
        self.assertFalse(self.other.exists())
        self.assertEqual(target.read_bytes(), b"")
        self.send(b":wa --no-code-actions --no-format\r")
        self.expect(b"SAVEDOTHER")
        self.assertEqual(target.read_text(), "generated\n")
        self.send(b":bn\r")
        self.expect(b"more text.rs")
        self.send(b":qa\r")
        self.finish()
        self.assertFalse(self.other.exists())
        self.transcript("didCreateFiles", "didDeleteFiles", "didOpen new%20file.rs",
                        "didSave new%20file.rs")
        log = (self.root / "peer.log").read_text()
        self.assertLess(log.index("didSave new%20file.rs"), log.index("didClose more%20text.rs"), log)
        self.assertEqual(self.source.read_text(), "pr\n")

    def test_delete_active(self):
        self.env["DELETE_ACTIVE"] = "1"
        self.begin()
        self.send(b"A(saved)\x1b[27u")
        self.expect(b"saved")
        self.send(b" a")
        self.expect(b"Code actions")
        self.send(b"\r")
        self.expect(b"APPLIED")
        self.assertFalse(self.source.exists())
        self.send(b":w\r")
        self.expect(b"RESTORED")
        self.send(b":q\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "pr(saved)\n")
        self.transcript("didDeleteFiles", "didCreateFiles", "didSave main.rs")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("didOpen main.rs"), 1, log)
        self.assertLess(log.index("didDeleteFiles"), log.index("didCreateFiles"), log)
        self.assertLess(log.index("didSave main.rs"), log.index("didClose main.rs"), log)

    def test_create_and_delete(self):
        self.file_resources()

    def test_create_overwrite(self):
        self.file_resources(overwrite=True)

    def test_rejected_resource(self):
        self.file_resources(reject=True)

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
