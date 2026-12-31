"""Black-box service checks against the actual editor and its terminal loop."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import terminal
from save import LANGUAGES
from cli import Sandbox


class Motions(Sandbox):
    def git(self, *args):
        subprocess.run(["git", "-c", "user.email=hx@example.invalid", "-c", "user.name=Tests",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                        "-c", "maintenance.auto=false", *args],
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
        for name in ("diffg", "diffget", "reset-diff-change"):
            keys = ":" + name + "<ret>"
            for paths, reason in (([path.name], "There are no changes under any selection"),
                                  ([], "Diff is not available in the current buffer")):
                state = self.snapshot(keys, *paths)
                self.assertTrue(state["error"], (name, paths))
                self.assertEqual(state["status"], "'reset-diff-change': " + reason, (name, paths))
        self.assertEqual(path.read_text(), current)

    def test_repeat_change_motion(self):
        self.git("init", "--initial-branch=main")
        source = "".join(f"{i}\nx\n" for i in range(7))
        path = self.file("changes.txt", source.encode())
        self.git("add", ".")
        self.git("commit", "-m", "Original")
        path.write_text(source.replace("x", "z"))
        for keys, expected in (
            ("2]g<A-.>", [14, 16]),          # Repeat the original count.
            ("2]g2<A-.>", [22, 24]),
            ("2]g2<A-.><C-o>", [14, 16]),   # Each step pushed its own jump.
            ("ge2[g2<A-.>", [4, 2]),
            ("jmig2j<A-.>", [6, 8]),         # The change text object repeats too.
            ("jmag2j<A-.>", [6, 8]),
            ("]g1000000000<A-.>", [26, 28]),
        ):
            self.assertEqual(self.snapshot(keys, path.name)["selections"], [expected], keys)
        self.assertEqual(path.read_text(), source.replace("x", "z"))

    def test_changed_files(self):
        self.git("init", "--initial-branch=main")
        original = self.file("original.txt", b"first\n")
        self.git("add", ".")
        self.git("commit", "-m", "Original")
        other = self.file("other.txt", b"second\n")
        result = self.snapshot("<space>gother<ret>", original.name)
        self.assertEqual(result["text"], other.read_text(), result)

    def test_git_columns(self):
        self.git("init", "--initial-branch=main")
        original = self.file("original.txt", b"first\n")
        self.git("add", ".")
        self.git("commit", "-m", "Original")
        self.git("mv", "original.txt", "moved.txt")
        moved = self.root / "moved.txt"
        moved.write_text("modified text\n")
        added = self.file("added.txt", b"staged\n")
        self.git("add", added.name)
        fresh = self.file("fresh.txt", b"untracked\n")
        for query, file in (("%staged added", added), ("%unstaged mod", moved),
                            ("original %staged renamed", moved), ("%unstaged untracked", fresh)):
            result = self.snapshot(f"<space>g{query}<ret>", moved.name)
            self.assertEqual(result["text"], file.read_text(), (query, result))

    def test_many_git_changes(self):
        # Alternating unique anchors otherwise rescan every suffix. Reset
        # and undo must each apply all 30,000 disjoint edits as one command.
        self.git("init", "--initial-branch=main")
        rows = [f"{i:07d}\n" for i in range(60000)]
        baseline = "".join(rows)
        path = self.file("many.txt", baseline.encode())
        self.git("add", path.name)
        self.git("commit", "-m", "Original")
        for i in range(0, len(rows), 2):
            rows[i] = "X" + rows[i][1:]
        changed = "".join(rows)
        path.write_text(changed)
        reset = self.snapshot("%:diffg<ret>", path.name)
        self.assertEqual(reset["status"], "Reset 30000 changes")
        self.assertEqual(reset["text"], baseline)
        self.assertEqual(self.snapshot("%:diffg<ret>u", path.name)["text"], changed)
        self.assertEqual(path.read_text(), changed)

    def test_git_rows_with_carriage_returns(self):
        # Standalone CR advances LSP positions but remains part of a Git line.
        self.git("init", "--initial-branch=main")
        original = "one\rtwo\r\nthree\r\nfour"
        path = self.file("mixed.txt", original.encode())
        self.git("add", path.name)
        self.git("commit", "-m", "Original")
        path.write_bytes(b"one\rtwo\r\nchanged\r\nfour")
        self.assertEqual(self.snapshot("]g", path.name)["selections"], [[9, 18]])
        self.assertEqual(self.snapshot("]g:diffg<ret>", path.name)["text"], original)

    def test_git_preferred_encoding(self):
        self.git("init", "--initial-branch=main")
        self.file(".editorconfig", b"root = true\n[*.txt]\ncharset = latin1\n")
        # The baseline also happens to be valid UTF-8. Decode it with the
        # document's explicit encoding before expanding the diff hunk.
        baseline = b"head\n\xc3\xa9\n"
        path = self.file("latin.txt", baseline)
        self.git("add", ".")
        self.git("commit", "-m", "Original")
        path.write_bytes(b"head\nNEW\n")
        result = self.snapshot("]g:diffg<ret>:w<ret>", path.name)
        self.assertEqual(result["text"], baseline.decode("cp1252"))
        self.assertEqual(path.read_bytes(), baseline)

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
        result = self.snapshot("A<C-x><C-n><ret><esc>", path.name, other.name)
        self.assertEqual(result["text"], "sharedword\n")
        self.file("config/helix/languages.toml", b"[[language]]\nname='rust'\n"
                  b"word-completion.enable=false\npath-completion=false\n")
        rust = self.file("example.rs", b"shar\n")
        # A server that never finishes starting must not hold up the answer.
        server = self.file("bin/rust-analyzer", b"#!/bin/sh\nexec sleep 10\n")
        server.chmod(0o755)
        for path in (self.env["PATH"], f"{server.parent}:{self.env['PATH']}"):
            self.env["PATH"] = path
            result = self.snapshot("A<C-x>", rust.name, other.name)
            self.assertEqual(result["status"], "No completions available")
        self.file("config/helix/languages.toml", b"[[language]]\nname='rust'\n")
        result = self.snapshot("A<C-x><C-n><ret><esc>", rust.name, other.name)
        self.assertEqual(result["text"], "sharedword\n")

    def test_local_completion(self):
        path = self.file("file.txt", b"prefix\npr\n")
        result = self.snapshot("jA<C-x><C-n><ret><esc>", path.name)
        self.assertEqual(result["text"], "prefix\nprefix\n")
        self.file("blueberry.cfg")
        result = self.snapshot("i./blue<C-x><C-n><ret><esc>", path.name)
        self.assertEqual(result["text"], "./blueberry.cfgprefix\npr\n")


    def test_local_refilter(self):
        path = self.file("word.txt", b"work\nwater\nw\n")
        keys = "2jA<C-x>a<C-n><ret><esc>"
        self.assertEqual(self.snapshot(keys, path.name)["text"], "work\nwater\nwater\n")

    def test_completion_ctrl_y(self):
        path = self.file("word.txt", b"prefix\npr\n")
        self.assertEqual(self.snapshot("jA<C-x><C-n><C-y><esc>", path.name)["text"], "prefix\nprefixy\n")

    def test_multicursor_word_completion(self):
        path = self.file("word.txt", b"xpr\npr\nprefix\n")
        keys = "%s^x?pr$<ret>)A<C-x><C-n><ret><esc>"
        self.assertEqual(self.snapshot(keys, path.name)["text"], "prefix\n" * 3)
        self.assertEqual(self.snapshot(keys + "u", path.name)["text"], path.read_text())

    def test_multicursor_path_completion(self):
        path = self.file("paths.txt", b"plain\nother/ba\n./f\n./fo\n")
        self.file("other/bar")
        self.file("foo")
        keys = "%s.+<ret>(A<C-x><C-n><ret><esc>"
        self.assertEqual(self.snapshot(keys, path.name)["text"], "plain\nother/ba\n./foo\n./foo\n")
        self.assertEqual(self.snapshot(keys + "u", path.name)["text"], path.read_text())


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

    def test_git_split_reload(self):
        self.env["GOOSELIX_LSP"] = ""
        self.file("config/helix/config.toml", b'[editor.statusline]\n'
                  b'left=["file-name","version-control"]\nright=[]\n')
        other = self.file("two.rs", b"second baseline\n")
        Motions.git(self, "init", "--initial-branch=before")
        Motions.git(self, "add", self.source.name, other.name)
        Motions.git(self, "commit", "-m", "Original")
        self.source.write_text("first modified\n")
        other.write_text("second modified\n")
        self.start("--vsplit", self.source.name, other.name)

        def wait_screen(branch, markers):
            until = time.monotonic() + 5
            while True:
                top = "".join(self.frames.rows.get(0, []))
                status = "".join(self.frames.rows.get(22, []))
                if (f"main.rs {branch}" in status and f"two.rs {branch}" in status
                        and top.count("▍") == markers):
                    return top
                self.read(until - time.monotonic())

        wait_screen("before", 2)
        # Both texts are identical to the open buffers after this commit.
        # A reload must still refresh each file's baseline and branch.
        Motions.git(self, "switch", "--quiet", "-c", "after")
        Motions.git(self, "commit", "-am", "New baseline")
        self.send(b":reload-all\r")
        wait_screen("after", 0)
        # Edit a pane and switch focus before the asynchronous diff runs.
        self.send(b"Aediting\x1b[27u\x17w")
        line = wait_screen("after", 1)
        self.assertIn("▍second modifiedediting", line)
        self.send(b":qa!\r")
        self.finish()
        self.assertEqual(other.read_text(), "second modified\n")

    def test_git_external_write(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=external")
        Motions.git(self, "add", self.source.name)
        Motions.git(self, "commit", "-m", "Initial")
        self.start(self.source.name)
        self.send(b"Aunsaved\x1b[27u")
        self.expect("▍".encode())
        self.source.write_text("changed outside\n")
        self.send(b":diffget\r")
        self.expect(b"Reset 1 change")
        # Reset uses the committed file. It never writes over the externally
        # modified worktree. Explicit reload fetches the new file contents.
        self.assertEqual(self.source.read_text(), "changed outside\n")
        self.send(b":reload\r")
        until = time.monotonic() + 5
        while "▍changed outside" not in "".join(self.frames.rows.get(0, [])):
            self.read(until - time.monotonic())
        self.send(b":diffget\r")
        self.expect(b"Reset 1 change")
        self.send(b":qa!\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "changed outside\n")

    def test_background_git_hunks(self):
        # The result exceeds one worker socket's buffer. Wait for the
        # complete gutter publication, then edit while another revision is
        # pending and request a synchronous hunk jump.
        self.env["GOOSELIX_LSP"] = ""
        self.file("config/helix/config.toml", b"[editor]\nauto-completion = false\n")
        original = "header\n" + "".join(f"BASE{i:05}\nkeep{i:05}\n" for i in range(24000))
        path = self.file("large.txt", original.encode())
        Motions.git(self, "init", "--initial-branch=large")
        Motions.git(self, "add", path.name)
        Motions.git(self, "commit", "-m", "Original")
        path.write_text(original.replace("BASE", "EDIT"))
        self.start(path.name)
        self.expect("▍EDIT00000".encode())
        self.send(b"]g:diffget\r")
        self.expect(b"Reset 1 change")
        self.send(b"ggAtyping\x1b[27u")
        self.expect(b"headertyping")
        self.send(b"]g:diffget\r")
        self.expect(b"Reset 1 change")
        self.send(b":wq\r")
        self.finish()
        expected = "headertyping\nBASE00000\nkeep00000\nBASE00001\nkeep00001\nEDIT00002\n"
        self.assertTrue(path.read_text().startswith(expected))

    def slow_filter(self, operation="smudge"):
        # The scan waits for a filter command from the user's own
        # configuration. The command records its process and its child's.
        program = self.file("bin/slow", b"""#!/bin/sh
sleep 30 & echo $$ $! > "$ROOT/.git/waiting.new"
mv "$ROOT/.git/waiting.new" "$ROOT/.git/waiting"
i=0
while [ ! -f "$ROOT/.git/proceed" ] && [ "$i" -lt 400 ]; do
    sleep 0.02
    i=$((i+1))
