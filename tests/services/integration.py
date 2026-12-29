"""Exercise the services against a temporary Git repository and stdio peers."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def repository(path):
    def git(*args):
        subprocess.run(["git", *args], cwd=path, check=True, stdout=subprocess.PIPE)

    git("init", "--initial-branch=main")
    git("config", "user.name", "Gooselix tests")
    git("config", "user.email", "test@example.invalid")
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


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        root = Path(directory)
        repository(root)
        (root / "💡 test.rs").write_text("💡 pr\npr\n")
        (root / "second.rs").write_text("💡 pr\n")
        env = dict(os.environ, GOOSELIX_TEST_REPOSITORY=directory,
                   GOOSELIX_LSP=str(ROOT / "tests/services/language_server.py"),
                   GOOSELIX_DAP=str(ROOT / "tests/services/debug_adapter.py"),
                   PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run([ROOT / "build/test_services", "--allow-files", "/",
                                 "--allow-env", "*", "--"], cwd=ROOT, env=env,
                                timeout=30)
        logs = root / ".git" / "lsp.log"
        transcript = logs.read_text() if logs.exists() else ""
        if result.returncode:
            print(transcript)
            debug = root / ".git" / "dap.log"
            if debug.exists():
                print(debug.read_text())
            result.check_returncode()
        for expected in ("reply:configuration", "reply:workspace", "reply:300", "reply:prompt",
                         "$/cancelRequest", "workspace/didChangeWatchedFiles", "shutdown", "exit"):
            assert expected in transcript, (expected, transcript)
        assert "Traceback" not in transcript, transcript
        debug = (root / ".git" / "dap.log").read_text()
        assert "Traceback" not in debug and debug.endswith("disconnect\n"), debug


if __name__ == "__main__":
    main()
