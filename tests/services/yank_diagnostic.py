"""Copy live language-server diagnostics to registers and a custom clipboard."""

import argparse
from pathlib import Path
import tempfile

from peer import read, write
from provider_reference import editors, fixture, session


def serve():
    while packet := read():
        method = packet.get("method")
        if method == "initialize":
            result = {"capabilities": {"textDocumentSync": 1}}
        elif method == "textDocument/didOpen":
            # Reverse the order and include messages that cannot be split
            # back into fragments at line breaks.
            items = []
            for col, message in [(6, "third"), (3, ""), (0, "first\nline")]:
                span = dict(start=dict(line=0, character=col), end=dict(line=0, character=col + 2))
                items.append(dict(range=span, severity=2, message=message, source="lint"))
            uri = packet["params"]["textDocument"]["uri"]
            write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                       params=dict(uri=uri, diagnostics=items)))
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="YANKREADY")))
            continue
        elif method == "exit":
            return
        elif "id" in packet:
            result = None
        else:
            continue
        write(dict(jsonrpc="2.0", id=packet["id"], result=result))


def yanks():
    for argument, register in ((" a", "a"), ("", "+"), (" +", "+"), (" λ", "λ")):
        yield [
            ("%:yank-diagnostic" + argument, "Yanked 3 diagnostics to register " + register),
            ('s\\w+\r"' + register + 'R:wq', None),
        ], "first\nline  third third\n", register == "+"
    yield [
        (":yank-diagnostic #", "'yank-diagnostic': Register # does not support writing"),
        (":yank-diagnostic ''", "'yank-diagnostic': Invalid register"),
        (":yank-diagnostic ab", "'yank-diagnostic': Invalid register ab"),
        (":yank-diagnostic a", "Yanked 1 diagnostic to register a"),
        # Only the second selection is primary. Its empty diagnostic
        # must still replace the value previously written to a.
        ("%s\\w+\r):yank-diagnostic a", "Yanked 1 diagnostic to register a"),
        (':echo "empty-%reg{a}-value"', "empty--value"),
        ("):yank-diagnostic λ", "Yanked 1 diagnostic to register λ"),
        (':echo "found-%reg{λ}-here"', "found-third-here"),
        ("):yank-diagnostic a", "'yank-diagnostic': No diagnostics under primary selection"),
        (":q!", None),
    ], "pr aa bb cc\n", False


def check(exe, commands, expected, clipboard):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        file = fixture(base, __file__, "pr aa bb cc\n", editor="""
[editor]
default-yank-register = "a"
[editor.clipboard-provider.custom]
yank = ["cat", ["saved"]]
paste = ["tee", ["saved"]]
""")
        steps = [(cmd.encode() + b"\r", 5, msg.encode() if msg else None) for cmd, msg in commands]
        session(exe, file, steps, b"YANKREADY", status_row=True)
        assert file.read_text() == expected, (exe, commands, file.read_text())
        saved = base / "saved"
        if clipboard:
            assert saved.read_bytes() == b"first\nline\n\nthird", (exe, saved.read_bytes())
        else:
            assert not saved.exists(), exe


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", action="store_true")
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    if args.server:
        serve()
        return
    cases = list(yanks())
    for exe in editors(args.reference):
        for case in cases:
            check(exe, *case)
        print(f"{len(cases)} diagnostic register sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
