"""Exercise the services against a temporary Git repository and stdio peers."""
from concurrent.futures import ThreadPoolExecutor
import os
import json
import socket
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import child_adapter
import small_grammars
from cli import EXE
from review import Repo


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()


def repository(path):
    def git(*args):
        subprocess.run(["git", *args], cwd=path, check=True, stdout=subprocess.PIPE)

    git("init", "--initial-branch=main")
    git("config", "user.name", "goose-helix tests")
    git("config", "user.email", "test@example.invalid")
    git("config", "maintenance.auto", "false")
    git("config", "commit.gpgsign", "false")
    git("config", "core.autocrlf", "false")
    git("config", "core.hooksPath", "/dev/null")
    file = path / "sub" / "-file *.txt"
    file.parent.mkdir()
    file.write_text("base\n")
    git("add", ".")
    git("commit", "-m", "Shared baseline")
    git("switch", "--quiet", "-c", "feature")
    file.write_text("feature\n")
    (path / "added").write_text("only on feature\n")
    git("add", ".")
    git("commit", "-m", "Change on branch")
    file.write_text("staged\n")
    git("add", ".")
    file.write_text("working\n")
    (path / "untracked").write_text("not tracked\n")


def git_status():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        repo = Repo(directory, None, None)
        repo.init({"old": "one\ntwo\n", "other": "hello\n", "z": b"\x00x", "sub/path": "sub\n",
                   "partial": "partial", "staged": "old", "renamed": "line 1\nline 2\nline 3\n",
                   "rewrite": "rewrite\n", "ignored": "ignore\n"})
        repo.git("mv", "old", "second")
        (repo.root / "second").rename(repo.root / "twice")
        (repo.root / "other").rename(repo.root / "unstaged")
        (repo.root / "z").unlink()
        (repo.root / "sub/path").unlink()
        (repo.root / "renamed").rename(repo.root / "destination")
        repo.write("destination", "line 1\nline 2\nthird\n")
        repo.write("partial", "index")
        repo.write("staged", "new")
        repo.git("add", "partial", "staged")
        repo.write("partial", "worktree")
        repo.git("rm", "rewrite")
        repo.write("rewrite", "other\n")
        repo.write("pending", "untracked\n")
        repo.git("add", "--intent-to-add", "pending")
        repo.git("mv", "ignored", "newname")
        repo.write("newname", "more work\n")
        repo.write("other2", "fresh\n")
        # From helix-vcs's provider, preserving staged-only rows at the end.
        result = subprocess.check_output([SERVICES, "--allow-files", "/", "--allow-env", "*",
                                          "--", "--status", directory],
                                         cwd=repo.root, env=repo.env, timeout=15)
        assert result.splitlines() == [
            b"\trenamed\trenamed -> destination",
            b"renamed\tmodified\tignored -> newname",
            b"\tuntracked\tother2",
            b"modified\tmodified\tpartial",
            b"\tuntracked\tpending",
            b"deleted\tuntracked\trewrite",
            b"\tdeleted\tsub/path",
            b"renamed\trenamed\told -> second -> twice",
            b"\trenamed\tother -> unstaged",
            b"\tdeleted\tz",
            b"modified\t\tstaged",
        ], result


def main():
    git_status()
    with (tempfile.TemporaryDirectory(dir=ROOT / "build") as directory,
          tempfile.TemporaryDirectory(dir=ROOT / "build") as runtime):
        root = Path(directory)
        repository(root)
        small_grammars.build(EXE, Path(runtime))
        (root / "💡 test.rs").write_text("💡 pr\npr\n")
        (root / "second.rs").write_text("💡 pr\n")
        env = dict(os.environ, GOOSE_HELIX_TEST_REPOSITORY=directory, GOOSE_HELIX_RUNTIME=runtime,
                   GOOSE_HELIX_LSP=str(ROOT / "tests/services/language_server.py"),
                   GOOSE_HELIX_DAP=str(ROOT / "tests/services/debug_adapter.py"),
                   GOOSE_HELIX_TEST_TERMINAL=str(ROOT / "tests/services/terminal_recorder.py"),
                   GOOSE_HELIX_TEST_DAP_SPAWN=str(ROOT / "tests/services/spawned_adapter.py"),
                   PYTHONDONTWRITEBYTECODE="1")
        with socket.socket() as listener, ThreadPoolExecutor(1) as pool:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            listener.settimeout(10)
            host, port = listener.getsockname()
            env["GOOSE_HELIX_TEST_DAP_CHILD"] = f"{host}:{port} {{}}"
            child = pool.submit(child_adapter.run, listener)
            result = subprocess.run([SERVICES, "--allow-files", "/",
                                     "--allow-env", "*", "--"], cwd=ROOT, env=env,
                                    timeout=30)
            if result.returncode == 0:
                child.result(timeout=5)
        logs = root / ".git" / "lsp.log"
        transcript = logs.read_text() if logs.exists() else ""
        if result.returncode:
            start = root / ".git" / "spawned.log"
            if start.exists():
                print(start.read_text())
            print(transcript)
            debug = root / ".git" / "dap.log"
            if debug.exists():
                print(debug.read_text())
            result.check_returncode()
        for expected in ("reply:configuration", "reply:workspace", "reply:300", "reply:prompt",
                         "$/cancelRequest", "workspace/didChangeWatchedFiles", "workspace/didCreateFiles",
                         "workspace/didRenameFiles", "workspace/didDeleteFiles", "shutdown", "exit"):
            assert expected in transcript, (expected, transcript)
        assert "Traceback" not in transcript, transcript
        debug = (root / ".git" / "dap.log").read_text()
        assert "Traceback" not in debug and debug.endswith("disconnect\n"), debug
        spawned = root / ".git" / "spawned.log"
        deadline = time.monotonic() + 5
        while not (spawned.exists() and spawned.read_text()) and time.monotonic() < deadline:
            time.sleep(0.01)
        assert spawned.read_text() == "disconnected", spawned.read_text()
        argv = json.loads((root / ".git" / "terminal.json").read_text())
        assert argv == ["--test-terminal", "--", "test program", "$HOME", "literal *"], argv


if __name__ == "__main__":
    main()
