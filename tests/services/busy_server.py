"""A language server for tests/stalls.py that answers every edit with a long
list of diagnostics, and a completion request with a long menu."""

from peer import read, write

DIAGNOSTICS, ITEMS = 5000, 20000


def main():
    rows = 1
    items = [dict(label=f"insert_{i}_{'abcdefgh'[i % 8:]}", kind=3, detail="fn(items: &mut Vec<T>) -> usize",
                  sortText=f"{i:06}") for i in range(ITEMS)]
    while request := read():
        method, params = request.get("method"), request.get("params")
        if method == "initialize":
            write(dict(jsonrpc="2.0", id=request["id"], result=dict(capabilities=dict(
                textDocumentSync=2, completionProvider=dict(triggerCharacters=["."]), inlayHintProvider=True))))
            continue
        if method == "textDocument/didOpen":
            rows = params["textDocument"]["text"].count("\n")
        if method in ("textDocument/didOpen", "textDocument/didChange"):
            step = max(1, rows // DIAGNOSTICS)
            found = [dict(range=dict(start=dict(line=line, character=0), end=dict(line=line, character=4)),
                          severity=1 + line % 4, source="busy", message=f"Something to say about line {line}")
                     for line in range(0, rows, step)]
            write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                       params=dict(uri=params["textDocument"]["uri"], diagnostics=found)))
        elif method == "textDocument/completion":
            write(dict(jsonrpc="2.0", id=request["id"], result=items))
        elif method == "textDocument/inlayHint":
            span = params["range"]
            lines = range(span["start"]["line"], min(rows, span["end"]["line"] + 1))
            write(dict(jsonrpc="2.0", id=request["id"],
                       result=[dict(position=dict(line=line, character=0), label=": usize") for line in lines]))
        elif method == "exit":
            return
        elif "id" in request and method:
            write(dict(jsonrpc="2.0", id=request["id"], result=None))


if __name__ == "__main__":
    main()
