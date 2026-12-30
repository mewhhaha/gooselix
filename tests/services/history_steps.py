"""Verify composed undo and redo notifications to an incremental language server."""

import argparse
from hashlib import sha256
import json
from pathlib import Path
import tempfile

from provider_reference import editors, fixture, session
from transactions import run_peer


ESC = b"\x1b[27u"
SAMPLE = "💡foo | foo\r\nunchanged\r\n日foo..foo\r\n"
CASES = [
    [b"%sfoo\riX" + ESC, "i😃".encode() + ESC, b"2u", b"2U"],
    [b"%sfoo\rd", "iλ".encode() + ESC, b"2u", b"2U"],
    [b"ggliA" + ESC, b"geAB" + ESC, b"2u", b"2U"],
    [b"%sfoo\riX" + ESC, b"u", b"rY", b":earlier 2\r", b":later 2\r"],
]
EXPECTED = "cc874697d6bc9e3937061102d649ed7035196c8b272c2fe03e347ed7f62a5daf"


def check(exe, commands, encoding):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        file = fixture(base, __file__, SAMPLE, encoding, editor="[editor]\nauto-completion=false\n")
        steps = [(cmd, 6, f"TX{i}".encode()) for i, cmd in enumerate(commands, 1)]
        steps += [(b":w\r", 6, b"TXSAVED"), (b":q\r", 6, None)]
        session(exe, file, steps, b"TXREADY", status_row=True)
        events = [json.loads(line) for line in (base / "transactions.log").read_text().splitlines()]
        assert len(events) == len(commands), (exe, commands, events)
        assert events[-1]["text"].encode() == file.read_bytes(), (exe, commands)
        return events


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server")
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    if args.server:
        with Path("transactions.log").open("a") as out:
            run_peer(out, args.server)
        return
    results = []
    for encoding in ("utf-8", "utf-16-le", "utf-32-le"):
        for commands in CASES:
            pair = [check(exe, commands, encoding) for exe in editors(args.reference)]
            assert pair[0] == pair[-1], (encoding, commands, pair)
            results.append(pair[-1])
    data = json.dumps(results, sort_keys=True).encode()
    assert sha256(data).hexdigest() == EXPECTED, sha256(data).hexdigest()
    print(f"{len(results)} incremental history sessions passed")


if __name__ == "__main__":
    main()