done
kill $!
cat
""")
        program.chmod(0o755)
        self.file("config/git/config", f"[filter \"slow\"]\n\t{operation} = {program}\n".encode())
        self.file(".git/info/attributes", b"*.rs filter=slow\n")
        self.env.update(ROOT=str(self.root), XDG_CONFIG_HOME=str(self.root / "config"), GOOSELIX_LSP="")

    def test_background_git(self):
        Motions.git(self, "init", "--initial-branch=background")
        Motions.git(self, "add", "main.rs")
        Motions.git(self, "commit", "-m", "Initial")
        self.slow_filter()
        self.start(self.source.name)
        self.send(b"Atyping\x1b[27u")
        self.expect(b"typing")
        gate = self.root / ".git/waiting"
        until = time.monotonic() + 1
        while not gate.exists() and time.monotonic() < until:
            time.sleep(0.01)
        self.assertTrue(gate.is_file())
        self.file(".git/proceed")
        self.expect("▍".encode())
        self.send(b" g")
        self.expect(b"unstaged")
        self.send(b"more")
        self.expect(b"more text.rs")
        self.send(b"\r")
        self.expect(b"more text.rs")
        self.send(b":qa!\r")
        self.finish()

    def test_cancel_checkout(self):
        Motions.git(self, "init", "--initial-branch=main")
        Motions.git(self, "add", "main.rs")
        Motions.git(self, "commit", "-m", "Initial")
        self.slow_filter()
        self.start(self.source.name)
        until = time.monotonic() + 5
        processes = self.filter_processes(until)
        self.send(b":qa!\r")
        self.finish()
        self.expect_exit(processes, until)

    def filter_processes(self, until):
        gate = self.root / ".git/waiting"
        while not gate.exists() and time.monotonic() < until:
            time.sleep(0.01)
        processes = gate.read_text().split()
        self.assertEqual(len(processes), 2)
        return processes

    def expect_exit(self, processes, until):
        while any(Path("/proc", pid).exists() for pid in processes) and time.monotonic() < until:
            time.sleep(0.01)
        self.assertFalse([pid for pid in processes if Path("/proc", pid).exists()])

    def test_cancel_git_picker(self):
        Motions.git(self, "init", "--initial-branch=cancel")
        Motions.git(self, "add", "main.rs")
        Motions.git(self, "commit", "-m", "Initial")
        self.slow_filter("clean")
        self.file("config/helix/config.toml", b"[editor.workspace-trust]\nlevel = 'insecure'\n")
        # The size stays the same, so the filter has to decide.
        self.source.write_text("qr\n")
        os.utime(self.source, ns=(1600000000000000000,) * 2)
        self.start(self.source.name)
        self.send(b" g")
        self.expect(b"unstaged")
        until = time.monotonic() + 5
        processes = self.filter_processes(until)
        self.send(b"part\x1b[27uAediting\x1b[27u")
        self.expect(b"editing")
        # Closing the picker stops the filter and the processes it started.
        self.expect_exit(processes, until)
        self.file(".git/proceed")
        # A stale scan cannot reopen the picker over subsequent input.
        self.send(b"A buffer\x1b[27u:q!\r")
        self.finish()

    def test_git_bad_submodule_policy(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=main")
        Motions.git(self, "init", "--initial-branch=main", "dep")
        self.file("dep/data", b"before")
        Motions.git(self, "-C", "dep", "add", "data")
        Motions.git(self, "-C", "dep", "commit", "-m", "Nested")
        self.file(".gitmodules", b'[submodule "lib"]\n path = dep\n url = ./dep\n')
        self.file("old", b"still available\n")
        Motions.git(self, "add", "--no-warn-embedded-repo", self.source.name, "dep", ".gitmodules", "old")
        Motions.git(self, "commit", "-m", "Original")
        Motions.git(self, "mv", "old", "new")
        self.file("dep/data", b"changed")
        Motions.git(self, "config", "submodule.lib.ignore", "Everything")
        message = "Could not determine status for submodule at 'dep'"
        state = self.snapshot("<space>g", self.source.name)
        self.assertEqual(state["status"], message, state)
        self.assertTrue(state["error"])
        self.start(self.source.name)
        self.send(b" g")
        self.expect(message.encode())
        self.send(b"%staged renamed\r")
        self.expect(b"still available")
        Motions.git(self, "config", "submodule.lib.ignore", "none")
        self.send(b" g")
        self.expect(b"modified")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()

    def test_git_broken_declarations(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=main")
        Motions.git(self, "add", self.source.name)
        Motions.git(self, "commit", "-m", "Original")
        self.file("staged.txt", b"still available\n")
        Motions.git(self, "add", "staged.txt")
        self.file(".gitmodules", b"# hi\n[submodule oops\n!!!!\n")
        message = "no diff provider returns success"
        state = self.snapshot("<space>g", self.source.name)
        self.assertEqual(state["status"], message, state)
        self.assertTrue(state["error"])
        self.start(self.source.name)
        self.send(b" g")
        self.expect(message.encode())
        self.send(b"\x1b[27u")
        self.file(".gitmodules", b"# hi\n")
        self.send(b" g")
        self.expect(b"staged.txt")
        self.send(b"%staged added\r")
        self.expect(b"still available")
        self.send(b":qa!\r")
        self.finish()

    def test_git_display_settings(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=main")
        path = self.file("tracked.txt", b"original\n")
        Motions.git(self, "add", self.source.name, path.name)
        Motions.git(self, "commit", "-m", "Original")
        path.write_bytes(b"changed contents\n")
        config = self.root / ".git/config"
        saved = config.read_bytes()
        config.write_bytes(saved + b"[diff]\n\trenameLimit = bad\n")
        self.start(self.source.name)
        for text in (saved, None):
            self.send(b" g")
            self.expect(b"tracked.txt")
            self.send(b"%unstaged modified\r")
            self.expect(b"changed contents")
            self.send(b":bc\r")
            if text:
                config.write_bytes(text)
        self.send(b":qa!\r")
        self.finish()

    def test_git_without_command(self):
        # Every feature that needs the repository works without Git.
        used = self.root / ".git/used"
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=native")
        self.source.write_bytes(b"one\ntwo\nthree\n")
        path = self.file("tracked.txt", b"original\n")
        Motions.git(self, "add", self.source.name, path.name)
        Motions.git(self, "commit", "-m", "Original")
        Motions.git(self, "clone", "-q", ".", "nested")
        Motions.git(self, "-c", "advice.addEmbeddedRepo=false", "add", "nested")
        self.file(".gitmodules", b"[submodule \"nested\"]\n\tpath = nested\n\turl = .\n")
        self.file("nested/tracked.txt", b"changed\n")
        path.rename(self.root / "moved.txt")
        self.source.write_bytes(b"one\nedited\nthree\n")
        program = self.file(".git/bin/git", f"#!/bin/sh\necho \"$@\" >> {used}\n".encode())
        program.chmod(0o755)
        self.env["PATH"] = f"{program.parent}:{self.env['PATH']}"
        self.file("config/helix/config.toml", b"[editor.statusline]\nright = [\"version-control\"]\n")
        self.start(self.source.name)
        self.expect(b"native")
        self.send(b"]g:diffget\r")
        self.expect(b"Reset 1 change")
        self.send(b":w\r")
        self.expect(b"written")
        self.assertEqual(self.source.read_bytes(), b"one\ntwo\nthree\n")
        self.send(b" g")
        self.expect(b"nested")
        self.send(b"%unstaged renamed\r")
        self.expect(b"original")
        self.assertFalse(used.exists())
        self.send(b":run-shell-command git found\r")
        self.expect(b"Command")
        self.assertEqual(used.read_bytes(), b"found\n")
        self.send(b":qa!\r")
        self.finish()

    def test_git_missing_repository(self):
        state = self.snapshot("<space>g", self.source.name)
        self.assertEqual(state["status"], "no diff provider returns success", state)
        self.assertTrue(state["error"])

    def test_git_encoding_diagnostic(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=conversion")
        self.file(".gitattributes", b"invalid working-tree-encoding=UTF-16LE\n")
        Motions.git(self, "add", self.source.name, ".gitattributes")
        Motions.git(self, "commit", "-m", "Original")
        path = self.file("staged.txt", b"still available\n")
        Motions.git(self, "add", path.name)
        self.file("invalid", b"odd")
        message = "The input was malformed and could not be decoded as 'UTF-16LE'"
        state = self.snapshot("<space>g", self.source.name)
        self.assertEqual(state["status"], message, state)
        self.assertTrue(state["error"])
        self.start(self.source.name)
        self.send(b" g")
        self.expect(message.encode())
        self.send(b"%staged added\r")
        self.expect(b"still available")
        (self.root / "invalid").write_bytes(b"f\x00i\x00x\x00")
        self.send(b" g")
        self.expect(b"invalid")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()

    def test_git_tracked_encoding_diagnostic(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=conversion")
        path = self.file("invalid.enc", b"xyz")
        Motions.git(self, "add", self.source.name, path.name)
        Motions.git(self, "commit", "-m", "Original")
        self.file("staged.txt", b"still available\n")
        Motions.git(self, "add", "staged.txt")
        (self.root / ".git/info/attributes").write_bytes(b"*.enc working-tree-encoding=UTF-16LE\n")
        path.write_bytes(b"odd")
        os.utime(path, ns=(1600000000000000000,) * 2)
        message = "IO error while writing blob or reading file metadata or changing filetype"
        state = self.snapshot("<space>g", self.source.name)
        self.assertEqual(state["status"], message, state)
        self.assertTrue(state["error"])
        self.start(self.source.name)
        self.send(b" g")
        self.expect(message.encode())
        self.send(b"%staged added\r")
        self.expect(b"still available")
        path.write_bytes(b"f\x00i\x00x\x00")
        self.send(b" g")
        self.expect(b"invalid.enc")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()

    def test_git_fatal_encoding_keeps_staged_rename(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=conversion")
        bad = self.file("z.enc", b"xyz")
        self.file("original", b"renamed file contents\n")
        Motions.git(self, "add", self.source.name, bad.name, "original")
        Motions.git(self, "commit", "-m", "Original")
        Motions.git(self, "mv", "original", "moved")
        (self.root / ".git/info/attributes").write_bytes(b"*.enc working-tree-encoding\n")
        bad.write_bytes(b"err")
        os.utime(bad, ns=(1600000000000000000,) * 2)
        self.start(self.source.name)
        self.send(b" g")
        self.expect(b"IO error while writing blob or reading file metadata or changing filetype")
        self.send(b"%staged renamed")
        self.expect(b"original -> moved")
        self.send(b"\r")
        self.expect(b"renamed file contents")
        self.send(b":qa!\r")
        self.finish()

    def test_git_rename_chain(self):
        self.env["GOOSELIX_LSP"] = ""
        Motions.git(self, "init", "--initial-branch=moves")
        first = self.file("a", b"double rename\n")
        self.file(".gitattributes", b"c text eol=lf\n")
        Motions.git(self, "add", self.source.name, first.name, ".gitattributes")
        Motions.git(self, "commit", "-m", "Original")
        Motions.git(self, "mv", first.name, "b")
        (self.root / "b").rename(self.root / "c")
        # Worktree bytes differ from the index until Git's text conversion.
        self.file("c", b"double rename\r\n")
        self.start(self.source.name)
        self.send(b" g")
        self.expect(b"unstaged")
        self.send(b"%staged renamed %unstaged renamed")
        self.expect(b"a -> b -> c")
        self.send(b"\r")
        self.expect(b"double rename")
        self.send(b":qa!\r")
        self.finish()

    def test_debug_template(self):
        target = self.file("💡 test.rs", "💡 pr\npr\n".encode())
        (self.root / ".git").mkdir()
        self.env.update(GOOSELIX_LSP="", GOOSELIX_TEST_REPOSITORY=str(self.root),
                        GOOSELIX_DAP=str(Path(__file__).with_name("debug_adapter.py").resolve()))
        self.start(target.name)
        self.send(b" Gl")
        self.expect(b"binary")
        self.send(b"\r")
        self.expect(b"binary:")
        self.send(target.name.encode() + b"\r")
        self.expect("▶".encode())
        self.send(b" Gsf")
        self.expect(b"inner")
        self.send(b"\x1b[27u Gt")
        self.expect(b"Terminating debug session")
        deadline = time.monotonic() + 2
        while "disconnect" not in (self.root / ".git/dap.log").read_text() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.send(b"\x1b[27u:q\r")
        self.finish()
        log = (self.root / ".git/dap.log").read_text()
        self.assertNotIn("Traceback", log)
        self.assertIn("launch", log)
        self.assertIn("stackTrace", log)
        self.assertTrue(log.endswith("disconnect\n"), log)

    def test_typed_debug_arguments(self):
        self.typed_debug_arguments(False)

    def test_linked_debug_arguments(self):
        self.typed_debug_arguments(True)

    def typed_debug_arguments(self, linked):
        target = self.file("💡 test.rs", "💡 pr\npr\n".encode())
        (self.root / ".git").mkdir()
        self.env.update(GOOSELIX_LSP="", GOOSELIX_TEST_REPOSITORY=str(self.root),
                        GOOSELIX_DAP=str(Path(__file__).with_name("debug_adapter.py").resolve()))
        self.start(target.name)
        if linked:
            folder = self.root / "folder"
            folder.mkdir()
            (folder / "binary link").symlink_to(target)
            (folder / "sub").mkdir()
            (self.root / "alias").symlink_to(folder / "sub")
            target = "alias/../binary link"
        self.send(f":debug-start binary '{target}'\r".encode())
        self.expect("▶".encode())
        self.send(b" Gt")
        self.expect(b"Terminating debug session")
        self.send(b"\x1b[27u:q\r")
        self.finish()
        log = (self.root / ".git/dap.log").read_text()
        self.assertIn("launch", log)
        self.assertNotIn("Traceback", log)

    def annotation_server(self, two=False, enabled=True):
        self.env.pop("GOOSELIX_LSP", None)
        self.source.write_text("a #112233\n")
        self.other.write_text("b #445566\n")
        servers = ["primary", "secondary"] if two else ["primary"]
        program = Path(__file__).with_name("annotations.py").resolve()
        definitions = "".join(f"""
[language-server.{provider}]
command = "{sys.executable}"
args = ["-B", "{program}", "{provider}"]
""" for provider in servers)
        config = f'[[language]]\nname = "rust"\nlanguage-servers = {servers}\n{definitions}'
        self.file("config/helix/languages.toml", config.encode())
        value = "true" if enabled else "false"
        self.file("config/helix/config.toml", f"""[editor.lsp]
