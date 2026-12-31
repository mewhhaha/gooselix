"""Independent LSP workspaces, overlapping providers and debugger sessions."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import traceback

from peer import read, write
from variables import event, reply


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()


def expect_eof(name):
    # The server may wait for its input stream to close before exiting.
    assert sys.stdin.buffer.read(1) == b""
    (Path(os.environ["GOOSELIX_TEST_SESSIONS"]) / (name + ".eof")).touch()


def language(name, log):
    current = Path.cwd()
    uri = (current / "main.xyz").as_uri()
    text = None

    def send(result):
        write(dict(jsonrpc="2.0", id=message["id"], result=result))

    while message := read():
        method = message["method"]
        params = message.get("params") or {}
        print(method, file=log, flush=True)
        if method.startswith("textDocument/"):
            assert params["textDocument"]["uri"] == uri
        if method == "initialize":
            assert params["rootUri"] == current.as_uri()
            assert params["rootPath"] == str(current)
            assert params["workspaceFolders"] == [dict(uri=current.as_uri(), name=current.name)]
            send(dict(capabilities=dict(hoverProvider=True, completionProvider={}, textDocumentSync=dict(
                change=1, openClose=True, save=dict(includeText=True)))))
        elif method == "initialized":
            continue
        elif method == "textDocument/didOpen":
            assert text is None
            text = params["textDocument"]["text"]
        elif method == "textDocument/didChange":
            assert text is not None
            item, = params["contentChanges"]
            text = item["text"]
        elif method == "textDocument/didSave":
            assert text is not None and params["text"] == text
        elif method == "textDocument/hover":
            assert text is not None
            label = f"{current.name}/{name}/{len(text.encode())}"
            send(dict(contents=label))
        elif method == "textDocument/completion":
            assert name.startswith("peer")
            index = int(name[-1])
            send([dict(label=name, kind=16, tags=[1] if index % 2 else [],
                       documentation=f"Color code #00FF0{index}")])
        elif method == "textDocument/didClose":
            assert text is not None
            text = None
            if name == "peer1":
                # Simulate final work ahead of shutdown on a busy server.
                time.sleep(0.15)
        elif method == "shutdown":
            assert text is None
            if not name.startswith("peer"):
                send(None)
        elif method == "exit":
            if name == "peer2":
                expect_eof(name)
            # Simulate several hung servers that never answer Shutdown
            # or honor SIGTERM. The parent must reap the entire batch.
            if name in {"peer0", "peer3", "peer6"}:
                time.sleep(3)
            return
        else:
            raise AssertionError(message)


def debugger(index, log):
    while message := read():
        command = message["command"]
        print(command, file=log, flush=True)
        if command == "initialize":
            reply(message, supportsConfigurationDoneRequest=True)
        elif command == "launch":
            assert message["arguments"]["index"] == index
            reply(message)
            event("initialized")
        elif command == "configurationDone":
            reply(message)
            event("stopped", reason="breakpoint", threadId=100 + index)
        elif command == "stackTrace":
            assert message["arguments"]["threadId"] == 100 + index
            source = dict(path=str(Path.cwd() / "fan/main.xyz"))
            reply(message, stackFrames=[dict(id=200 + index, name=f"frame{index}", source=source,
                                             line=1, column=1)])
        elif command == "disconnect":
            assert message["arguments"]["terminateDebuggee"]
            reply(message)
            if index == 2:
                expect_eof("adapter2")
            if index in {1, 4}:
                time.sleep(3)
            return
        else:
            raise AssertionError(message)


def main():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        peer = str(Path(__file__).resolve())
        providers = [f"peer{i}" for i in range(7)]
        for name in ["fan", *(f"project{i}" for i in range(8))]:
            folder = root / name
            folder.mkdir()
            (folder / "ROOT").touch()
            (folder / "main.xyz").write_text("one\n")
        config = root / "helix/languages.toml"
        config.parent.mkdir()
        config.write_text(f"""
[[language]]
name = "roots"
scope = "source.roots"
file-types = []
roots = ["ROOT"]
language-servers = ["isolated"]

[[language]]
name = "fan"
scope = "source.fan"
file-types = []
roots = ["ROOT"]
language-servers = {json.dumps(providers)}
""" + "".join(f"""
[language-server.{name}]
command = {json.dumps(sys.executable)}
args = ["-B", {json.dumps(peer)}, "{name}"]
""" for name in ["isolated", *providers]))
        env = dict(os.environ, XDG_CONFIG_HOME=directory, GOOSELIX_TEST_SESSIONS=directory,
                   GOOSELIX_TEST_PEER=peer, GOOSELIX_TEST_PYTHON=sys.executable)
        env.pop("GOOSELIX_LSP", None)
        result = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--"],
                                env=env, cwd=ROOT, timeout=30)
        logs = {p.stem: p.read_text() for p in root.glob("*.log")}
        for name, text in logs.items():
            assert "Traceback" not in text, (name, text)
            assert text.endswith("disconnect\n" if name.startswith("adapter") else "shutdown\nexit\n"), (name, text)
            pid = int(name.split("-")[-1])
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            raise AssertionError(f"Child {name} survived shutdown")
        result.check_returncode()
        assert {file.stem for file in root.glob("*.eof")} == {"peer2", "adapter2"}
        assert len(logs) == 23, logs  # 8 roots + 1 reopened, 7 providers, 7 debuggers.
        assert sum("textDocument/didSave" in text for text in logs.values()) == 15, logs


if __name__ == "__main__":
    if len(sys.argv) == 1:
        main()
    else:
        directory = Path(os.environ["GOOSELIX_TEST_SESSIONS"])
        name = sys.argv[1]
        if name in {"peer0", "peer3", "peer6", "adapter1", "adapter4"}:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        with open(directory / f"{name}-{os.getpid()}.log", "a") as out:
            try:
                if name.startswith("adapter"):
                    debugger(int(name[7:]), out)
                else:
                    language(name, out)
            except Exception:
                traceback.print_exc(file=out)
                raise
