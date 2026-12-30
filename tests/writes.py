"""Run asynchronous writer tests using an isolated filesystem and config."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="gooselix-writes-") as directory:
    env = dict(HOME=directory, PATH=os.environ["PATH"], GOOSELIX_WRITER_TEST=directory)
    runner = Path(os.environ.get("GOOSELIX_WRITER_BIN", ROOT / "build/test_writer")).absolute()
    subprocess.run([runner, "--allow-files", "/", "--allow-env", "*", "--"], cwd=directory,
                   env=env, stdin=subprocess.DEVNULL, check=True, timeout=30)
    assert sorted(p.name for p in Path(directory).iterdir()) == ["first.txt", "second.txt"]