display-inlay-hints = {value}
display-color-swatches = {value}
display-color-values = {value}
""".encode())

    def wait_row(self, *tokens, row=0):
        deadline = time.monotonic() + 4
        while True:
            text = "".join(self.frames.rows.get(row, []))
            if all(token in text for token in tokens):
                return text
            self.read(deadline - time.monotonic())

    def split_completion_offsets(self, encoding, column):
        self.annotation_server(enabled=False)
        self.source.write_text("💡 pr 💡 pr\npr tail\n")
        self.env["CURSOR_OFFSETS"] = encoding
        self.start(self.source.name)
        self.expect(b"OFFSETSREADY")
        # Use the second of three cursors as primary. The filter grows
        # at every cursor while the menu retains the server's old range.
        self.send(b"\x17v%spr\r)a\x18")
        self.expect(b"printer")
        self.send(b"i")
        self.wait_row("pri")
        self.send(b"\x0e\r\x1b[27u\x17w:wqa!\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "prefix 💡 printed 💡 printed\nprinted tail\n")
        log = (self.root / "primary.log").read_text()
        self.assertEqual(log.splitlines(), [f"completion 0 {column}"])

    def test_split_completion_utf8(self):
        self.split_completion_offsets("utf-8", 15)

    def test_split_completion_utf16(self):
        self.split_completion_offsets("utf-16", 11)

    def test_split_completion_utf32(self):
        self.split_completion_offsets("utf-32", 9)

    def test_split_document_highlights(self):
        self.annotation_server(enabled=False)
        self.source.write_text("alpha   beta    gamma\n" * 12)
        self.env["COLORTERM"] = "truecolor"
        self.file("config/helix/themes/scopes.toml",
                  b'inherits="default"\n"ui.highlight"={bg="#e3134a",fg="#32b44c"}\n')
        self.file("config/helix/config.toml",
                  b'theme="scopes"\n[editor]\ngutters=[]\n[editor.lsp]\n'
                  b'auto-document-highlight=true\ndisplay-color-swatches=false\ndisplay-color-values=false\n')
        self.start(self.source.name)
        self.expect(b"227;19;74mbeta")
        self.send(b"\x17v")
        self.expect(b"227;19;74mbeta")
        self.send(b"10l")
        self.expect(b"227;19;74mlpha")
        # Switching focus restores the other pane's ranges immediately.
        # Neither cursor moved, so neither view needs another round trip.
        self.send(b"\x17w")
        self.expect(b"227;19;74mbeta")
        self.send(b"\x17w")
        self.expect(b"227;19;74mlpha")
        self.send(b":qa!\r")
        self.finish()
        log = (self.root / "primary.log").read_text()
        self.assertEqual(log.count("highlight main.rs 0 0"), 2, log)
        self.assertEqual(log.count("highlight main.rs 0 10"), 1, log)

    def test_split_annotations(self):
        self.annotation_server(two=True)
        self.start("--vsplit", self.source.name, self.other.name)
        self.wait_row("T:MAIN a ■■  #112233", "T:OTHER b ■■  #445566")
        # A refresh requested by the selected provider must reach both
        # visible documents, even while focus is changing.
        self.send(b" k")
        self.wait_row("T:MAIN2 a", "T:OTHER2 b")
        self.send(b"\x17w")
        self.wait_row("T:MAIN2 a ■■  #112233", "T:OTHER2 b ■■  #445566")
        self.send(b":qa!\r")
        self.finish()
        for provider in ("primary", "secondary"):
            log = (self.root / (provider + ".log")).read_text()
            self.assertNotIn("Traceback", log)
            for name in (self.source.name, self.other.name):
                self.assertEqual(log.count("color " + name), 1, log)
                if provider == "primary":
                    self.assertGreaterEqual(log.count("hint " + name), 2, log)

    def test_inlay_idle_timeout(self):
        self.annotation_server()
        config = self.root / "config/helix/config.toml"
        config.write_text("[editor]\nidle-timeout = 500\n" + config.read_text())
        self.source.write_text("".join(f"row-{i} #112233\n" for i in range(120)))
        self.start(self.source.name)
        self.wait_row("T:MAIN row-0 ■ #112233")
        # A quick round trip must not send a request for the transient
        # viewport or discard the first page's still-useful labels.
        self.send(b"ge")
        self.expect(b"row-119")
        self.send(b"gg")
        self.wait_row("T:MAIN row-0 ■ #112233")
        start = time.monotonic()
        self.send(b"ge")
        self.expect(b"WAITINGVIEW")
        self.assertGreaterEqual(time.monotonic() - start, 0.4)
        self.send(b":qa!\r")
        self.finish()
        log = (self.root / "primary.log").read_text()
        self.assertNotIn("Traceback", log)
        self.assertEqual(log.count("hint main.rs"), 2, log)

    def test_inlay_scroll(self):
        self.annotation_server()
        self.source.write_text("".join(f"row-{i} #112233\n" for i in range(120)))
        self.start(self.source.name)
        self.wait_row("T:MAIN row-0 ■ #112233")
        self.send(b"ge")
        self.expect(b"WAITINGVIEW")
        # Returning to the original cached region cancels the distant
        # request without querying the first page again.
        self.send(b"gg")
        self.expect(b"CANCELEDVIEW")
        self.wait_row("T:MAIN row-0 ■ #112233")
        self.file("respond")
        self.send(b"ge")
        self.expect(b"T:MAIN row-119")
        self.send(b":qa!\r")
        self.finish()
        log = (self.root / "primary.log").read_text()
        self.assertNotIn("Traceback", log)
        self.assertEqual(log.count("hint main.rs 0 "), 1, log)
        self.assertIn("cancel", log)
        self.assertEqual(log.count("hint main.rs"), 3, log)
        self.assertEqual(log.count("color"), 1, log)

    def test_annotation_options(self):
        self.annotation_server(enabled=False)
        self.start(self.source.name)
        self.send(b" k")
        self.expect(b"No")
        log = self.root / "primary.log"
        self.assertNotIn("color", log.read_text())
        self.assertNotIn("hint", log.read_text())
        self.send(b":set-option lsp.display-color-swatches true\r")
        self.wait_row("a ■ #112233")
        self.send(b":set-option lsp.display-inlay-hints true\r")
        self.wait_row("T:MAIN2 a ■ #112233")
        self.send(b":set-option lsp.display-color-swatches false\r")
        self.wait_row("T:MAIN2 a #112233")
        self.send(b":set-option lsp.display-inlay-hints false\r")
        self.send(b":qa!\r")
        self.finish()
        self.assertNotIn("Traceback", log.read_text())
        self.assertEqual(log.read_text().count("color"), 1)

    def test_debug_lifecycle(self):
        self.env["GOOSELIX_LSP"] = ""
        adapter = Path(__file__).with_name("lifecycle.py").resolve()
        self.file("config/helix/languages.toml", f"""[[language]]
name = "rust"
[language.debugger]
name = "fixture"
transport = "stdio"
command = "{sys.executable}"
args = ["-B", "{adapter}"]
templates = [{{ name = "binary", request = "launch", args = {{ program = "{{0}}" }} }}]
""".encode())
        self.start(self.source.name)

        def start(mode):
            self.file("next-adapter", mode.encode())
            self.send(f":debug-start binary {mode}\r".encode())
            if mode.startswith("slow"):
                self.expect(b"Starting debug adapter")
                path = self.root / f"{mode}.log"
                deadline = time.monotonic() + 2
                while (not path.exists() or "initialize" not in path.read_text()) and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertIn("initialize", path.read_text())
            elif mode == "reject":
                self.expect(b"Failed to start debug adapter")
            else:
                self.expect(f"ready-{mode}".encode())

        self.send(b":debug-start missing\r")
        self.expect(b"'debug-start': No debug config with given name")
        start("slow1")
        start("first")
        self.send(b" Gl")
        self.expect(b"Debugger is already running")
        self.send(b"\x1b[27u")
        start("reject")
        self.send(b":debug-eval a\r")
        self.expect(b"evaluated-first")
        start("slow2")
        self.send(b" Gt")
        self.expect(b"Canceled debugger startup")
        self.send(b"\x1b[27u:debug-eval b\r")
        self.expect(b"evaluated-first")
        start("second")
        self.send(b":debug-eval c\r")
        self.expect(b"evaluated-second")
        self.send(b" Gt")
        self.expect(b"Terminating debug session")
        self.send(b"\x1b[27u Gr")
        self.expect(b"Debugger is not running")
        self.send(b"\x1b[27u:q\r")
        self.finish()
        for mode in ("first", "second"):
            log = (self.root / f"{mode}.log").read_text()
            self.assertNotIn("Traceback", log)
            self.assertTrue(log.endswith("disconnect\n"), log)
        for mode in ("slow1", "slow2", "reject"):
            self.assertEqual((self.root / f"{mode}.log").read_text(), "initialize\n")

    def test_debug_variables(self):
        self.env["GOOSELIX_LSP"] = ""
        self.source.write_text("fn example() {\n    let counter = 42;\n}\n")
        adapter = Path(__file__).with_name("variables.py").resolve()
        self.file("config/helix/languages.toml", f"""[[language]]
