"""Send exact on-save kinds and apply only matching CodeAction edits."""

import argparse
import json
from pathlib import Path
import tempfile

from peer import read, write
from provider_reference import editors, fixture, session


def serve():
    while packet := read():
        method = packet.get("method")
        if method == "initialize":
            result = {"capabilities": {"textDocumentSync": 1, "codeActionProvider": True}}
        elif method == "textDocument/didOpen":
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="KINDREADY")))
            continue
        elif method == "textDocument/codeAction":
            params = packet["params"]
            uri = params["textDocument"]["uri"]
            kind, = params["context"]["only"]
            with open("requested", "a") as out:
                print(json.dumps(kind), file=out)

            def action(text, **fields):
                start = dict(line=0, character=0)
                change = dict(range=dict(start=start, end=start), newText=text)
                return dict(title=text, edit=dict(changes={uri: [change]}), **fields)

            # A bare LSP Command can contain extra fields. Its command
            # name is a string, whereas an action can have a nested Command.
            result = [
                action("missing"),
                action("null", kind=None),
                action("command", kind=kind, command="no-op"),
                action("disabled", kind=kind, disabled=dict(reason="off")),
                action("unrelated", kind=kind + "other"),
                action("a", kind=kind),
                action("b", kind=kind + ".custom", command=dict(title="nested", command="no-op")),
            ]
        elif method == "exit":
            return
        elif "id" in packet:
            result = None
        else:
            continue
        write(dict(jsonrpc="2.0", id=packet["id"], result=result))


def check(exe, kinds):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        options = "code-actions-on-save = " + json.dumps(kinds, ensure_ascii=False)
        file = fixture(base, __file__, "word\n", language=options)
        steps = [(b"ix\x1b[27u:wq\r", 8, None)]
        session(exe, file, steps, b"KINDREADY")
        requested = base / "requested"
        got = [json.loads(row) for row in requested.read_text().splitlines()] if requested.exists() else []
        assert got == kinds, (exe, kinds, got)
        assert file.read_text() == "ba" * len(kinds) + "xword\n", (exe, kinds, file.read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", action="store_true")
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    if args.server:
        serve()
        return
    cases = [[], ["source.fixAll"], [""], ["a\0b"], ["", "a\nλ", "source.a", "source.a", "\0", ""]]
    for exe in editors(args.reference):
        for kinds in cases:
            check(exe, kinds)
        print(f"{len(cases)} on-save action sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
