"""Check unchanged diagnostic sources after editing the published line."""

import argparse
import json
from pathlib import Path
import tempfile

from peer import read, write
from provider_reference import editors, fixture, session


def serve():
    published = False
    while packet := read():
        method = packet.get("method")
        if method == "initialize":
            result = {"capabilities": {"textDocumentSync": 1}}
        elif method in ("textDocument/didOpen", "textDocument/didChange"):
            if method == "textDocument/didChange":
                text = packet["params"]["contentChanges"][0]["text"]
                if text != "new abc\nold def\n" or published:
                    continue
                published = True
            span = dict(start=dict(line=0, character=4), end=dict(line=0, character=7))
            item = dict(range=span, message="problem", **json.loads(Path("source").read_text()))
            uri = packet["params"]["textDocument"]["uri"]
            write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                       params=dict(uri=uri, diagnostics=[item])))
            message = "REPEATED" if published else "DIAGNOSTICREADY"
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message=message)))
            continue
        elif method == "exit":
            return
        elif "id" in packet:
            result = None
        else:
            continue
        write(dict(jsonrpc="2.0", id=packet["id"], result=result))


def check(exe, fields, sources):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        (base / "source").write_text(json.dumps(fields))
        options = "persistent-diagnostic-sources = " + json.dumps(sources)
        file = fixture(base, __file__, "old def\n", language=options)
        steps = [(b"inew abc\r\x1b[27u", 5, b"REPEATED"), (b"gg]dcfixed\x1b[27u:wq\r", 5, None)]
        session(exe, file, steps, b"DIAGNOSTICREADY")
        mapped = fields.get("source") in sources
        expected = "new abc\nold fixed\n" if mapped else "new fixed\nold def\n"
        assert file.read_text() == expected, (exe, fields, sources, file.read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", action="store_true")
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    if args.server:
        serve()
        return
    cases = [
        ({"source": "a"}, ["a"]),
        ({"source": ""}, [""]),
        ({}, [""]),
        ({"source": None}, [""]),
        ({"source": ""}, []),
        ({"source": "a\0b"}, ["a\0b", "", "a\0b"]),
        ({"source": "a\0b"}, ["a", "b"]),
        ({"source": "a"}, ["a\0b"]),
        ({"source": "b"}, ["a\0b"]),
        ({"source": "\0"}, ["", "\0", ""]),
    ]
    for exe in editors(args.reference):
        for fields, sources in cases:
            check(exe, fields, sources)
        print(f"{len(cases)} persistent diagnostic sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
