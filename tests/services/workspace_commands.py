"""Verify language-server names and workspace command arguments on the wire."""

import argparse
import json
from pathlib import Path
import tempfile

from peer import read, write
from provider_reference import editors, fixture, session

SERVER = "test server"
COMPLETIONS = {"linebreak": "linebreak\nname", "return": "return\rname", "nultest": "nultest\0name",
               "tabjob": "tabjob\tname", "percent": "percent%name", "talk": "talk's name"}
COMMANDS = [*COMPLETIONS.values(), "refresh", "run fix", "quote's name", "-dash", "β"]


def message(text):
    write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message=text)))


def serve(log):
    def record(data):
        with log.open("a") as out:
            print(json.dumps(data), file=out)
        return len(log.read_text().splitlines())

    while packet := read():
        method = packet.get("method")
        if method == "initialize":
            result = {"capabilities": {"textDocumentSync": 1,
                                       "executeCommandProvider": {"commands": COMMANDS}}}
        elif method == "textDocument/didOpen":
            message(f"OPENED{record('open')}")
            continue
        elif method == "workspace/executeCommand":
            count = record(packet["params"])
            write(dict(jsonrpc="2.0", id=packet["id"], result=None))
            message(f"RECEIVED{count}")
            continue
        elif method == "exit":
            return
        elif "id" in packet:
            result = None
        else:
            continue
        write(dict(jsonrpc="2.0", id=packet["id"], result=result))


def invocations():
    for prefix, command in COMPLETIONS.items():
        yield prefix + "\t", command, []
    yield "'run fix' 10 true \"hello world\" [1, 2] {\"a\":\"x\"}", "run fix", [10, True, "hello world", [1, 2], {"a": "x"}]
    yield "'quote''s name'", "quote's name", []
    yield "run\\ fix [0]", "run fix", [[0]]
    yield '"%u{3b2}" false', "β", [False]
    yield "-- -dash null", "-dash", [None]
    yield "refresh", "refresh", []
    yield "refresh " + '{"a":1,"a":2}[]true', "refresh", [{"a": 2}, [], True]
    yield "refresh -0 1.2e31 18446744073709551615", "refresh", [-0.0, 1.2000000000000001e31, 18446744073709551615]


def check(exe, server=SERVER):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        log = base / "commands"
        file = fixture(base, __file__, "test\n", log, name=server)
        expected = ["open"]
        steps = []

        def send(command, status):
            steps.append((f":{command}\r".encode(), 5, status.encode() if status else None))

        for command in ("lsp-stop", "lsp-restart"):
            send(f"{command} 'invalid server'", f"'{command}': Unknown language server: invalid server")
            valid = "'test server' " if server == SERVER else ""
            unknown = "servers: , another name" if server else "server: another name"
            send(f"{command} {valid}'' 'another name'", f"'{command}': Unknown language {unknown}")
        send("lsp-workspace-command ''", "`` is not supported for any language server")
        send("lsp-workspace-command 'unknown command' 1", "`unknown command` is not supported for any language server")
        # Rejected streams must not send even their well-formed prefix.
        for raw, reason in [
            ("[1,]", "trailing comma at line 1 column 4"),
            ("1true", "trailing characters at line 1 column 2"),
            ("{} no", "expected ident at line 1 column 5"),
            ("1e9999999999999", "number out of range at line 1 column 12"),
            ('"\\uD800\\u12xZ"', "invalid escape at line 1 column 13"),
            ("true %u{a} [1", "EOF while parsing a list at line 2 column 3"),
        ]:
            send("lsp-workspace-command refresh " + raw,
                 "'lsp-workspace-command': failed to parse arguments: " + reason)
        for raw, name, args in invocations():
            expected.append({"command": name, "arguments": args})
            send("lsp-workspace-command " + raw, f"RECEIVED{len(expected)}")
        label = "'test server'" if server == SERVER else "special\t" if server else "''"
        send(f"lsp-stop {label}\r:lsp-workspace-command refresh", "`refresh` is not supported for any language server")
        expected.append("open")
        send(f"lsp-restart {label}", f"OPENED{len(expected)}")
        expected.append({"command": "refresh", "arguments": []})
        send("lsp-workspace-command refresh", f"RECEIVED{len(expected)}")
        send("q!", None)
        session(exe, file, steps, b"OPENED1", status_row=True)
        got = [json.loads(row) for row in log.read_text().splitlines()]
        assert got == expected, (exe, got, expected)
        print(f"{len(steps) - 1} language server command checks passed for {exe}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", type=Path)
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    if args.server:
        serve(args.server)
        return
    for server in [SERVER, "special\nserver\rname", "special\0server", ""]:
        for exe in editors(args.reference):
            check(exe, server)


if __name__ == "__main__":
    main()
