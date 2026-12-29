#!/usr/bin/env python3
"""A local language server fixture for editor.py."""
import sys
import traceback
from pathlib import Path

from peer import read, write


def span():
    return dict(start=dict(line=0, character=0), end=dict(line=0, character=2))


def run(log):
    uri = (Path.cwd() / "main.rs").as_uri()
    other = (Path.cwd() / "more text.rs").as_uri()
    while message := read():
        method = message.get("method")
        p = message.get("params")
        print(method, file=log, flush=True)
        result = None
        if method == "initialize":
            result = dict(capabilities=dict(textDocumentSync=dict(change=1, save=True),
                                             hoverProvider=True, documentLinkProvider={},
                                             renameProvider=dict(prepareProvider=True),
                                             completionProvider={}))
        elif method == "textDocument/didOpen":
            if p["textDocument"]["uri"] == uri:
                write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                           params=dict(uri=uri, diagnostics=[
                               dict(range=span(), severity=2, message="Rename this call")])))
            continue
        elif method == "textDocument/documentLink":
            result = [dict(range=span(), target=other)] if p["textDocument"]["uri"] == uri else []
        elif method == "textDocument/hover":
            result = dict(contents="Display the argument")
        elif method == "textDocument/prepareRename":
            result = dict(range=span(), placeholder="oldName")
        elif method == "textDocument/rename":
            assert p["newName"] == "newName", p
            result = dict(changes={uri: [dict(range=span(), newText="newName")],
                                   other: [dict(range=span(), newText="newName")]})
        elif method == "textDocument/completion":
            assert p["position"] == span()["end"], p
            result = [dict(label="print", kind=3, insertTextFormat=2,
                           textEdit=dict(range=span(), newText="print(${1:input})$0"))]
        elif method == "exit":
            return
        elif "id" not in message:
            continue
        write(dict(jsonrpc="2.0", id=message["id"], result=result))
        if method == "textDocument/documentLink":
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="Peer ready")))


if __name__ == "__main__":
    with open("peer.log", "a") as out:
        try:
            run(out)
        except Exception:
            traceback.print_exc(file=out)
            sys.exit(1)
