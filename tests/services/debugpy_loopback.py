"""Optional integration test against a real debugpy adapter on loopback.

Install debugpy for the current Python, make build/test_services and run
python3 -B tests/services/debugpy_loopback.py from the repository root.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        path = Path(directory) / "main.py"
        path.write_text('x = 41\nx += 1\nprint(x)\n')
        host = "127.0.0.1"
        endpoints = Path(directory) / "adapter.json"
        params = dict(name="Test debugpy", type="python", request="launch",
                      console="internalConsole", program=str(path),
                      python=[sys.executable], justMyCode=True)
        env = dict(os.environ, GOOSE_HELIX_TEST_DAP_PATH=str(path),
                   PYTHONDONTWRITEBYTECODE="1")
        server = subprocess.Popen([sys.executable, "-B", "-m", "debugpy.adapter", "--host", host,
                                   "--port", "0"], cwd=directory,
                                  env=dict(env, DEBUGPY_ADAPTER_ENDPOINTS=str(endpoints)))
        try:
            # Attach to the actual bound listener. Explicit remote connections
            # fail promptly if the address is not serving yet.
            deadline = time.monotonic() + 5
            while server.poll() is None and time.monotonic() < deadline:
                try:
                    client = json.loads(endpoints.read_text())["client"]
                    break
                except (FileNotFoundError, json.JSONDecodeError):
                    time.sleep(0.01)
            else:
                raise RuntimeError("debugpy failed to publish its listener address")
            assert client["host"] == host
            env["GOOSE_HELIX_TEST_DAP_ADDR"] = f"{host}:{client['port']} {json.dumps(params)}"
            subprocess.run([SERVICES, "--allow-files", "/",
                            "--allow-env", "*", "--"], cwd=ROOT, env=env,
                           check=True, timeout=30)
        finally:
            server.terminate()
            server.wait(timeout=10)


if __name__ == "__main__":
    main()