name = "rust"
[language.debugger]
name = "fixture"
transport = "stdio"
command = "{adapter}"
templates = [{{ name = "variables", request = "launch", args = {{}} }}]
""".encode())
        self.start(self.source.name)
        self.send(b":debug-start variables\r")
        self.expect("▶".encode())
        self.send(b" Gv")
        self.expect(b"Globals")
        rendered = "\n".join("".join(row) for row in self.frames.rows.values())
        for token in ("▸ Locals", "counter: i32 = 42", "delta = 4", "▸ Globals", "label: str = hello"):
            self.assertIn(token, rendered)
        self.send(b"\x1b[27u\x1b[27u:debug-eval counter\r")
        self.expect(b"evaluated 84")
        self.send(b" Gst")
        self.expect(b"worker")
        self.send(b"%state break")
        self.expect(b"2/2")
        self.send(b"\x1b[27u\x1b[27u:q\r")
        self.finish()
        log = (self.root / "variables.log").read_text()
        self.assertIn("scopes\nvariables\nvariables\nevaluate", log)
        self.assertTrue(log.endswith("disconnect\n"))

    def dialog(self, scenario, key):
        self.env["REQUEST_DIALOG"] = scenario
        self.start(self.source.name)
        self.expect(b"Proceed")
        self.send(key)
        self.expect(b"DIALOGREPLIED")
        if scenario == "forward":
            self.send(b"forwarded\x1b[27u:wq\r")
        else:
            self.send(b":q\r")
        self.finish()
        self.transcript("reply:select")
        self.assertEqual(self.source.read_text(), "forwardedpr\n" if scenario == "forward" else "pr\n")

    def test_lsp_progress(self):
        self.env["WORK_DONE"] = "1"
        self.file("config/helix/config.toml", b'[editor.lsp]\ndisplay-progress-messages=true\n'
                  b'[editor.statusline]\nleft=["spinner","file-name"]\nright=[]\n')
        self.start(self.source.name)
        self.expect("rust:  7% Analysis ⋅ Checking workspace".encode())
        self.file("progress-report", b"")
        self.expect(b"rust: 42% Analysis")
        self.assertIn("main.rs", "".join(self.frames.rows[22]))
        self.assertTrue("".join(self.frames.rows[22]).split("main.rs")[0].strip())
        self.file("progress-end", b"")
        until = time.monotonic() + 5
        while ("Analysis" in "".join(self.frames.rows[23]) or
               "".join(self.frames.rows[22]).split("main.rs")[0].strip()):
            self.read(until - time.monotonic())
        self.send(b":q\r")
        self.finish()
        self.transcript("reply:progress")

    def test_accept_dialog(self):
        self.dialog("accept", b"\x0e\r")

    def test_cancel_dialog(self):
        self.dialog("cancel", b"\x1b[27u")

    def test_close_dialog_and_forward(self):
        self.dialog("forward", b"i")

    def test_dynamic_symbols(self):
        self.begin()
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"ta")
        self.expect(b"TargetInitial")
        self.send(b"r")
        self.expect(b"TargetFinal")
        self.send(b"\rcsymbol\x1b[27u:wqa\r")
        self.finish()
        self.transcript("workspace/symbol", "query=ta", "query=tar")
        self.assertEqual(self.source.read_text(), "pr\n")
        self.assertEqual(self.other.read_text(), "symbol();\n")

    def test_empty_workspace_symbol_query(self):
        self.begin()
        self.send(b" S")
        self.expect(b"0/0")
        time.sleep(0.15)
        self.assertNotIn("workspace/symbol", (self.root / "peer.log").read_text())
        self.send(b"ta")
        self.expect(b"TargetInitial")
        self.send(b"\x7f\x7f")
        self.expect(b"InitialSymbol")
        self.send(b"\x1b[27u:q\r")
        self.finish()
        self.transcript("query=ta\n", "query=\n")

    def test_syntax_workspace_symbols(self):
        self.env["GOOSELIX_LSP"] = ""
        self.source.write_text("fn alpha() {}\n")
        (self.root / ".git").mkdir()
        target = self.file("src/selected.rs", b"fn workspace_hit() {}\n")
        self.file(".ignore", b"ignored.rs\n")
        self.file("ignored.rs", b"fn workspace_hidden() {}\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"workspace_(hit|hidden)")
        self.expect(b"workspace_hit")
        self.send(b"\rcfn selected() {}\x1b[27u:wqa\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "fn alpha() {}\n")
        self.assertEqual(target.read_text(), "fn selected() {}\n")
        self.assertEqual((self.root / "ignored.rs").read_text(), "fn workspace_hidden() {}\n")

    def test_syntax_workspace_active_file(self):
        # Without a project marker Helix searches open documents only.
        self.env["GOOSELIX_LSP"] = ""
        self.source.write_text("fn alpha() {}\n")
        self.other.write_text("fn alphabet() {}\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"\x1b[200~alpha\x1b[201~")
        self.expect(b"1/1")
        self.send(b"\r S")
        self.expect(b"0/0")
        self.send(b"\r")
        self.expect(b"1/1")
        self.send(b"\rcfn selected() {}\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "fn selected() {}\n")
        self.assertEqual(self.other.read_text(), "fn alphabet() {}\n")

    def test_syntax_workspace_register(self):
        self.env["GOOSELIX_LSP"] = ""
        self.source.write_text("fn alpha() {}\nfn beta() {}\n")
        self.start(self.source.name)
        self.send(b'"z S')
        self.expect(b"0/0")
        self.send(b"beta %kind function")
        self.expect(b"1/1")
        self.send(b'\r"z S')
        self.expect(b"0/0")
        self.send(b"\r")
        self.expect(b"1/1")
        self.send(b"\rcfn selected() {}\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "fn alpha() {}\nfn selected() {}\n")

    def test_stale_syntax_workspace_location(self):
        self.env["GOOSELIX_LSP"] = ""
        (self.root / ".git").mkdir()
        target = self.file("src/stale.rs", b"fn to_remove() {}\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"to_remove")
        self.expect(b"1/1")
        target.write_text("")
        self.send(b"\r")
        self.expect(b"location you jumped to does not exist")
        self.send(b":qa!\r")
        self.finish()
        self.assertEqual(target.read_text(), "")

    def wait_tag_rows(self, count, *labels):
        # The count, labels and preview may arrive in the same frame.
        deadline = time.monotonic() + 8
        while True:
            frame = "\n".join("".join(row) for row in self.frames.rows.values())
            if count in frame and all(label in frame for label in labels):
                self.data = b""
                return
            self.read(deadline - time.monotonic())

    def large_workspace(self, native):
        self.env["GOOSELIX_LSP"] = ""
        if native:
            runtime = Path(__file__).resolve().parents[2] / "build/ts_check/runtime"
            if not (runtime / "grammars/rust.so").exists():
                self.skipTest("make test-grammars installs the native Rust grammar")
            self.env["GOOSELIX_RUNTIME"] = str(runtime)
        else:
            self.env["GOOSELIX_RUNTIME"] = str(self.root / "no-grammar")
        (self.root / ".git").mkdir()
        # A match past 1 MiB must navigate to its definition, even when
        # there is no installed grammar for the file.
        padding = b"// " + b"..." * 390000 + b"\n"
        target = self.file("src/big.rs", padding + b"pub fn BigWorkspaceHit() {}\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"\x1b[200~bigworkspace\x1b[201~")
        self.wait_tag_rows("1/1", "BigWorkspaceHit")
        self.send(b"\rcfn selected() {}\x1b[27u:wqa\r")
        self.finish()
        self.assertEqual(target.read_bytes(), padding + b"fn selected() {}\n")

    def test_large_workspace_fallback(self):
        self.large_workspace(False)

    def test_large_workspace_native(self):
        self.large_workspace(True)

    def test_workspace_tag_smart_case(self):
        self.env["GOOSELIX_LSP"] = ""
        (self.root / ".git").mkdir()
        self.source.write_text("fn alphaOpen() {}\n")
        self.file("src/lower.rs", b"fn alphaLower() {}\n")
        changed = self.file("src/upper.rs", b"// ALPHA\nfn alphaUpper() {}\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        # Case-smart disk prefilter, case-insensitive definition filter.
        self.send(b"\x1b[200~ALPHA\x1b[201~")
        self.wait_tag_rows("2/2", "alphaOpen", "alphaUpper")
        self.send(b"\x7f" * 5 + b"\x1b[200~alpha\x1b[201~")
        self.wait_tag_rows("3/3", "alphaLower")
        # A cached parse must not survive a change on disk.
        changed.write_text("fn changedAfterScan() {}\n")
        self.send(b"\x7f" * 5 + b"\x1b[200~AfterScan\x1b[201~")
        self.wait_tag_rows("1/1", "changedAfterScan")
        self.send(b"\rccached\x1b[27u:wqa\r")
        self.finish()
        self.assertEqual(changed.read_text(), "cached\n")

    def test_workspace_tag_file_picker_settings(self):
        self.env["GOOSELIX_LSP"] = ""
        self.file("config/helix/config.toml", b"[editor.file-picker]\nhidden=false\n"
                  b"deduplicate-links=true\nfollow-symlinks=true\nmax-depth=1\n")
        (self.root / ".git").mkdir()
        target = self.file(".hidden.rs", b"fn configuredResult() {}\n")
        (self.root / "linked.rs").symlink_to(target)
        self.file("deeper/nested.rs", b"fn configuredNested() {}\n")
        self.file("ignored.rs", b"fn configuredIgnored() {}\n")
        self.file(".helix/ignore", b"ignored.rs\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"\x1b[200~configured\x1b[201~")
        self.wait_tag_rows("1/1", "configuredResult", ".hidden.rs")
        self.send(b"\rccorrect\x1b[27u:wqa\r")
        self.finish()
        self.assertEqual(target.read_text(), "correct\n")

    def test_workspace_tag_cancellation(self):
        # A parser which stops reading must not stall later queries, even
        # when the source has filled its pipe before parsing could start.
        self.env.update(GOOSELIX_LSP="", GOOSELIX_RUNTIME=str(self.root / "runtime"))
        (self.root / ".git").mkdir()
        self.file(".ignore", b"runtime/\n")
        active = self.file("active.txt", b"open\n")
        self.file("blocked.rs", b"fn delayedTag() {}\n// " + b"x" * (2 * 1024 * 1024))
        self.file("replacement.py", b"def readyReplacement():\n    pass\n")
        self.file("runtime/grammars/rust.so", b"fixture")
        self.file("runtime/grammars/gooselix-tree-sitter-4", b"""#!/usr/bin/env python3
from pathlib import Path
import os, time
Path("parser.pid").write_text(f"{os.getpid()} {os.getppid()}")
time.sleep(10)
""").chmod(0o755)
        self.start(active.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"\x1b[200~delayedTag\x1b[201~")
        deadline = time.monotonic() + 4
        marker = self.root / "parser.pid"
        while (not marker.exists() or not marker.stat().st_size) and time.monotonic() < deadline:
            time.sleep(0.01)
        parser, worker = map(int, marker.read_text().split())
        start = time.monotonic()
        self.send(b"\x7f" * 10 + b"\x1b[200~readyReplacement\x1b[201~")
        self.wait_tag_rows("1/1", "readyReplacement")
        self.assertLess(time.monotonic() - start, 3)
        self.assertFalse(Path(f"/proc/{parser}").exists())
        self.send(b"\x1b[27uAediting\x1b[27u:wq\r")
        self.finish()
        self.assertFalse(Path(f"/proc/{worker}").exists())
        self.assertEqual(active.read_text(), "openediting\n")

    def test_workspace_tag_case_sensitive(self):
        self.env["GOOSELIX_LSP"] = ""
        self.file("config/helix/config.toml", b"[editor.search]\nsmart-case=false\n")
        self.source.write_text("fn caseHit() {}\nfn CaseHit() {}\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"\x1b[200~caseHit\x1b[201~")
        self.expect(b"1/1")
        self.send(b"\rcexact\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "exact\nfn CaseHit() {}\n")

    def test_native_syntax_workspace(self):
        runtime = Path(__file__).resolve().parents[2] / "build/ts_check/runtime"
        if not (runtime / "grammars/rust.so").exists():
            self.skipTest("make test-grammars installs the native Rust grammar")
        self.env.update(GOOSELIX_LSP="", GOOSELIX_RUNTIME=str(runtime))
        (self.root / ".git").mkdir()
        target = self.file("src/native.rs", b"enum NativeChoice { A, B }\nfn NativeOther() {}\n")
        self.start(self.source.name)
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"Native %kind enum %path native")
        self.expect(b"1/2")
        self.send(b"\rcchosen\x1b[27u:wqa\r")
        self.finish()
        self.assertEqual(target.read_text(), "chosen\nfn NativeOther() {}\n")

    def test_local_syntax_symbols(self):
        self.env["GOOSELIX_LSP"] = ""
        self.source.write_text("fn alpha() {}\nfn beta() {}\n")
        self.start(self.source.name)
        self.send(b" s")
        self.expect(b"beta")
        self.send(b"beta %kind function\rcfn selected() {}\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "fn alpha() {}\nfn selected() {}\n")

    def test_workspace_symbol_columns(self):
        self.begin()
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"needle %kind method %path more")
        self.expect(b"Chosen")
        self.send(b"\rcsymbol\x1b[27u:wqa\r")
        self.finish()
        self.transcript("workspace/symbol", "query=needle\n")
        self.assertNotIn("%kind", (self.root / "peer.log").read_text())
        self.assertEqual(self.source.read_text(), "pr\n")
        self.assertEqual(self.other.read_text(), "symbol();\n")

    def test_symbol_columns(self):
        self.env["PICKER_COLUMNS"] = "1"
        self.begin()
        self.send(b" s")
        self.expect(b"CurrentSymbol")
        self.send(b"%kind class %container support")
        self.expect(b"1/2")
        self.send(b"\rcclass\x1b[27u:wq\r")
        self.finish()
        self.transcript("textDocument/documentSymbol")
        self.assertEqual(self.source.read_text(), "pclass\n")

    def test_repeat_diagnostic_motion(self):
        self.env["MOTION_DIAGNOSTICS"] = "1"
        self.source.write_text("pr aa bb cc dd\n")
        self.begin()
        # A count on ]d still goes to the nearest diagnostic. A count
        # on Alt-. repeats the original one-step motion that many times.
        self.send(b"2]d2\x1b[46;3u:echo \"found-%{selection}-here\"\r")
        self.expect(b"found-cc-here")
        self.send(b"\x0f:echo \"previous-%{selection}-jump\"\r")
        self.expect(b"previous-bb-jump")
        # [d reverses the selection of bb since that diagnostic starts
        # before the forward block cursor. Two repeats reach pr.
        self.send(b"[d2\x1b[46;3ucfix\x1b[27u:wq\r")
        self.finish()
        self.transcript("didSave")
        self.assertEqual(self.source.read_text(), "fix aa bb cc dd\n")

    def test_diagnostic_columns(self):
        self.env["PICKER_COLUMNS"] = "1"
        self.begin()
        self.send(b" d")
        self.expect(b"Adjacent failure")
        self.send(b"%severity warn %code 73 %source lint")
        self.expect(b"1/2")
        self.send(b"\rcfix\x1b[27u:wq\r")
        self.finish()
        self.transcript("didSave")
        self.assertEqual(self.source.read_text(), "fix\n")

    def test_persistent_diagnostic_motion(self):
        self.env["REPEAT_DIAGNOSTICS"] = "1"
        self.file("config/helix/languages.toml", b"""[[language]]
name = "rust"
diagnostic-severity = "warning"
persistent-diagnostic-sources = ["lint"]
""")
        self.begin()
        self.send(b"i\x1b[200~head\n\x1b[201~\x1b[27u")
        self.expect(b"REPORTED")
        self.send(b" d")
        self.expect(b"Hidden Hint")
        self.send(b"\x1b[27u[Dcfix\x1b[27u:wq\r")
        self.finish()
        self.transcript("didChange", "didSave")
        self.assertEqual(self.source.read_text(), "head\nfix\n")

    def test_workspace_diagnostic_statusline(self):
        self.env["PICKER_COLUMNS"] = "1"
        self.file("config/helix/config.toml", b"""[editor.statusline]
left = ["workspace-diagnostics"]
right = ["diagnostics"]
workspace-diagnostics = ["error", "warning"]
""")
        self.start(self.source.name)
        self.expect(" W ● 2 ● 1 ".encode())
        self.send(b":q\r")
        self.finish()
        self.transcript("didOpen")

    def test_code_action_hint(self):
        self.env["CHECK_HINTS"] = "1"
        self.file("config/helix/config.toml", b"""[editor.statusline]
left = ["mode", "code-action-hint"]
""")
        self.begin()
        self.expect("⋮".encode())
        self.send(b"l")
        self.expect(b"NOHINT")
        self.assertNotIn("⋮", "".join("".join(row) for row in self.frames.rows.values()))
        self.send(b" a")
        self.expect(b"Manual action")
        self.send(b"\x1b[27u:q\r")
        self.finish()
        self.transcript("AUTO0", "AUTO1", "MANUAL1")

    def test_workspace_diagnostic_columns(self):
        self.env["PICKER_COLUMNS"] = "1"
        self.begin()
        self.send(b" D")
        self.expect(b"3/3")
        self.send(b"%path more %code E42")
        self.expect(b"1/3")
        self.send(b"\rcfix\x1b[27u:wqa\r")
        self.finish()
        self.transcript("didSave")
        self.assertEqual(self.source.read_text(), "pr\n")
        self.assertEqual(self.other.read_text(), "fix();\n")

    def test_cancel_symbols(self):
        self.begin()
        self.send(b" S")
        self.expect(b"0/0")
        self.send(b"slow")
        until = time.monotonic() + 2
        while "query=slow" not in (self.root / "peer.log").read_text() and time.monotonic() < until:
            time.sleep(0.015)
        self.send(b"\x1b[27u")
        time.sleep(0.45)
        self.send(b"iword\x1b[27u:wq\r")
        self.finish()
        self.transcript("workspace/symbol", "query=slow", "$/cancelRequest")
        self.assertEqual(self.source.read_text(), "wordpr\n")

    def test_local_symbol_selection(self):
        self.begin()
        self.send(b" s")
        self.expect(b"CurrentSymbol")
        self.send(b"\ricursor-\x1b[27u:wq\r")
        self.finish()
        self.transcript("textDocument/documentSymbol")
        self.assertEqual(self.source.read_text(), "cursor-pr\n")

    def test_hover_cycle(self):
        peer = self.env.pop("GOOSELIX_LSP")
        self.file("config/helix/languages.toml", f"""
