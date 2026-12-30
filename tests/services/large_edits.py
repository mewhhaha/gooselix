"""Workspace edits for tests/limits.py on a 16 MiB Wasm stack."""
from pathlib import Path
import sys
import traceback

from peer import read, write


MIB = 1024 * 1024


def change(name, count, text, lines=0):
    start = dict(line=0, character=0)
    end = dict(line=lines, character=count)
    return dict(textDocument=dict(uri=Path(name).absolute().as_uri(), version=None),
                edits=[dict(range=dict(start=start, end=end), newText=text)])


def workspace(case):
    edits = [dict(kind="create", uri=Path("created").absolute().as_uri()), change("main.rs", 2, "edited")]
    if case == "revisions":
        edits.extend([change("helper.txt", 3, "new"), change("more.txt", 3, "MORE"),
                      change("helper.txt", 3, "longer name"), change("main.rs", 6, "ok"),
                      change("helper.txt", 11, "final")])
    elif case == "file":
        edits.append(change("too-large.txt", 1, "X"))
    elif case == "growth":
        edits.append(change("helper.txt", 0, "X" * (5 * MIB)))
    elif case == "history":
        edits.append(change("helper.txt", 0, "X" * (9 * MIB) + "\n", lines=1))
    else:
        raise AssertionError(case)
    return dict(documentChanges=edits)


def run(case):
    while request := read():
        method = request.get("method")
        if method == "initialize":
            write(dict(jsonrpc="2.0", id=request["id"], result=dict(capabilities=dict(textDocumentSync=0))))
        elif method == "textDocument/didOpen":
            write(dict(jsonrpc="2.0", id=case, method="workspace/applyEdit", params=dict(edit=workspace(case))))
        elif method is None and request["id"] == case:
            result = request["result"]
            assert result["applied"] == (case == "revisions"), result
            if case == "file":
                assert result["failedChange"] == 2, result
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="ACK-" + case)))
        elif method == "exit":
            return
        elif "id" in request:
            write(dict(jsonrpc="2.0", id=request["id"], result=None))


if __name__ == "__main__":
    try:
        run(sys.argv[1])
    except Exception:
        Path("large-error").write_text(traceback.format_exc())
        raise
