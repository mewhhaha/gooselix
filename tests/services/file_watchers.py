"""Replay a server's watcher registrations and inspect the notifications on disk edits."""

import argparse
import json
from pathlib import Path
import tempfile

from peer import read, write
from provider_reference import editors, fixture, session


METHOD = "workspace/didChangeWatchedFiles"
OTHER = "workspace/didCreateFiles"


def signal(message):
    write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message=message)))


def requests(root, mode):
    def register(key, *watchers):
        reg = dict(id=key, method=METHOD, registerOptions=dict(watchers=watchers))
        return "client/registerCapability", dict(registrations=[reg])

    pattern = dict(baseUri=dict(name="workspace", uri=root), pattern="*.probe")
    long_id = "λ" * 300
    if mode == "replace":
        yield register(long_id, dict(globPattern="**/*.other"))
        yield register(long_id, dict(globPattern=pattern, kind=2))
    elif mode == "malformed":
        yield register("", dict(globPattern="**/*.probe", kind=2))
        yield register("", dict(globPattern=pattern, kind=8))
    elif mode == "unregister":
        yield register(long_id, dict(globPattern="**", kind=7))
        yield "client/unregisterCapability", dict(unregisterations=[dict(id=long_id, method=METHOD)])
        yield register("new", dict(globPattern=pattern, kind=1))
    elif mode == "relative":
        yield register(long_id, dict(globPattern=dict(baseUri="untitled:test", pattern="*.probe")),
                       dict(globPattern=pattern, kind=2))
    else:
        yield register("all", dict(globPattern="**/*.probe"))


def serve(mode):
    received = 0
    pending = None
    while packet := read():
        method = packet.get("method")
        if method == "initialize":
            options = dict(filters=[dict(pattern=dict(glob="**/*.probe", matches="file"))])
            workspace = dict(fileOperations=dict(didCreate=options))
            result = dict(capabilities=dict(textDocumentSync=1, workspace=workspace))
        elif method == "textDocument/didOpen" and pending is None:
            uri = packet["params"]["textDocument"]["uri"]
            pending = requests(uri.rsplit("/", 1)[0] + "/", mode)
        elif method is None and packet.get("id") == "watch":
            assert "result" in packet, packet
        elif method in (METHOD, OTHER):
            with open("events", "a") as out:
                print(json.dumps([method, packet["params"]]), file=out)
            if method == METHOD:
                received += 1
                if received == (2 if mode in ("rename", "queued") else 1):
                    signal("OBSERVED")
            continue
        elif method == "exit":
            return
        elif "id" in packet:
            result = None
        else:
            continue
        if method == "textDocument/didOpen" or method is None:
            call = next(pending, None)
            if call:
                name, params = call
                write(dict(jsonrpc="2.0", id="watch", method=name, params=params))
            else:
                signal("ARMED")
        else:
            write(dict(jsonrpc="2.0", id=packet["id"], result=result))


def check(exe, mode):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        file = fixture(base, __file__, "word\n", mode)
        command = b"ix\x1b[27u:w\r"
        changes = [(file, 2)]
        if mode in ("new", "queued"):
            file.unlink()
            changes = [(file, 1)]
            if mode == "queued":
                command += b":w\r"
                changes.append((file, 2))
        elif mode == "link":
            file.rename(base / "target")
            file.symlink_to("target")
        elif mode == "dangling":
            file.unlink()
            file.symlink_to("target")
        elif mode == "save-as":
            command = b":w other.probe\r"
            changes = [(base / "other.probe", 1)]
        elif mode in ("rename", "unregister"):
            command = b":move ./other.probe\r"
            changes = [(base / "other.probe", 1)]
            if mode == "rename":
                changes.insert(0, (file, 3))
        elif mode == "reload":
            command = b":reload\r"
        steps = [(command, 6, b"OBSERVED"), (b":qa!\r", 5, None)]
        session(exe, file, steps, b"ARMED")
        got = [json.loads(row) for row in (base / "events").read_text().splitlines()]
        expected = [[METHOD, dict(changes=[dict(uri=path.as_uri(), type=kind)])] for path, kind in changes]
        assert got == expected, (exe, mode, got, expected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server")
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    if args.server:
        serve(args.server)
        return
    cases = ("existing", "new", "queued", "link", "dangling", "save-as", "rename", "reload", "unregister", "replace", "malformed", "relative")
    for exe in editors(args.reference):
        for mode in cases:
            check(exe, mode)
        print(f"{len(cases)} watched file sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