[[language]]
name = "rust"
language-servers = ["slow", "quick"]

[language-server.slow]
command = "{peer}"
environment = {{ HOVER_PAGE = "Secondary" }}

[language-server.quick]
command = "{peer}"
environment = {{ HOVER_PAGE = "Primary" }}
""".encode())
        self.begin()
        log = self.root / "peer.log"
        deadline = time.monotonic() + 2
        while log.read_text().count("didOpen") < 2 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.send(b" k")
        self.expect(b"[1/2] quick")
        self.send(b"\x1b[110;3u")
        self.expect(b"Secondary")
        self.send(b"\x1b[112;3u")
        self.expect(b"Primary")
        self.send(b"\x1b[27u:q\r")
        self.finish()
        self.transcript("hover")
        self.assertEqual(log.read_text().count("textDocument/hover"), 2)

    def test_workspace_rename(self):
        self.begin()
        self.send(b" k")
        self.expect(b"Display the argument")
        self.send(b"\x1b[27u r")
        self.expect(b"oldName")
        self.send(b"\x15newName\r")
        # The prompt also contains the new spelling before the server
        # responds. Wait for the edit on the first document row.
        self.expect(b"1  newName")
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
        self.expect(b"1  newName")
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

    def begin_interleaved_save(self, initial=b"value\n"):
        import async_save
        self.env.pop("GOOSELIX_LSP", None)
        self.file("config/helix/languages.toml", async_save.languages().encode())
        self.file("Cargo.toml", b"")
        self.source.write_bytes(initial)
        helper = self.file("helper.rs", b"helper\n")
        self.start(self.source.name, helper.name)
        self.expect(b"ASYNCSAVE")
        return helper

    def finish_interleaved_save(self):
        self.send(b":qa!\r")
        self.finish()
        log = (self.root / "async-save.log").read_text()
        self.assertNotIn("Traceback", log)
        self.assertIn("shutdown", log)
        return log

    def test_interactive_save(self):
        helper = self.begin_interleaved_save()
        self.send(b":w\r")
        self.expect(b"Finish formatting?")
        self.assertEqual(self.source.read_text(), "value\n")
        self.send(b"\r")
        self.expect(b"SAVEDMAIN")
        self.assertEqual(self.source.read_text(), "ORDERED\n")
        self.assertEqual(helper.read_text(), "helper\n")
        self.send(b":bn\r")
        self.expect(b"updated")
        self.send(b":w --no-format --no-code-actions\r")
        self.expect(b"SAVEDHELPER")
        self.assertEqual(helper.read_text(), "updated\n")
        log = self.finish_interleaved_save()
        self.assertIn("reply:confirm", log)
        self.assertIn("reply:helper", log)
        self.assertEqual(log.count("textDocument/codeAction"), 2, log)
        self.assertEqual(log.count("textDocument/formatting"), 1, log)

    def test_save_while_typing(self):
        self.begin_interleaved_save(b"stale\n")
        self.send(b":w --no-code-actions\r")
        self.expect(b"FORMATWAIT")
        # A stale format request is cancelled at the next service tick.
        # Send one edit so that its boundary cannot depend on the 2 ms
        # input batch budget or on how this PTY read was fragmented.
        self.send(b"A!\x1b[27u")
        self.expect(b"SAVEDMAIN")
        self.assertEqual(self.source.read_text(), "stale!\n")
        log = self.finish_interleaved_save()
        self.assertNotIn("textDocument/codeAction", log)
        self.assertIn("textDocument/didChange", log)

    def test_save_while_pasting(self):
        self.begin_interleaved_save(b"stale\n")
        self.send(b":w --no-code-actions\r")
        self.expect(b"FORMATWAIT")
        self.send(b"A\x1b[200~ changed\x1b[201~\x1b[27u")
        self.expect(b"SAVEDMAIN")
        self.assertEqual(self.source.read_text(), "stale changed\n")
        log = self.finish_interleaved_save()
        self.assertNotIn("textDocument/codeAction", log)
        self.assertIn("textDocument/didChange", log)

    def test_save_while_switching(self):
        helper = self.begin_interleaved_save(b"delayed\n")
        self.send(b":w --no-code-actions\r")
        self.expect(b"FORMATWAIT")
        self.send(b":bn\r")
        self.expect(b"helper.rs")
        self.send(b" k")
        self.expect(b"SAVEDMAIN")
        self.assertEqual(self.source.read_text(), "HIDDEN\n")
        self.assertEqual(helper.read_text(), "helper\n")
        self.send(b"\x1b[27u")
        log = self.finish_interleaved_save()
        self.assertLess(log.index("textDocument/formatting"), log.index("textDocument/hover"))
        self.assertLess(log.index("textDocument/hover"), log.index("textDocument/didSave"))

    def test_format_while_switching(self):
        helper = self.begin_interleaved_save(b"delayed\n")
        self.send(b":format\r")
        self.expect(b"FORMATWAIT")
        self.send(b":bn\r")
        self.expect(b"helper.rs")
        self.send(b" k")
        self.expect(b"editing")
        self.send(b"\x1b[27u:bp\r")
        self.expect(b"HIDDEN")
        self.assertEqual(self.source.read_text(), "delayed\n")
        self.assertEqual(helper.read_text(), "helper\n")
        log = self.finish_interleaved_save()
        self.assertEqual(log.count("textDocument/formatting"), 1, log)
        self.assertNotIn("textDocument/didSave", log)

    def formatting_server(self, properties, servers='"formatter"', extra=""):
        self.env.pop("GOOSELIX_LSP", None)
        program = str(Path(__file__).with_name("formatting.py").resolve())
        config = f'''[[language]]
name = "rust"
language-servers = [{servers}]
auto-format = true
[language-server.formatter]
command = "{sys.executable}"
args = ["-B", "{program}"]
[language-server.formatter.config.format]
{properties}
{extra}
'''
        self.file("config/helix/languages.toml", config.encode())
        self.file("Cargo.toml", b"")
        self.start(self.source.name)
        self.expect(b"FORMATREADY")

    def formatting_messages(self):
        return [json.loads(line) for line in (self.root / "formatting.log").read_text().splitlines()]

    def test_restart_servers(self):
        self.formatting_server("", '"formatter", "missing", "optional", "undefined"', '''
[language-server.missing]
command = "hx-absent-server"
environment = { TEST = "fixture" }
[language-server.optional]
command = "hx-optional-server"
required-root-patterns = ["no-such-root"]
''')
        self.resize(24, 180)
        for command, error in (
                ("lsp-stop bad other", "'lsp-stop': Unknown language servers: bad, other"),
                ("lsp-restart bad", "'lsp-restart': Unknown language server: bad"),
                ("lsp-restart missing", "'lsp-restart': Error restarting language servers: "
                                        "command 'hx-absent-server' not found: cannot find binary path"),
                ("lsp-restart optional undefined", "'lsp-restart': Error restarting language servers: "
                                                   "Language server 'undefined' not defined"),
                ("lsp-stop missing", "'lsp-stop': Unknown language server: missing")):
            self.send(f":{command}\r".encode())
            self.expect(error.encode())
        self.send(b":lsp-stop\r:lsp-stop formatter\r")
        self.expect(b"'lsp-stop': Unknown language server: formatter")
        self.send(b":lsp-restart formatter\r")
        self.expect(b"FORMATREADY")
        self.send(b":q\r")
        self.finish()
        methods = [method for method, params in self.formatting_messages()]
        self.assertEqual(methods.count("initialize"), 2, methods)
        self.assertEqual(methods.count("exit"), 2, methods)

    def test_restart_unknown_document(self):
        self.env.pop("GOOSELIX_LSP", None)
        source = self.file("foo.unregistered", b"no provider\n")
        self.start(source.name)
        self.send(b":lsp-restart\r")
        self.expect(b"'lsp-restart': LSP not defined for the current document")
        self.send(b":format\r")
        self.expect(b"'format': A formatter isn't available")
        self.send(b":q\r")
        self.finish()

    def test_format_options(self):
        self.formatting_server('custom = -42\ntrimTrailingWhitespace = true\nmode = "stable"')
        self.send(b"=")
        self.expect(b"RF")
        self.send(b":indent-style t\r:format\r")
        self.expect(b"DF")
        self.send(b"=")
        self.expect(b"RF")
        self.send(b":wq\r")
        self.finish()
        options = [params["options"] for method, params in self.formatting_messages()
                   if method in ("textDocument/formatting", "textDocument/rangeFormatting")]
        expected = dict(tabSize=4, insertSpaces=False, trimTrailingWhitespace=True, custom=-42, mode="stable")
        self.assertEqual(options, [dict(expected, insertSpaces=True), expected, expected, expected])
        self.assertEqual(self.source.read_text(), "DF\n")

    def test_format_config_override(self):
        self.formatting_server('tabSize = 7\ninsertSpaces = false')
        self.send(b":wq\r")
        self.finish()
        options = [params["options"] for method, params in self.formatting_messages()
                   if method == "textDocument/formatting"]
        self.assertEqual(options, [dict(tabSize=7, insertSpaces=False)])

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

    def resource_action(self, changes, *names, before=None, accepted=True):
        self.env["TREE_EDIT"] = "1"
        self.file("resources.json", json.dumps(dict(changes=changes, before=before)).encode())
        self.start(*names)
        self.expect(b"Peer ready")
        self.send(b" a")
        self.expect(b"Organize folder")
        self.send(b"\r")
        try:
            self.expect(b"ACCEPTED" if accepted else b"DENIED")
        except AssertionError as error:
            self.fail(f"{error}\n{(self.root / 'peer.log').read_text()}")

    def test_delete_directory(self):
        old = self.root / "old folder"
        opened = self.file("old folder/nested/file.rs", b"open\n")
        hidden = self.file("old folder/.dot.rs", b"hidden\n")
        sibling = self.file("old folder-other/keep.rs", b"outside\n")
        self.file("old folder/line\nbreak", b"newline")
        (old / "link").symlink_to(sibling.parent, target_is_directory=True)
        (old / "cycle").symlink_to(".", target_is_directory=True)
        (old / "dangling").symlink_to("missing")
        # Multiple getdents batches and deep entries, including an empty one.
        for i in range(350):
            self.file(f"old folder/{i:03d} data.bin", b"")
        (old / "nested" / ("a" * 255) / "empty").mkdir(parents=True)
        os.mkfifo(old / "pipe")
        (old / os.fsdecode(b"\xff")).touch()
        # Reach beyond PATH_MAX without creating a long absolute path.
        fd = os.open(old, os.O_RDONLY | os.O_DIRECTORY)
        try:
            name = "level" * 40
            for _ in range(24):
                os.mkdir(name, dir_fd=fd)
                child = os.open(name, os.O_RDONLY | os.O_DIRECTORY, dir_fd=fd)
                os.close(fd)
                fd = child
        finally:
            os.close(fd)
        uri = old.as_uri() + "/"
        span = dict(start=dict(line=0, character=0), end=dict(line=0, character=0))
        before = dict(changes={self.source.as_uri(): [dict(range=span, newText="before ")]})
        self.resource_action([dict(kind="delete", uri=uri, options=dict(recursive=True))],
                             opened, hidden, self.source, before=before)
        self.assertFalse(old.exists())
        self.send(b"A kept\x1b[27u:w! --no-code-actions --no-format\r:wa --no-code-actions --no-format\r:qa\r")
        self.finish()
        self.assertEqual(opened.read_bytes(), b"open kept\n")
        self.assertFalse(hidden.exists())
        self.assertEqual(self.source.read_bytes(), b"before pr\n")
        self.assertEqual(sibling.read_bytes(), b"outside\n")
        pair = json.dumps([dict(uri=uri)])
        self.transcript("workspace/willDeleteFiles " + pair, "workspace/didDeleteFiles " + pair,
                        "textDocument/didSave " + opened.as_uri())
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("textDocument/didOpen " + opened.as_uri()), 1)
        self.assertLess(log.index("willDeleteFiles"), log.index("didDeleteFiles"))

    def test_delete_directory_links(self):
        link = self.root / "dirlink"
        target = self.file("protected/file.rs", b"safe\n")
        link.symlink_to(target.parent, target_is_directory=True)
        dangling = self.root / "dangling"
        dangling.symlink_to("missing")
        direct = self.root / "filelink"
        direct.symlink_to(target)
        empty = self.root / "empty"
        empty.mkdir()
        changes = [dict(kind="delete", uri=link.as_uri(), options=dict(recursive=True)),
                   dict(kind="delete", uri=direct.as_uri()),
                   dict(kind="delete", uri=dangling.as_uri(), options=dict(ignoreIfNotExists=True)),
                   dict(kind="delete", uri=self.other.as_uri(), options=dict(recursive=True)),
                   dict(kind="delete", uri=empty.as_uri())]
        self.resource_action(changes, self.source)
        self.send(b":qa\r")
        self.finish()
        self.assertFalse(link.is_symlink() or direct.is_symlink())
        self.assertFalse(self.other.exists() or empty.exists())
        self.assertTrue(dangling.is_symlink())
        self.assertEqual(target.read_bytes(), b"safe\n")
        self.transcript("workspace/didDeleteFiles " + json.dumps([dict(uri=link.as_uri() + "/")]),
                        "workspace/didDeleteFiles " + json.dumps([dict(uri=empty.as_uri() + "/")]))

    def test_delete_directory_nonrecursive(self):
        child = self.file("old/child.rs", b"preserved\n")
        self.resource_action([dict(kind="delete", uri=child.parent.as_uri())],
                             self.source, accepted=False)
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(child.read_bytes(), b"preserved\n")
        self.assertNotIn("didDeleteFiles", (self.root / "peer.log").read_text())

    def test_delete_directory_replaced(self):
        old = self.file("old/item.rs", b"original\n")
        protected = self.file("protected/item.rs", b"safe\n")
        self.env["REPLACE_DIRECTORY"] = "1"
        change = dict(kind="delete", uri=old.parent.as_uri(), options=dict(recursive=True))
        self.resource_action([dict(kind="delete", uri=self.other.as_uri()), change],
                             self.source, accepted=False)
        self.send(b":qa\r")
        self.finish()
        self.assertTrue(self.other.exists() and old.parent.is_symlink())
        self.assertEqual((self.root / "saved/item.rs").read_bytes(), b"original\n")
        self.assertEqual(protected.read_bytes(), b"safe\n")
        self.transcript("workspace/willDeleteFiles")
        self.assertNotIn("didDeleteFiles", (self.root / "peer.log").read_text())

    def test_delete_directory_conflict(self):
        child = self.file("old/child.rs", b"preserved\n")
        create = dict(kind="create", uri=(child.parent / "new.rs").as_uri())
        # Recreating the directory is valid. Only the repeated create
        # conflicts, and that must prevent the earlier recursive delete.
        changes = [dict(kind="delete", uri=child.parent.as_uri(), options=dict(recursive=True)),
                   create, create]
        self.resource_action(changes, self.source, accepted=False)
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(child.read_bytes(), b"preserved\n")
        self.assertFalse((child.parent / "new.rs").exists())
        self.transcript("'failedChange': 2")
        self.assertNotIn("didDeleteFiles", (self.root / "peer.log").read_text())

    def test_ordered_rename_rollback(self):
        old = self.file("old/child.rs", b"original\n")
        dest = self.root / "new"
        item = dest / old.name
        changes = [dict(kind="rename", oldUri=old.parent.as_uri(), newUri=dest.as_uri()),
                   dict(kind="rename", oldUri=item.as_uri(), newUri=self.other.as_uri(),
                        options=dict(overwrite=True)),
                   dict(kind="create", uri=(self.other / "invalid.rs").as_uri())]
        self.resource_action(changes, self.source, accepted=False)
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(old.read_bytes(), b"original\n")
        self.assertFalse(dest.exists())
        self.assertEqual(self.other.read_bytes(), b"pr();\n")
        self.transcript("'failedChange': 2")
        self.assertNotIn("willRenameFiles", (self.root / "peer.log").read_text())

    def test_ordered_invalid_component(self):
        too_long = self.root / ("a" * 256)
        self.resource_action([dict(kind="delete", uri=self.other.as_uri()),
                              dict(kind="create", uri=too_long.as_uri())],
                             self.source, accepted=False)
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(self.other.read_bytes(), b"pr();\n")
        self.transcript("'failedChange': 1")

    def test_ordered_folder_callbacks(self):
        old = self.file("old/child.rs", b"original\n")
        middle = self.root / "middle"
        new = self.root / "final"
        changes = [dict(kind="rename", oldUri=old.parent.as_uri(), newUri=middle.as_uri()),
                   dict(kind="rename", oldUri=middle.as_uri(), newUri=new.as_uri())]
        pos = dict(line=0, character=0)
        edit = dict(range=dict(start=pos, end=pos), newText="second ")
        # Only the second willRename callback can address the middle URI.
        before = dict(changes={(middle / old.name).as_uri(): [edit]})
        self.resource_action(changes, self.source, old, before=before)
        self.assertEqual((new / old.name).read_bytes(), b"original\n")
        self.send(b":wa --no-code-actions --no-format\r:qa\r")
        self.finish()
        self.assertFalse(old.parent.exists() or middle.exists())
        self.assertEqual((new / old.name).read_bytes(), b"second original\n")
        log = (self.root / "peer.log").read_text()
        for method in ["willRenameFiles", "didRenameFiles"]:
            def request(source, target):
                pair = dict(oldUri=source.as_uri() + "/", newUri=target.as_uri() + "/")
                return "workspace/" + method + " " + json.dumps([pair])
            self.assertLess(log.index(request(old.parent, middle)), log.index(request(middle, new)))

    def test_move_directory(self):
        # helix-term/tests/test/commands/workspace_edit.rs, including
        # pre-rename edits and a subsequent edit addressed to the new URI.
        old = self.root / "old"
        new = self.root / "new folder"
        direct = self.file("old/direct.rs", b"direct\n")
        nested = self.file("old/nested/file.rs", b"nested\n")
        sibling = self.file("old-sibling/file.rs", b"sibling\n")
        child = new / "nested/file.rs"
        untouched = self.file("old/unopened.rs", b"unchanged\n")
        span = dict(start=dict(line=0, character=0), end=dict(line=0, character=0))
        addition = dict(range=span, newText="saved ")
        changes = [dict(kind="rename", oldUri=old.as_uri() + "/", newUri=new.as_uri() + "/"),
                   dict(textDocument=dict(uri=child.as_uri(), version=None), edits=[addition])]
        self.resource_action(changes, direct, nested, sibling,
                             before=dict(changes={direct.as_uri(): [addition]}))
        self.assertFalse(old.exists())
        self.assertEqual((new / direct.name).read_bytes(), b"direct\n")
        self.assertEqual(child.read_bytes(), b"nested\n")
        self.send(b":wa --no-code-actions --no-format\r:qa\r")
        self.finish()
        self.assertFalse(old.exists())
        self.assertEqual((new / direct.name).read_bytes(), b"saved direct\n")
        self.assertEqual(child.read_bytes(), b"saved nested\n")
        self.assertEqual((new / untouched.name).read_bytes(), b"unchanged\n")
        self.assertEqual(sibling.read_bytes(), b"sibling\n")
        pair = json.dumps([dict(oldUri=old.as_uri() + "/", newUri=new.as_uri() + "/")])
        self.transcript("workspace/willRenameFiles " + pair, "workspace/didRenameFiles " + pair,
                        "textDocument/didClose " + direct.as_uri(),
                        "textDocument/didClose " + nested.as_uri(),
                        "textDocument/didOpen " + (new / direct.name).as_uri(),
                        "textDocument/didOpen " + child.as_uri())
        self.assertNotIn("new%20folder-sibling", (self.root / "peer.log").read_text())

    def test_move_directory_overwrite_empty(self):
        old = self.root / "old"
        new = self.root / "new"
        item = self.file("old/inner/item.rs", b"source\n")
        new.mkdir()
        move = dict(kind="rename", oldUri=old.as_uri(), newUri=new.as_uri(),
                    options=dict(overwrite=True, ignoreIfExists=True))
        self.resource_action([move], self.source, item)
        self.send(b":qa\r")
        self.finish()
        self.assertFalse(old.exists())
        self.assertEqual((new / "inner/item.rs").read_bytes(), b"source\n")
        self.transcript("workspace/didRenameFiles")

    def test_move_directory_rejects_old_uri_after_move(self):
        old = self.root / "old"
        new = self.root / "new"
        item = self.file("old/inner/item.rs", b"source\n")
        move = dict(kind="rename", oldUri=old.as_uri(), newUri=new.as_uri())
        edit = dict(textDocument=dict(uri=item.as_uri(), version=None), edits=[])
        self.resource_action([move, edit], self.source, item, accepted=False)
        self.send(b":qa\r")
        self.finish()
        self.assertFalse(new.exists())
        self.assertEqual(item.read_bytes(), b"source\n")
        self.assertNotIn("workspace/didRenameFiles", (self.root / "peer.log").read_text())

    def test_move_directory_symlink(self):
        item = self.file("actual/item.rs", b"source\n")
        link = self.root / "old"
        link.symlink_to(item.parent, target_is_directory=True)
        new = self.root / "new"
        move = dict(kind="rename", oldUri=link.as_uri(), newUri=new.as_uri())
        self.resource_action([move], self.source, link / item.name)
        self.send(b":qa\r")
        self.finish()
        self.assertFalse(link.is_symlink())
        self.assertTrue(new.is_symlink())
        self.assertTrue((new / item.name).samefile(item))
        self.transcript("workspace/didRenameFiles", "textDocument/didOpen " + (new / item.name).as_uri())

    def test_move_directory_rejects_open_destination(self):
        old = self.root / "old"
        new = self.root / "new"
        item = self.file("old/item.rs", b"source\n")
        new.mkdir()
        target = new / "item.rs"
        move = dict(kind="rename", oldUri=old.as_uri(), newUri=new.as_uri(),
                    options=dict(overwrite=True))
        self.resource_action([move], self.source, item, target, accepted=False)
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(item.read_bytes(), b"source\n")
        self.assertFalse(target.exists())
        self.assertNotIn("workspace/didRenameFiles", (self.root / "peer.log").read_text())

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
        self.expect(b"Rename helper")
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
        self.expect(b"Organize files")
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
        if "WILL_OPERATIONS" in self.env:
            self.assertLess(log.index("willCreateFiles"), log.index("didCreateFiles"), log)
            self.assertLess(log.index("willDeleteFiles"), log.index("didDeleteFiles"), log)
            self.assertEqual(self.source.read_text(), "PR+new\n")
        else:
            self.assertEqual(self.source.read_text(), "pr\n")

    def test_will_create_and_delete(self):
        self.env["WILL_OPERATIONS"] = "1"
        self.file_resources()

    def test_will_rename(self):
        self.env["WILL_OPERATIONS"] = "1"
        self.begin()
        self.send(b":move ./moved.rs\r")
        self.expect(b"RENAMED")
        target = self.root / "moved.rs"
        self.assertFalse(self.source.exists())
        self.assertEqual(target.read_text(), "pr\n")
        self.assertEqual(self.other.read_text(), "pr();\n")
        self.send(b":wa\r")
        self.expect(b"SAVEDOTHER")
        self.send(b":qa\r")
        self.finish()
        self.transcript("willRenameFiles", "didRenameFiles", "didSave moved.rs")
        self.assertEqual(target.read_text(), "moved\n")
        self.assertEqual(self.other.read_text(), "moved();\n")

    def test_delete_active(self):
        self.env["DELETE_ACTIVE"] = "1"
        self.begin()
        self.send(b"A(saved)\x1b[27u")
        self.expect(b"saved")
        self.send(b" a")
        self.expect(b"Delete document")
        self.send(b"\r")
        self.expect(b"APPLIED")
        self.assertFalse(self.source.exists())
        self.send(b":w\r")
        self.expect(b"RESTORED")
        self.send(b":q\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "pr(saved)\n")
        self.transcript("didDeleteFiles", "didSave main.rs")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("didOpen main.rs"), 1, log)
        self.assertNotIn("didCreateFiles", log)
        self.assertLess(log.index("didSave main.rs"), log.index("didClose main.rs"), log)

    def test_create_and_delete(self):
        self.file_resources()

    def test_create_overwrite(self):
        self.file_resources(overwrite=True)

    def test_rejected_resource(self):
        self.file_resources(reject=True)

    def test_file_notifications(self):
        self.begin()
        self.send(b":move ./moved.rs\r")
        self.expect(b"RENAMED")
        self.send(b":write created.rs\r")
        self.expect(b"CREATED")
        self.send(b":qa\r")
        self.finish()
        self.transcript("didRenameFiles", "didOpen created.rs", "didClose moved.rs")
        self.assertNotIn("didCreateFiles", (self.root / "peer.log").read_text())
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

    def trust_workspace(self, level="none", enabled=True):
        self.env.pop("GOOSELIX_LSP", None)
        other = self.file("allowed/independent.rs", b"allowed\n")
        server = Path(__file__).with_name("trust.py").resolve()
        for directory, label in ((".helix", "PROJECT"), ("allowed/.helix", "OTHER"), ("config/helix", "USER")):
            self.file(directory + "/languages.toml", f"""
