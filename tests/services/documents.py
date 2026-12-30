#!/usr/bin/env python3
"""Check stable LSP document versions, incremental sync and hidden edits."""
import os
from pathlib import Path
import subprocess
import tempfile
import traceback

from peer import read, write


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()


def server(directory, log):
    first = (directory / "first.rs").as_uri()
    second = (directory / "second.rs").as_uri()
    docs = {}
    versions = {}

    def send(**params):
        write(dict(jsonrpc="2.0", **params))

    def reply(result):
        send(id=message["id"], result=result)

    def span(a, b):
        return dict(start=dict(line=0, character=a), end=dict(line=0, character=b))

    while message := read():
        method = message["method"]
        p = message.get("params", {})
        doc = p.get("textDocument", {})
        uri = doc.get("uri")
        print(method, Path(uri).name if uri else "", file=log, flush=True)
        if method == "initialize":
            reply(dict(capabilities=dict(positionEncoding="utf-16", renameProvider=True,
                                         hoverProvider=True, documentLinkProvider={},
                                         textDocumentSync=dict(change=2, save=dict(includeText=True)))))
        elif method == "textDocument/didOpen":
            assert uri not in docs
            docs[uri] = doc["text"]
            versions[uri] = doc["version"]
        elif method == "textDocument/didChange":
            assert uri == first and doc["version"] > versions[uri]
            change, = p["contentChanges"]
            if docs[uri] == "old\n":
                assert change == dict(range=span(0, 2), text="💡 unsave"), change
                docs[uri] = "💡 unsaved\n"
            else:
                assert docs[uri] == "💡 unsaved\n"
                assert change == dict(range=span(3, 10), text="other"), change
                docs[uri] = "💡 other\n"
            versions[uri] = doc["version"]
        elif method == "textDocument/documentLink":
            assert uri in docs
            if uri == first:
                target = span(2, 3) if docs[uri] == "old\n" else span(3, 8)
                reply([dict(range=target, target=second)])
            else:
                reply([dict(range=span(0, 1), target=first)])
        elif method == "$/cancelRequest":
            continue
        elif method == "textDocument/hover":
            assert uri in docs
            reply(dict(contents=", ".join(sorted(Path(key).name for key in docs))))
        elif method == "textDocument/rename":
            assert uri == second and docs[first] == "💡 unsaved\n"
            target = dict(uri=first, version=versions[first])
            edits = [dict(range=span(3, 10), newText=p["newName"])]
            reply(dict(documentChanges=[dict(textDocument=target, edits=edits)]))
        elif method == "textDocument/didSave":
            assert uri == first and p["text"] == docs[uri] == "💡 other\n"
            for delta, name in ((0, "current"), (-1, "stale")):
                send(method="textDocument/publishDiagnostics",
                     params=dict(uri=first, version=versions[first] + delta,
                                 diagnostics=[dict(range=span(3, 8), message=name)]))
        elif method == "textDocument/didClose":
            del docs[uri]
        elif method == "shutdown":
            assert not docs, docs
            reply(None)
        elif method == "exit":
            return
        elif method != "initialized":
            raise AssertionError(message)


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as root:
        path = Path(root)
        for file in ("first.rs", "second.rs", "extra.rs", "other.py"):
            (path / file).write_text("disk\n")
        env = dict(os.environ, GOOSELIX_LSP=str(Path(__file__).resolve()), XDG_CONFIG_HOME=root,
                   GOOSELIX_TEST_DOCUMENTS=root, PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--"],
                                env=env, cwd=ROOT, timeout=15)
        logs = [file.read_text() for file in path.glob("*.log")]
        assert len(logs) == 3 and all("Traceback" not in text for text in logs), logs
        assert all(text.splitlines()[-1].strip() == "exit" for text in logs), logs
        transcript = "\n".join(logs)
        assert transcript.count("didOpen first.rs") == 2, logs
        assert transcript.count("didOpen second.rs") == 2, logs
        assert transcript.count("didOpen other.py") == 1, logs
        assert transcript.count("didChange first.rs") == 2, logs
        assert transcript.count("didSave first.rs") == 1, logs
        assert transcript.count("documentLink first.rs") >= 2, logs
        result.check_returncode()


if __name__ == "__main__":
    if "GOOSELIX_TEST_DOCUMENTS" in os.environ:
        root = Path(os.environ["GOOSELIX_TEST_DOCUMENTS"])
        with open(root / f"{os.getpid()}.log", "a") as out:
            try:
                server(root, out)
            except Exception:
                traceback.print_exc(file=out)
    else:
        main()
