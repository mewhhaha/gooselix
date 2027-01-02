#!/usr/bin/env python3
"""Exercise pull diagnostics on two files sharing a live server."""
import os
from pathlib import Path
import subprocess
import tempfile
import traceback

from peer import read, write

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()


def server(log):
    versions = {}
    counts = {"first.rs": 0, "second.rs": 0}
    ids = {}
    pending = None
    refresh = False

    def send(**params):
        write(dict(jsonrpc="2.0", **params))

    def reply(result):
        send(id=message["id"], result=result)

    def report(token, text=None):
        ids[uri] = token
        if text is None:
            reply(dict(kind="unchanged", resultId=token))
        else:
            span = dict(start=dict(line=0, character=0), end=dict(line=0, character=1))
            reply(dict(kind="full", resultId=token, items=[dict(range=span, message=text)]))

    while message := read():
        method = message.get("method")
        p = message.get("params", {})
        doc = p.get("textDocument", {})
        uri = doc.get("uri")
        name = Path(uri).name if uri else ""
        print(method, name, file=log, flush=True)
        if method == "initialize":
            reply(dict(capabilities=dict(textDocumentSync=1, hoverProvider=True,
                                         diagnosticProvider=dict(identifier="lint",
                                                                 interFileDependencies=True,
                                                                 workspaceDiagnostics=False))))
        elif method == "textDocument/didOpen":
            versions[uri] = doc["version"]
        elif method == "textDocument/didChange":
            assert doc["version"] > versions[uri]
            versions[uri] = doc["version"]
        elif method == "textDocument/hover":
            send(id="refresh", method="workspace/diagnostic/refresh", params={})
            refresh = True
            reply(dict(contents="Refreshing"))
        elif method is None:
            # The new requests leave before the answer.
            assert message["id"] == "refresh" and message["result"] is None and counts["first.rs"] >= 2
        elif method == "textDocument/diagnostic":
            assert uri in versions
            assert p["identifier"] == "lint" and p.get("previousResultId") == ids.get(uri), p
            counts[name] += 1
            n = counts[name]
            if name == "first.rs":
                if n == 1:
                    report("original", "first")
                elif n == 2:
                    assert refresh
                    report("same")
                elif n == 3:
                    pending = message["id"]
                    send(method="window/showMessage", params=dict(type=3, message="Pull waiting"))
                elif n == 4:
                    assert pending is None
                    report("updated", "hidden")
                elif n == 5:
                    report("final")
                else:
                    raise AssertionError(message)
            elif n == 1:
                send(id=message["id"], error=dict(code=-32802, message="Retry",
                                                  data=dict(retriggerRequest=True)))
            elif n == 2:
                report("retry", "second")
            elif n == 3:
                report("workspace", "refreshed")
            elif n == 4:
                report("other", "dependent")
            else:
                raise AssertionError(message)
        elif method == "$/cancelRequest":
            assert pending and p["id"] == pending
            send(id=pending, result=dict(kind="full", resultId="stale", items=[]))
            pending = None
        elif method == "textDocument/didClose":
            del versions[uri]
        elif method == "shutdown":
            assert counts == {"first.rs": 5, "second.rs": 4}, counts
            reply(None)
        elif method == "exit":
            return
        elif method != "initialized":
            raise AssertionError(message)


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        path = Path(directory)
        for file in ("first.rs", "second.rs"):
            (path / file).write_text("disk\n")
        env = dict(os.environ, GOOSE_HELIX_LSP=str(Path(__file__).resolve()), XDG_CONFIG_HOME=directory,
                   GOOSE_HELIX_TEST_PULL=directory, PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--"],
                                env=env, cwd=ROOT, timeout=15)
        log = (path / "pull.log").read_text()
        assert "Traceback" not in log and log.splitlines()[-1].strip() == "exit", log
        assert log.count("$/cancelRequest") == 1, log
        result.check_returncode()


if __name__ == "__main__":
    if "GOOSE_HELIX_TEST_PULL" in os.environ:
        with (Path(os.environ["GOOSE_HELIX_TEST_PULL"]) / "pull.log").open("a") as out:
            try:
                server(out)
            except Exception:
                traceback.print_exc(file=out)
    else:
        main()