[[language]]
name = "rust"
language-servers = ["fixture"]

[language-server.fixture]
command = "{sys.executable}"
args = ["-B", "{server}", "{label}"]
""".encode())
        self.file("config/helix/config.toml", f"""[editor.workspace-trust]
level = "{level}"
prompt = false
trusted = ["{other.parent}"]
[editor.lsp]
enable = {str(enabled).lower()}
""".encode())
        return other

    def test_workspace_trust_split(self):
        other = self.trust_workspace()
        self.start("--vsplit", str(other), self.source.name)
        self.expect(b"OPEN_OTHER")
        self.send(b":lsp-restart fixture\r")
        self.expect(b"Workspace is not trusted")
        self.send(b"Aprivate\x1b[27u:w\r")
        self.expect(b"written")
        self.assertFalse((self.root / "trust.log").exists())
        self.send(b"\x17w k")
        self.expect(b"HOVER_OTHER")
        self.send(b"\x1b[27u\x17w:workspace-trust\r")
        self.expect(b"OPEN_PROJECT")
        self.send(b" k")
        self.expect(b"HOVER_PROJECT")
        self.send(b"\x1b[27u:workspace-untrust\r")
        self.expect(b"Config refreshed")
        self.send(b"Ahidden\x1b[27u:w\r")
        self.expect(b"written")
        self.send(b"\x17w k")
        self.expect(b"HOVER_OTHER")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()
        denied = (self.root / "trust.log").read_text()
        allowed = (other.parent / "trust.log").read_text()
        for log in (denied, allowed):
            self.assertNotIn("Traceback", log)
            self.assertNotIn("USER", log)
            self.assertEqual(log.count("textDocument/didOpen"), 1, log)
            self.assertEqual(log.count("textDocument/didClose"), 1, log)
            self.assertEqual(log.count("shutdown"), 1, log)
        self.assertNotIn("didChange", denied)
        self.assertNotIn("didSave", denied)
        self.assertNotIn("main.rs", allowed)
        self.assertNotIn(other.name, denied)
        self.assertEqual(allowed.count("textDocument/hover"), 2, allowed)

    def test_workspace_trust_enable(self):
        other = self.trust_workspace(enabled=False)
        self.start("--vsplit", str(other), self.source.name)
        self.send(b":set-option lsp.enable true\r")
        self.expect(b"OPEN_OTHER")
        self.send(b"\x17w k")
        self.expect(b"HOVER_OTHER")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()
        self.assertFalse((self.root / "trust.log").exists())
        log = (other.parent / "trust.log").read_text()
        self.assertNotIn("Traceback", log)
        self.assertNotIn("USER", log)
        self.assertNotIn("main.rs", log)
        self.assertEqual(log.count("textDocument/didOpen"), 1)

    def test_workspace_trust_runtime(self):
        self.trust_workspace()
        self.start(self.source.name)
        self.send(b":set workspace-trust.level servers\r")
        self.expect(b"OPEN_USER")
        self.send(b":set workspace-trust.level none\r:lsp-restart fixture\r")
        self.expect(b"Workspace is not trusted")
        self.send(b"Aprivate\x1b[27u:w\r")
        self.expect(b"written")
        self.send(f':set workspace-trust.trusted ["{self.root}"]\r'.encode())
        self.expect(b"OPEN_PROJECT")
        self.send(b" k")
        self.expect(b"HOVER_PROJECT")
        self.send(b"\x1b[27u:set workspace-trust.trusted []\r:lsp-restart fixture\r")
        self.expect(b"Workspace is not trusted")
        self.send(b"Ahidden\x1b[27u:w\r")
        self.expect(b"written")
        self.send(b":qa!\r")
        self.finish()
        log = (self.root / "trust.log").read_text()
        self.assertNotIn("Traceback", log)
        self.assertNotIn("didChange", log)
        self.assertNotIn("didSave", log)
        for label in ("USER", "PROJECT"):
            self.assertEqual(log.count(label + " textDocument/didOpen"), 1, log)
            self.assertEqual(log.count(label + " textDocument/didClose"), 1, log)
            self.assertEqual(log.count(label + " shutdown"), 1, log)

    def test_workspace_trust_servers_only(self):
        other = self.trust_workspace(level="servers")
        self.start("--vsplit", str(other), self.source.name)
        self.send(b" k")
        self.expect(b"HOVER_USER")
        self.send(b"\x1b[27u\x17w k")
        self.expect(b"HOVER_OTHER")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()
        log = (self.root / "trust.log").read_text()
        self.assertNotIn("PROJECT", log)
        self.assertIn("USER textDocument/hover main.rs", log)
        self.assertIn("OTHER textDocument/hover", (other.parent / "trust.log").read_text())

    def test_workspace_lsp_root(self):
        self.file("config/helix/config.toml", b"[editor]\nworkspace-lsp-roots=['sub']\n")
        self.file("config/helix/languages.toml", b"[[language]]\nname='rust'\nroots=['Cargo.toml']\n")
        self.file("Cargo.toml")
        self.file("sub/Cargo.toml")
        self.file("sub/main.rs", b"pr\n")
        self.start("sub/main.rs")
        self.expect(b"Peer ready")
        self.send(b":q\r")
        self.finish()
        self.assertIn("didOpen main.rs", (self.root / "sub/peer.log").read_text())
        self.assertFalse((self.root / "peer.log").exists())

    def test_signature_at_insert_start(self):
        # Even a server with no triggerCharacters gets an initial request
        # at column zero and another while the popup remains open.
        self.env["INITIAL_SIGNATURE"] = "1"
        self.begin()
        self.send(b"i")
        self.expect(b"INITIAL")
        self.send(b"x")
        until = time.monotonic() + 5
        while "INITIAL" in "".join("".join(row) for row in self.frames.rows.values()):
            self.read(until - time.monotonic())
        self.send(b"\x1b[27u:q!\r")
        self.finish()
        self.transcript("POSITION 0", "POSITION 1")

    def test_signature_and_completion(self):
        self.env["INITIAL_SIGNATURE"] = "1"
        self.source.write_text("pr\n" * 12)
        self.begin()

        def wait_panels(signature, menu):
            until = time.monotonic() + 5
            while True:
                text = "\n".join("".join(row) for row in self.frames.rows.values())
                if ("INITIAL" in text, "printLine" in text) == (signature, menu):
                    return
                self.read(until - time.monotonic())

        # Near the top, both panels need the space below the cursor.
        self.send(b"i")
        wait_panels(True, False)
        self.send(b"\x18")
        wait_panels(False, True)
        self.send(b"\x03")
        wait_panels(True, False)
        # In the middle one panel fits above and the other below.
        self.send(b"\x1b[27u8ji")
        self.expect(b"INITIAL")
        self.send(b"\x18")
        wait_panels(True, True)
        self.send(b"\x03")
        wait_panels(False, True)
        self.send(b"\x03")
        wait_panels(True, False)
        self.send(b"\x1b[27u:q!\r")
        self.finish()
        self.transcript("signatureHelp", "textDocument/completion")

    def test_signature_overloads(self):
        self.env["DELAY_SIGNATURE"] = "1"
        self.begin()
        self.send(b"A(")
        self.expect(b"SIGNATURE")
        self.send(b"\x1b[110;3u")
        self.expect(b"OVERLOAD")
        self.send(b"x")
        self.expect(b"WAITING")
        self.assertIn("OVERLOAD", "".join("".join(row) for row in self.frames.rows.values()))
        self.file("resume-signature", b"")
        self.expect(b"OVERLOAD UPDATED")
        self.send(b"\x1b[112;3u")
        self.expect(b"SIGNATURE")
        self.send(b"\x03")
        until = time.monotonic() + 5
        while "SIGNATURE" in "".join("".join(row) for row in self.frames.rows.values()):
            self.read(until - time.monotonic())
        # Ctrl-C hides the popup, but a new edit retriggers the session.
        self.send(b"y")
        self.expect(b"SIGNATURE")
        self.send(b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "pr(xy)\n")
        self.transcript("signatureHelp")

    def test_signature_help(self):
        self.begin()
        self.send(b"A(")
        self.expect(b"SIGNATURE")
        self.send(b"value)\x1b[27u:wq\r")
        self.finish()
        self.transcript("signatureHelp")
        self.assertEqual(self.source.read_text(), "pr(value)\n")

    def insert_replace(self, replace, preview):
        self.env["INSERT_REPLACE"] = "1"
        self.source.write_text("prEnd\n")
        config = (f"[editor]\ncompletion-replace={str(replace).lower()}\n"
                  f"preview-completion-insert={str(preview).lower()}\n")
        self.file("config/helix/config.toml", config.encode())
        self.begin()
        self.send(b"lli\x18")
        self.expect(b"function")
        self.send(b"\x0e")
        while b"PREVIEWDOC" not in terminal.CSI.sub(b"", self.data):
            self.read(1)
        self.assertEqual(b"SUGGESTED" in terminal.CSI.sub(b"", self.data), preview)
        self.data = b""
        self.send(b"\x03\x18")
        self.expect(b"function")
        self.send(b"\x0e\r\x1b[27u:wq\r")
        self.finish()
        expected = "SUGGESTED\n" if replace else "SUGGESTEDEnd\n"
        self.assertEqual(self.source.read_text(), expected)
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("didChange main.rs"), 1, log)

    def held_completion(self, keys, expected, cancelled, tail=b"", initial=b"A"):
        self.env["HOLD_COMPLETION"] = "1"
        self.env["TEST_SNIPPET"] = "print()"
        self.file("config/helix/config.toml", b'[editor]\nauto-completion=false\n'
                  b'[keys.insert]\nz=["normal_mode","insert_mode"]\n')
        self.begin()
        self.send(initial + b"\x18")
        self.expect(b"WAITING")
        self.send(keys)
        self.expect(b"\x1b[?2026l")
        # Release only after a frame containing the intervening keypress.
        # The peer deliberately replies even to a cancelled request.
        self.file("release")
        self.expect(b"DONE")
        self.send(b"\x0e\r\x1b[27u" + tail + b":wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), expected)
        self.transcript("textDocument/completion")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("textDocument/completion"), 1, log)
        # Signature help may also be cancelled while accepting an item.
        self.assertEqual("cancelled completion" in log, cancelled, log)

    def test_completion_after_motion(self):
        self.held_completion(b"\x1b[D", "pn\nr\n", True)

    def test_completion_after_round_trip(self):
        self.held_completion(b"\x1b[D\x1b[C", "prn\n\n", True)

    def test_completion_after_reentry(self):
        self.held_completion(b"z", "prn\n\n", True)

    def test_completion_removed_trigger(self):
        self.held_completion(b"\x7f", "pn\n\n", True)

    def test_completion_before_response(self):
        self.held_completion(b"in", "print()\n", False)

    def test_completion_before_response_backspace(self):
        self.held_completion(b"i\x7f", "print()\n", False)

    def test_completion_before_response_utf16(self):
        self.held_completion("🙂".encode(), "print()\n", False)

    def test_completion_before_response_undo(self):
        # The request sets the undo boundary. Filtering
        # keystrokes belong to the same change as the accepted item.
        self.held_completion(b"in", "pr\n", False, tail=b"u")

    def test_completion_before_response_undo_typed_prefix(self):
        self.source.write_text("\n")
        self.held_completion(b"i", "pr\n", False, tail=b"u", initial=b"ipr")

    def test_completion_before_response_redo(self):
        self.held_completion("🙂".encode(), "print()\n", False, tail=b"uU")

    def test_completion_filter_dot_many_cursors(self):
        self.source.write_text("pr\npr\nab\nab\n")
        self.held_completion(b"in", "print()\nprint()\naprint()ab\n\n", False,
                             tail=b"jj.", initial=b"%spr\ra")

    def test_completion_filter_dot_many_cursors_unicode(self):
        self.source.write_text("pr\npr\nab\nab\n")
        self.held_completion("🙂".encode(), "print()\nprint()\naprint(print()b\n\n", False,
                             tail=b";jj2.", initial=b"%spr\ra")

    def start_completion_group(self):
        self.env.pop("GOOSELIX_LSP", None)
        peer = Path(__file__).with_name("editor_peer.py").resolve()
        definitions = "".join(f"""
