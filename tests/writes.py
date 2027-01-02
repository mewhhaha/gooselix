"""Run asynchronous writer tests using an isolated filesystem and config."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="goose-helix-writes-") as directory:
    env = dict(HOME=directory, PATH=os.environ["PATH"], GOOSE_HELIX_WRITER_TEST=directory)
    runner = Path(os.environ.get("GOOSE_HELIX_WRITER_BIN", ROOT / "build/test_writer")).absolute()
    subprocess.run([runner, "--allow-files", "/", "--allow-env", "*", "--"], cwd=directory,
                   env=env, stdin=subprocess.DEVNULL, check=True, timeout=30)
    assert sorted(p.name for p in Path(directory).iterdir()) == ["first.txt", "second.txt"]
