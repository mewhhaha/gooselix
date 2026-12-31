"""LSP workspace folders, initialization races and global stop/restart."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import traceback

from peer import read, write


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()


def server(root, log):
    current = Path.cwd()
    mode = os.environ["GOOSELIX_TEST_WORKSPACE_MODE"]
    support = mode != "solo"
    notify = mode == "notify"
    folders = {}
    documents = set()
    hover = None

    def send(**params):
        write(dict(jsonrpc="2.0", **params))

    def folder(uri):
        return dict(uri=uri, name=uri.rsplit("/", 1)[-1])

    while message := read():
        method = message.get("method")
        p = message.get("params") or {}
        uri = p.get("textDocument", {}).get("uri")
        print(method or "reply", uri or "", file=log, flush=True)
        if method == "initialize":
            assert Path(p["rootPath"]) == current
            assert p["rootUri"] == (current.as_uri() if current != root else None)
            if current != root:
                folders[current.as_uri()] = folder(current.as_uri())
            assert p["workspaceFolders"] == list(folders.values()), p
            capabilities = dict(hoverProvider=True, textDocumentSync=1, workspace=dict(
                workspaceFolders=dict(supported=support, changeNotifications="folder-id" if notify else False)))
            send(id=message["id"], result=dict(capabilities=capabilities))
        elif method == "workspace/didChangeWorkspaceFolders":
            assert notify
            added = p["event"]["added"]
            removed = p["event"]["removed"]
            assert len(added) + len(removed) == 1
            if added:
                entry, = added
                assert entry == folder(entry["uri"]) and entry["uri"] not in folders
                folders[entry["uri"]] = entry
            else:
                entry, = removed
                assert entry == folders.pop(entry["uri"])
        elif method == "textDocument/didOpen":
            assert uri not in documents
            parent = uri.rsplit("/", 1)[0]
            if not support:
                assert current.as_uri() == parent
            if parent != root.as_uri():
                if not notify:
                    folders[parent] = folder(parent)
                assert parent in folders
            documents.add(uri)
        elif method == "textDocument/didClose":
            documents.remove(uri)
            if not notify:
                folders.pop(uri.rsplit("/", 1)[0], None)
        elif method == "textDocument/hover":
            assert uri in documents and hover is None
            hover = message["id"]
            send(id="query", method="workspace/workspaceFolders")
        elif method is None:
            sort_key = lambda entry: entry["uri"]
            assert message["id"] == "query" and sorted(message["result"], key=sort_key) == sorted(
                folders.values(), key=sort_key), (message, folders)
            names = ",".join(sorted(Path(key).name for key in documents))
            send(id=hover, result=dict(contents=names))
            hover = None
        elif method == "shutdown":
            assert not documents, documents
            send(id=message["id"], result=None)
        elif method == "exit":
            return
        elif method != "initialized":
            raise AssertionError(message)


def main():
    for mode in ("notify", "silent", "solo"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, file in (("alpha", "a.ws"), ("beta space", "b.ws"), ("gamma", "c.ws")):
                folder = root / name
                folder.mkdir()
                (folder / "ROOT").touch()
                (folder / file).write_text("one\n")
            (root / "d.ws").write_text("one\n")
            config = root / "helix/languages.toml"
            config.parent.mkdir()
            config.write_text(f"""
[[language]]
name = "roots"
scope = "source.roots"
file-types = []
roots = ["ROOT"]
language-servers = ["session"]

[language-server.session]
command = {json.dumps(sys.executable)}
args = ["-B", {json.dumps(str(Path(__file__).resolve()))}, "--server"]
""")
            env = dict(os.environ, XDG_CONFIG_HOME=directory, GOOSELIX_TEST_WORKSPACES=directory,
                       GOOSELIX_TEST_WORKSPACE_MODE=mode)
            env.pop("GOOSELIX_LSP", None)
            result = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--"],
                                    env=env, cwd=ROOT, timeout=20)
            logs = [file.read_text() for file in root.glob("*.log")]
            assert all("Traceback" not in text and text.endswith("exit \n") for text in logs), (mode, logs)
            assert len(logs) == (7 if mode == "solo" else 2), (mode, logs)
            result.check_returncode()


if __name__ == "__main__":
    if "--server" in sys.argv:
        directory = Path(os.environ["GOOSELIX_TEST_WORKSPACES"])
        with open(directory / f"{os.getpid()}.log", "a") as out:
            try:
                server(directory, out)
            except Exception:
                traceback.print_exc(file=out)
    else:
        main()
