"""Optional integration check against a real python-lsp-server installation."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()


def main():
    executable = shutil.which("pylsp")
    if not executable:
        raise SystemExit("Install python-lsp-server and put pylsp on PATH")
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "main.py"
        path.write_text('def identity(x):\n    """Return argument unchanged."""\n'
                        '    return x\n\nidentity(42)\n')
        env = dict(os.environ, GOOSE_HELIX_LSP=executable, GOOSE_HELIX_TEST_PYLSP=str(path),
                   XDG_CONFIG_HOME=directory, XDG_CACHE_HOME=directory,
                   PYTHONDONTWRITEBYTECODE="1")
        subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--"],
                       cwd=ROOT, env=env, check=True, timeout=30)


if __name__ == "__main__":
    main()