[language-server.{provider}]
command = "{sys.executable}"
args = ["-B", "{peer}"]
environment = {{ HOLD_COMPLETION = "{provider}" }}
""" for provider in ("first", "second"))
        config = '[[language]]\nname="rust"\nlanguage-servers=["first","second"]\n'
        self.file("config/helix/languages.toml", (config + definitions).encode())
        self.file("config/helix/config.toml", b'[editor]\nauto-completion=false\n')
        self.begin()
        log = self.root / "peer.log"
        deadline = time.monotonic() + 5
        while log.read_text().count("textDocument/didOpen main.rs") < 2:
            self.assertLess(time.monotonic(), deadline, log.read_text())
            time.sleep(0.005)

    def held_completion_group(self, select, expected):
        self.source.write_text("pr\npr\n")
        self.start_completion_group()
        log = self.root / "peer.log"
        self.send(b"%spr\ra\x18")
        deadline = time.monotonic() + 5
        while not (self.root / "first-replied").is_file():
            self.assertLess(time.monotonic(), deadline, log.read_text())
            time.sleep(0.005)
        # A UTF-8 response has arrived. Keep it while editing both
        # cursors and waiting for the UTF-16 response in the same group.
        self.send("🙂".encode())
        self.expect(b"\x1b[?2026l")
        self.file("release")
        self.expect(b"DONE")
        self.send(select + b"\r\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), (expected + "\n") * 2)
        self.transcript("textDocument/completion")
        self.assertEqual(log.read_text().count("textDocument/completion"), 2)

    def test_completion_between_providers_first(self):
        self.held_completion_group(b"\x0e\x0e", "printFirst")

    def test_completion_between_providers_second(self):
        self.held_completion_group(b"\x0e", "printSecond")

    def wait_completion_label(self, label):
        deadline = time.monotonic() + 5
        while not any(label in "".join(row) for row in self.frames.rows.values()):
            self.read(deadline - time.monotonic())
        self.data = b""

    def late_completion_provider(self, before, after, expected, refresh=True):
        self.start_completion_group()
        self.send(b"A\x18")
        # No response from the second provider until explicitly released.
        # The editor must publish and accept the first one's results.
        self.wait_completion_label("printFirst")
        if before:
            self.send(before)
            self.expect(b"\x1b[?2026l")
        self.file("release")
        self.expect(b"DONE")
        if refresh:
            self.wait_completion_label("printSecond")
        self.send(after + b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), expected)
        self.transcript("textDocument/completion")
        self.assertEqual((self.root / "peer.log").read_text().count("textDocument/completion"), 2)

    def test_completion_first_provider_accepted(self):
        self.late_completion_provider(b"\x0e\r", b"", "printFirst\n", False)

    def test_completion_provider_during_selection(self):
        self.late_completion_provider(b"\x0e", b"\r", "printSecond\n")

    def test_completion_provider_after_filter(self):
        self.late_completion_provider(b"i", b"\x0e\r", "printSecond\n")

    def test_completion_provider_after_motion(self):
        self.late_completion_provider(b"\x1b[D", b"\x0e\r", "pn\nr\n", False)

    def test_completion_provider_after_dismiss(self):
        self.late_completion_provider(b"\x03", b"\x0e\r", "prn\n\n", False)

    def path_before_provider(self, merge):
        self.env["HOLD_COMPLETION"] = "1"
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\nword-completion.enable=false\n")
        self.source.write_text("./\n")
        self.file("prince.ts")
        self.begin()
        self.send(b"A\x18")
        self.expect(b"WAITING")
        self.send(b"pri")
        self.wait_completion_label("prince.ts")
        if merge:
            self.file("release")
            self.expect(b"DONE")
            self.wait_completion_label("print")
            self.send(b"\x10\r")
        else:
            self.send(b"\x0e\r")
            self.wait_row("./prince.ts")
            self.file("release")
            self.expect(b"DONE")
        self.send(b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "./prince.ts\n")
        self.transcript("textDocument/completion")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("textDocument/completion"), 1, log)
        self.assertEqual("cancelled completion" in log, not merge, log)

    def test_completion_paths_before_provider(self):
        self.path_before_provider(False)

    def test_completion_paths_with_provider(self):
        self.path_before_provider(True)

    def test_completion_local_before_provider(self):
        self.env["HOLD_COMPLETION"] = "1"
        self.source.write_text("pr\nprintLocal\n")
        self.begin()
        self.send(b"A\x18")
        self.expect(b"WAITING")
        self.wait_completion_label("word")
        self.send(b"\x0e\r")
        self.wait_row("printLocal")
        self.file("release")
        self.expect(b"DONE")
        self.send(b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "printLocal\nprintLocal\n")
        self.transcript("textDocument/completion")

    def test_completion_new_request(self):
        self.env["HOLD_COMPLETION"] = "restart"
        self.begin()
        self.send(b"A\x18")
        self.expect(b"WAITING")
        self.send(b"\x18")
        self.expect(b"\x1b[?2026l")
        self.file("release")
        self.wait_completion_label("function")
        self.send(b"\x0e\r\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "fresh\n")
        self.transcript("textDocument/completion", "cancelled completion")
        self.assertEqual((self.root / "peer.log").read_text().count("textDocument/completion"), 2)

    def test_completion_after_document_switch(self):
        self.env["HOLD_COMPLETION"] = "1"
        self.begin()
        self.send(b"A\x18")
        self.expect(b"WAITING")
        self.send(b"\x1b[27u:open 'more text.rs'\rA")
        self.wait_row("more text.rs", "INS", row=22)
        self.file("release")
        # Messages from a background document are not displayed.
        log = self.root / "peer.log"
        deadline = time.monotonic() + 5
        while "cancelled completion" not in log.read_text():
            self.assertLess(time.monotonic(), deadline, log.read_text())
            time.sleep(0.005)
        self.send(b"\x0e\r\x1b[27u:wqa!\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "pr\n")
        self.assertEqual(self.other.read_text(), "pr();n\n\n")
        self.transcript("textDocument/completion", "cancelled completion")

    def test_completion_insert(self):
        self.insert_replace(False, True)

    def test_completion_replace(self):
        self.insert_replace(True, False)

    def refilter(self, case, key, expected):
        self.env["FILTER_ITEMS"] = case
        if case == "additional":
            self.source.write_text("pr next\n")
        self.begin()
        self.send(b"lli\x18" if case == "additional" else b"A\x18")
        self.expect(b"property")
        self.send(key)
        if case == "incomplete":
            self.expect(b"priorityResult")
        self.send(b"\x0e\r\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), expected)
        self.transcript("completion", "didChange")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("textDocument/completion"), 2 if case == "incomplete" else 1, log)

    def test_refilter_insert(self):
        self.refilter("insert", b"i", "printed\n")

    def test_refilter_backspace(self):
        self.refilter("backspace", b"\x7f", "peeked\n")

    def test_refilter_additional_edits(self):
        self.refilter("additional", b"i", "printed other\n")

    def test_refilter_incomplete(self):
        self.refilter("incomplete", b"i", "priority()\n")

    def repeat_completion(self, keys, expected):
        self.source.write_text("pr\npr\n")
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\n")
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e\r")
        self.expect(b"input")
        self.send(keys + b"\x1b[27uj.:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), expected)
        self.assertEqual((self.root / "peer.log").read_text().count("textDocument/completion"), 1)

    def test_repeat_completion(self):
        self.repeat_completion(b"value\t", "print(value)\nprint(input)value\n")

    def test_repeat_completion_modified_key(self):
        self.repeat_completion(b"\x0e", "print(n)\nprint(input)n\n")

    def test_snippet(self):
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e\r")
        self.expect(b"input")
        self.send(b"\t\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), "print(input)\n")

    def test_snippet_defaults(self):
        self.env["TEST_SNIPPET"] = "run($1, ${1:later}, ${TM_FILENAME:fallback})$0"
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e\r")
        self.expect(b"fallback")
        self.send(b"v\t\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), "run(v, v, fallback)\n")

    def snippet_keys(self, keys, expected, *, snippet="print(${1:ab},${2:b})$0", config="", error=False):
        self.env["TEST_SNIPPET"] = snippet
        self.file("config/helix/config.toml", (
            '[editor]\nauto-completion = false\n[keys.insert]\n'
            'C-k = "goto_next_tabstop"\nC-l = "goto_prev_tabstop"\n' + config
        ).encode())
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e\r" + keys)
        if error:
            self.expect(b"no snippet is currently active")
        self.send(b"x\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), expected + "\n")

    def test_snippet_adjacent_edits(self):
        self.source.write_text("prprpr\n")
        self.env["TEST_SNIPPET"] = "run(${1:ab},${2:b})$0"
        self.begin()
        self.send(b"%spr\r;a\x18")
        self.expect(b"function")
        self.send(b"\x0e\r")
        self.expect(b"run(ab,b)run(ab,b)run(ab,b)")
        self.send(b"\tx\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), "run(ab,x)run(ab,x)run(ab,x)\n")

    def test_snippet_reverse_direction(self):
        self.source.write_text("pr \n")
        self.env["TEST_SNIPPET"] = "print(${1:ab},${2:b})$0"
        self.begin()
        self.send(b"lli\x18")
        self.expect(b"function")
        self.send(b"\x0e\r")
        self.expect(b"print(ab,b)")
        # Shift-Tab inserts indentation at the original backward cursor.
        self.send(b"\x1b[Zx\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), "print(  xab,b) \n")

    def test_snippet_motion_cancels(self):
        # Crossing the right edge ends the snippet even after moving back.
        self.snippet_keys(b"\x1b[C" * 5 + b"\x1b[D" * 4 + b"\x0b", "print(abx,b)", error=True)

    def test_snippet_back_before_first(self):
        self.snippet_keys(b"\x0c\x0b", "print(axb,b)", error=True)

    def test_snippet_previous(self):
        self.snippet_keys(b"\x0b\x0c", "print(x,b)")

    def test_snippet_final_boundary(self):
        # A newly installed tabstop may sit on the following newline.
        self.snippet_keys(b"\x0b", "ax b ", snippet="a$2 b $1")

    def test_snippet_final_edit(self):
        self.snippet_keys(b"v\x0b", "a b vx", snippet="a$2 b $1", error=True)

    def test_snippet_tab_whitespace(self):
        self.snippet_keys(b"\t", "    x ", snippet="$1 $2")

    def test_snippet_tab_disabled(self):
        self.snippet_keys(b"\t", "print(a xb,b)", config="[editor.smart-tab]\nenable = false\n")

    def test_snippet_tab_override(self):
        self.snippet_keys(b"\t", "print(axb,b)", config='tab = "no_op"\n')

    def test_snippet_choice(self):
        # Tab should advance past the choice without selecting an option.
        self.snippet_keys(b"\t", "foo()x", snippet="foo(${1|bar,baz|})$0")

    def commit_completion(self, keys, expected, no_reply=False):
        self.env.update(RESOLVE_ITEM="1", DELAY_RESOLVE="1")
        if no_reply:
            self.env["NO_REPLY"] = "1"
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e" + keys + b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), expected)
        self.transcript("completion")
        log = (self.root / "peer.log").read_text()
        if keys != b"\x03":
            self.assertEqual(log.count("completionItem/resolve"), 1, log)
        if no_reply:
            self.assertIn("$/cancelRequest", log)

    def test_typed_completion_before_resolution(self):
        self.commit_completion(b"value\t", "resolved(value)\n")

    def test_escape_before_resolution(self):
        self.commit_completion(b"", "resolved(input)\n")

    def test_cancel_completion_preview(self):
        self.commit_completion(b"\x03", "pr\n")

    def test_completion_resolution_timeout(self):
        self.commit_completion(b"value\t", "print(value)\n", no_reply=True)

    def resolved_preview(self, navigate):
        self.env.update(RESOLVE_ITEM="1", DELAY_RESOLVE="1")
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e")
        self.expect(b"ITEMDOC")
        # Receiving the resolved metadata updates the documentation but
        # leaves the current temporary insertion unchanged.
        self.assertIn("print(input)", "".join(self.frames.rows[0]))
        if navigate:
            # Even wrapping to the same entry re-applies its preview.
            self.send(b"\x0e")
            self.expect(b"resolved(input)")
        self.send(b"\rvalue\t\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "resolved(value)\n")
        self.transcript("completionItem/resolve")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("completionItem/resolve"), 1, log)

    def test_completion_preserves_initial_preview(self):
        self.resolved_preview(False)

    def test_completion_updates_reselected_preview(self):
        self.resolved_preview(True)

    def test_rapid_completion_resolution(self):
        self.env["RESOLVE_ITEM"] = "rapid"
        self.begin()
        self.send(b"A\x18")
        self.expect(b"print0")
        self.send(b"\x0e\x0e")
        self.expect(b"DOCprint1")
        self.send(b"\r\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "print1\n")
        self.transcript("request: print1")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("completionItem/resolve"), 1, log)

    def complete_metadata(self, complete):
        self.env["RESOLVE_ITEM"] = "complete" if complete else "empty"
        self.source.write_text("pr\nhere\n")
        self.begin()
        self.send(b"A\x18")
        self.expect(b"print")
        self.send(b"\x0e")
        self.expect(b"BEFORE" if complete else b"ITEMDOC")
        self.send(b"\r\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "printed\nthere\n" if complete else "printed\nhere\n")
        self.transcript("textDocument/completion")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("completionItem/resolve"), 0 if complete else 1, log)

    def test_skip_complete_resolution(self):
        self.complete_metadata(True)

    def test_resolve_empty_additional_edits(self):
        self.complete_metadata(False)

    def test_delayed_completion_documentation(self):
        self.env["RESOLVE_ITEM"] = "1"
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e")
        self.expect(b"ITEMDOC")
        self.send(b"\rvalue\t\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(self.source.read_text(), "print(value)\n")
        self.transcript("completionItem/resolve")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("completionItem/resolve"), 1, log)

    def test_placeholder_replacement(self):
        self.begin()
        self.send(b"A\x18")
        self.expect(b"function")
        self.send(b"\x0e\r")
        self.expect(b"input")
        self.send(b"value\t!\x1b[27u:wq\r")
        self.finish()
        self.transcript("completion", "didChange")
        self.assertEqual(self.source.read_text(), "print(value)!\n")

    def shown(self, mode):
        self.env["SHOW_DOCUMENT"] = mode
        self.other.write_text("💡 pr(x)\n")
        self.begin()
        self.send(b" k")
        self.expect(b"Display the argument")
        deadline = time.monotonic() + 4
        while "DOCUMENT-REPLIED" not in (self.root / "peer.log").read_text():
            self.assertLess(time.monotonic(), deadline, (self.root / "peer.log").read_text())
            time.sleep(0.01)

    def test_show_document_background(self):
        self.shown("background")
        self.send(b"\x1b[27u:bn\r")
        self.expect(b"more text.rs")
        self.send(b"d:wqa!\r")
        self.finish()
        self.assertEqual(self.other.read_text(), "💡 (x)\n")
        self.assertEqual(self.source.read_text(), "pr\n")
        self.transcript("reply:display")

    def test_show_document_take_focus(self):
        self.shown("focus")
        self.send(b"\x1b[27ud:wqa!\r")
        self.finish()
        self.assertEqual(self.other.read_text(), "💡 (x)\n")
        self.assertEqual(self.source.read_text(), "pr\n")
        self.transcript("reply:display")

    def test_show_document_rejected(self):
        self.shown("directory")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()
        self.transcript("reply:display")

    def test_show_document_external(self):
        self.isolate_openers()
        (self.root / "python3").symlink_to(sys.executable)
        # Delay the desktop handoff until the editor has exited. The
        # protocol reply acknowledges scheduling the opener.
        self.file("xdg-open", b"""#!/bin/sh
i=0
while [ ! -f proceed ] && [ "$i" -lt 500 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
done
printf "%s\\n" "$@" > opened
""").chmod(0o755)
        self.shown("external")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()
        self.assertFalse((self.root / "opened").exists())
        self.file("proceed")
        deadline = time.monotonic() + 5
        result = self.root / "opened"
        while time.monotonic() < deadline and (not result.exists() or not result.stat().st_size):
            time.sleep(0.01)
        self.assertEqual(result.read_text(), "https://example.invalid/foo?name=a%20b#frag\n")
        self.transcript("reply:display")

    def test_deferred_document_links(self):
        self.env["LINK_RESOLVE"] = "1"
        self.file("renamed helper.rs", b"deferred target\n")
        self.begin()
        self.send(b"gf")
        self.expect(b"more text.rs")
        self.expect(b"deferred target")
        self.send(b":qa!\r")
        self.finish()
        self.transcript("didOpen more%20text.rs", "didOpen renamed%20helper.rs")
        log = (self.root / "peer.log").read_text()
        self.assertEqual(log.count("documentLink/resolve"), 1)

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
