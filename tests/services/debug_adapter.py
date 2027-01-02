#!/usr/bin/env python3
"""Exercise delayed and out-of-order DAP events over stdio."""
import itertools
import os
from pathlib import Path
import traceback

from peer import read, write

seq = itertools.count(1)
root = Path(os.environ["GOOSE_HELIX_TEST_REPOSITORY"])
source = str(root / "💡 test.rs")
logs = root / ".git" / "dap.log"


def send(**fields):
    write({"seq": next(seq), **fields}, fragment=True)


def event(name, **body):
    send(type="event", event=name, body=body)


def reply(request, **body):
    send(type="response", command=request["command"], request_seq=request["seq"],
         success=True, body=body)


def server():
    launch = delayed = None
    frame_scopes = 0
    batch = []
    while message := read():
        if message["type"] == "response":
            assert message["command"] == "runInTerminal" and message["success"], message
            assert message["body"]["processId"] > 0
            event("initialized")
            continue
        assert message["type"] == "request", message
        command, p = message["command"], message.get("arguments", {})
        with logs.open("a") as out:
            print(command, file=out)
        if command == "initialize":
            assert p["linesStartAt1"] and p["columnsStartAt1"]
            assert p["adapterID"] == "lldb-dap"
            assert p["supportsRunInTerminalRequest"] == ("GOOSE_HELIX_TEST_TERMINAL" in os.environ)
            reply(message, supportsTerminateRequest=True, supportsRestartRequest=True,
                  supportsConfigurationDoneRequest=True, supportsLogPoints=True,
                  supportsConditionalBreakpoints=True,
                  exceptionBreakpointFilters=[{"filter": "all", "label": "All"}])
        elif command == "launch":
            assert p["program"] == source and p["cwd"] == str(root), p
            launch = message
            if "GOOSE_HELIX_TEST_TERMINAL" in os.environ:
                send(type="request", command="runInTerminal",
                     arguments=dict(kind="external", cwd=str(root),
                                    args=["test program", "$HOME", "literal *"]))
            else:
                event("initialized")
        elif command == "setBreakpoints":
            assert p["source"]["path"] == source
            if p["breakpoints"]:
                assert p["breakpoints"] == [{"line": 2, "condition": "x > 0", "logMessage": "x={x}"}]
                reply(message, breakpoints=[{"verified": True, "line": 2, "id": 99}])
            else:
                reply(message, breakpoints=[])
        elif command == "configurationDone":
            reply(message)
            reply(launch)
            event("progressStart", progressId="abc", title="Building")
            event("progressUpdate", progressId="abc", percentage=60)
            event("progressEnd", progressId="abc")
            event("output", category="console", output="Started\n")
            event("stopped", threadId=11, reason="breakpoint")
        elif command == "stackTrace":
            assert p["threadId"] in (11, 12)
            reply(message, stackFrames=[
                {"id": 101, "name": "inner", "source": {"path": source}, "line": 2, "column": 1},
                {"id": 102, "name": "main", "source": {"path": source}, "line": 1, "column": 4},
            ])
        elif command == "threads":
            reply(message, threads=[{"name": "main", "id": 11}, {"name": "second", "id": 12}])
        elif command == "scopes":
            assert p["frameId"] == 101
            frame_scopes += 1
            if frame_scopes == 1:
                reply(message, scopes=[{"name": "Locals", "variablesReference": 9, "expensive": False}])
            else:
                reply(message, scopes=[dict(name=f"group{i}", variablesReference=i, expensive=i == 25)
                                       for i in range(20, 29)])
        elif command == "variables":
            if frame_scopes == 2:
                ref = p["variablesReference"]
                batch.append(message)
                assert len(batch) <= 4 and ref in range(20, 29), batch
                if len(batch) == 4 or ref == 28:
                    for item in reversed(batch):
                        i = item["arguments"]["variablesReference"]
                        if i == 22:
                            send(type="response", command="variables", request_seq=item["seq"],
                                 success=False, message="scope unavailable")
                        else:
                            reply(item, variables=[dict(name="n", value=str(i), variablesReference=0)])
                    batch.clear()
            elif p["variablesReference"] == 9:
                reply(message, variables=[{"name": "values", "type": "list", "value": "[42]", "variablesReference": 10}])
            else:
                assert p["variablesReference"] == 10
                reply(message, variables=[{"name": "0", "type": "int", "value": "42", "variablesReference": 0}])
        elif command == "evaluate":
            assert p["frameId"] == 101
            if p["expression"] == "stale":
                delayed = message
            else:
                assert p["expression"] == "x * 2"
                reply(message, result="84", variablesReference=0)
        elif command == "setExceptionBreakpoints":
            assert p["filters"] in (["all"], [])
            reply(message)
        elif command in ("next", "stepIn", "stepOut", "continue", "restart"):
            if command == "restart":
                assert p == launch["arguments"], (p, launch)
            else:
                assert p["threadId"] in (11, 12)
            reply(message)
            if delayed:
                reply(delayed, result="Invalidated evaluation")
                delayed = None
            event("continued", threadId=12)
            if command != "continue":
                event("stopped", reason="step", threadId=12)
        elif command == "pause":
            assert p["threadId"] == 11
            reply(message)
            event("stopped", reason="pause", threadId=11)
        elif command == "terminate":
            assert p == {"restart": False}
            reply(message)
            event("terminated")
        elif command == "disconnect":
            reply(message)
            return
        else:
            raise AssertionError(message)


if __name__ == "__main__":
    try:
        server()
    except Exception:
        with logs.open("a") as out:
            traceback.print_exc(file=out)
        raise
