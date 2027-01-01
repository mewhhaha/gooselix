"""Viewport and document scoped LSP annotations over a real stdio pipe."""
from pathlib import Path
import os
import sys
import traceback
from urllib.parse import unquote

from peer import read, write


def send(**fields):
    write({"jsonrpc": "2.0", **fields})


def pos(line, character):
    return {"line": line, "character": character}


def run(provider, log):
    texts = {}
    primary = provider == "primary"
    delayed = set()
    refreshed = False
    offsets = os.environ.get("CURSOR_OFFSETS")
    while message := read():
        method = message.get("method")
        p = message.get("params") or {}
        doc = p.get("textDocument", {})
        name = unquote(doc.get("uri", "").rsplit("/", 1)[-1])
        request = message.get("id")
        if method == "initialize":
            caps = p["capabilities"]
            if not offsets:
                assert caps["workspace"]["inlayHint"]["refreshSupport"]
            capabilities = {
                "textDocumentSync": 1, "positionEncoding": "utf-16" if primary else "utf-8",
                "inlayHintProvider": True, "colorProvider": True, "hoverProvider": primary,
                "documentHighlightProvider": primary,
            }
            if offsets:
                capabilities.update(positionEncoding=offsets, completionProvider={})
            send(id=request, result={"capabilities": capabilities})
        elif method == "textDocument/didOpen":
            texts[name] = doc["text"]
            if offsets:
                send(method="window/showMessage", params=dict(type=3, message="OFFSETSREADY"))
            else:
                print("open", name, file=log, flush=True)
        elif method == "textDocument/completion" and offsets:
            row, col = p["position"]["line"], p["position"]["character"]
            print("completion", row, col, file=log, flush=True)
            edit = dict(start=pos(row, col - 2), end=pos(row, col))
            extra = dict(start=pos(0, 0), end=pos(0, 0))
            send(id=request, result=[dict(label="printer", kind=3, textEdit=dict(range=edit, newText="printed"),
                                          additionalTextEdits=[dict(range=extra, newText="prefix ")])])
        elif method == "textDocument/didChange":
            texts[name] = p["contentChanges"][-1]["text"]
        elif method == "textDocument/didClose":
            del texts[name]
        elif method == "textDocument/documentHighlight":
            row, col = p["position"]["line"], p["position"]["character"]
            print("highlight", name, row, col, file=log, flush=True)
            a = 8 if col < 8 else 1
            send(id=request, result=[dict(range=dict(start=pos(i, a), end=pos(i, a + 4)))
                                     for i in [3, 0, 2, 1]])
        elif method == "textDocument/documentColor":
            print("color", name, file=log, flush=True)
            line = texts[name].splitlines()[0]
            a = line.index("#")
            b = len(line[:a].encode("utf-16-le" if primary else "utf-8")) // (2 if primary else 1)
            rgb = dict(red=int(primary), green=int(not primary), blue=0, alpha=1)
            send(id=request, result=[dict(range=dict(start=pos(0, b), end=pos(0, b + (7 if primary else 4))),
                                          color=rgb)])
        elif method == "textDocument/inlayHint":
            span = p["range"]
            a, b = span["start"]["line"], span["end"]["line"]
            print("hint", name, a, b, file=log, flush=True)
            assert name in texts and a <= b <= len(texts[name].splitlines())
            if a > 0 and not Path("respond").exists():
                delayed.add(request)
                send(method="window/showMessage", params=dict(type=3, message="WAITINGVIEW"))
                continue
            label = "MAIN" if name == "main.rs" else "OTHER"
            if not primary:
                label = "LOWER"
            if refreshed:
                label += "2"
            position = pos(max(0, b - 1) if a > 0 else 0, 0)
            send(id=request, result=[dict(position=position, kind=2, label=label, paddingRight=True),
                                     dict(position=position, kind=1, label=[{"value": "T:"}])])
        elif method == "$/cancelRequest" and p["id"] in delayed:
            delayed.remove(p["id"])
            print("cancel", name, file=log, flush=True)
            send(id=p["id"], result=[dict(position=pos(0, 0), label="STALE")])
            send(method="window/showMessage", params=dict(type=3, message="CANCELEDVIEW"))
        elif method == "textDocument/hover":
            refreshed = True
            send(id="refresh", method="workspace/inlayHint/refresh", params=None)
            send(id=request, result=None)
        elif method is None:
            assert request == "refresh"
            print("refreshed", file=log, flush=True)
        elif method == "shutdown":
            send(id=request, result=None)
        elif method == "exit":
            return


if __name__ == "__main__":
    with Path(sys.argv[1] + ".log").open("a") as log:
        try:
            run(sys.argv[1], log)
        except Exception:
            traceback.print_exc(file=log)
            raise
