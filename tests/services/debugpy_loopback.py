"""Optional integration test against a real debugpy adapter on loopback.

Install debugpy for the current Python, make build/test_services and run
python3 -B tests/services/debugpy_loopback.py from the repository root.
"""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        path = Path(directory) / "main.py"
        path.write_text('x = 41\nx += 1\nprint(x)\n')
        host = "127.0.0.1"
        with socket.socket() as sock:
            sock.bind((host, 0))
            port = sock.getsockname()[1]
        params = dict(name="Test debugpy", type="python", request="launch",
                      console="internalConsole", program=str(path),
                      python=[sys.executable], justMyCode=True)
        args = f"{host}:{port} {json.dumps(params)}"
        env = dict(os.environ, GOOSELIX_TEST_DAP_ADDR=args, GOOSELIX_TEST_DAP_PATH=str(path),
                   PYTHONDONTWRITEBYTECODE="1")
        server = subprocess.Popen([sys.executable, "-B", "-m", "debugpy.adapter", "--host", host,
                                   "--port", str(port)], cwd=directory, env=env)
        try:
            subprocess.run([SERVICES, "--allow-files", "/",
                            "--allow-env", "*", "--"], cwd=ROOT, env=env,
                           check=True, timeout=30)
        finally:
            server.terminate()
            server.wait(timeout=10)


if __name__ == "__main__":
    main()
