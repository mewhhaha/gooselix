"""Check full-sync ordering and cancellation across blocked, partial writes."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import socket
import subprocess
import tempfile

from peer import read, write


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()


def receive(stream):
    def expect(method, request_id=None):
        msg = read(stream)
        assert msg and msg["jsonrpc"] == "2.0"
        assert msg["method"] == method, (msg["method"], method)
        assert msg.get("id") == request_id, (msg.get("id"), request_id)
        return msg["params"]

    def change(file, version, text):
        params = expect("textDocument/didChange")
        assert params["textDocument"] == {"uri": f"file:///{file}.rs", "version": version}
        assert params["contentChanges"] == [{"text": text}]

    expect("textDocument/didOpen")
    # UTF-8 crossing chunk boundaries plus every JSON control escape.
    original = "x" * 32767 + "🐈" + "".join(map(chr, range(128))) + "z" * 524288
    change("a", 0, original)
    change("a", 999, "a999")
    change("b", 1, "b1")
    expect("textDocument/hover", 2)  # 1 was canceled before it could be sent.
    change("a", 1001, "a1001")
    expect("textDocument/didSave")
    change("a", 1002, "")
    expect("textDocument/didClose")
    opened = expect("textDocument/didOpen")
    assert opened == {"textDocument": dict(uri="file:///a.rs", languageId="rust", version=1003, text=original)}
    saved = expect("textDocument/didSave")
    assert saved == {"textDocument": dict(uri="file:///a.rs"), "text": original}
    giant = "\x01" * (3 * 1024 * 1024) + "🐈\n"
    changed = expect("textDocument/didChange")
    assert changed["textDocument"] == {"uri": "file:///a.rs", "version": 1004}
    assert changed["contentChanges"] == [dict(
        range=dict(start=dict(line=0, character=0), end=dict(line=2, character=524402)),
        text=giant,
    )]
    opened = expect("textDocument/didOpen")
    assert opened == {"textDocument": dict(uri="file:///b.rs", languageId="rust", version=8, text=giant)}
    assert expect("textDocument/didClose") == {"textDocument": dict(uri="file:///a.rs")}
    # Partial writes must finish the frame before sending a cancellation.
    assert expect("workspace/symbol", 3) == {"query": "y" * 524288}
    assert expect("$/cancelRequest") == {"id": 3}
    expect("shutdown", 4)
    write({"jsonrpc": "2.0", "id": 4, "result": None}, stream=stream)


def main():
    with socket.socket() as listener, tempfile.TemporaryDirectory() as directory:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(10)
        with ThreadPoolExecutor(1) as pool:
            result = pool.submit(subprocess.run, [
                SERVICES, "--allow-files", "/", "--allow-env", "*", "--",
                "--transport", str(listener.getsockname()[1])], cwd=directory, timeout=35)
            sock, _ = listener.accept()
            with sock, sock.makefile("rwb") as stream:
                sock.settimeout(20)
                receive(stream)
            result.result().check_returncode()


if __name__ == "__main__":
    main()
