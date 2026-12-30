"""Record the working directory and files seen by one language server."""
from pathlib import Path
import sys
import traceback
from urllib.parse import unquote, urlsplit

from peer import read, write


def run(label, log):
    current = Path.cwd()
    while message := read():
        method = message.get("method")
        p = message.get("params") or {}
        uri = p.get("textDocument", {}).get("uri")
        name = Path(unquote(urlsplit(uri).path)) if uri else None
        print(label, method, name.name if name else "", file=log, flush=True)
        if method == "initialize":
            assert Path(p["rootPath"]) == current and p["rootUri"] == current.as_uri(), p
            result = {"capabilities": {
                "textDocumentSync": {"openClose": True, "change": 1, "save": True},
                "hoverProvider": True,
                "workspace": {"workspaceFolders": {"supported": True, "changeNotifications": True}},
            }}
        elif method == "textDocument/didOpen":
            assert name.parent == current, (name, current)
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message=f"OPEN_{label}")))
            continue
        elif method == "textDocument/hover":
            result = {"contents": f"HOVER_{label}"}
        elif method == "shutdown":
            result = None
        elif method == "exit":
            return
        else:
            continue
        write(dict(jsonrpc="2.0", id=message["id"], result=result))


if __name__ == "__main__":
    with Path("trust.log").open("a") as log:
        try:
            run(sys.argv[1], log)
        except Exception:
            traceback.print_exc(file=log)
            raise
