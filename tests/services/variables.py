#!/usr/bin/env python3
"""Small stdio debug adapter shared by Rust and Goose PTY comparisons."""
import itertools
from pathlib import Path

from peer import read, write


sequence = itertools.count(100)


def send(**fields):
    write({"seq": next(sequence), **fields})


def reply(message, **body):
    send(type="response", command=message["command"], request_seq=message["seq"],
         success=True, body=body)


def event(name, **body):
    send(type="event", event=name, body=body)


def run():
    source = str(Path.cwd() / "main.rs")
    while message := read():
        command = message.get("command", "")
        args = message.get("arguments") or {}
        with Path("variables.log").open("a") as out:
            print(command, file=out)
        if command == "initialize":
            reply(message, supportsConfigurationDoneRequest=True)
        elif command in ("launch", "attach"):
            reply(message)
            event("initialized")
        elif command == "configurationDone":
            reply(message)
            event("stopped", reason="breakpoint", threadId=11, allThreadsStopped=True)
        elif command == "threads":
            reply(message, threads=[dict(id=11, name="main"), dict(id=12, name="worker")])
        elif command == "stackTrace":
            reply(message, stackFrames=[
                dict(id=11, name="inner", source=dict(path=source), line=2, column=1),
                dict(id=12, name="outer", source=dict(path=source), line=1, column=1)])
        elif command == "scopes":
            reply(message, scopes=[dict(name="Locals", variablesReference=21, expensive=False),
                                   dict(name="Globals", variablesReference=22, expensive=False)])
        elif command == "variables":
            if args["variablesReference"] == 21:
                reply(message, variables=[dict(name="counter", type="i32", value="42", variablesReference=0),
                                          dict(name="delta", value="4", variablesReference=0)])
            else:
                reply(message, variables=[dict(name="label", type="str", value="hello", variablesReference=0)])
        elif command == "evaluate":
            reply(message, result="evaluated 84", variablesReference=0)
        elif command == "disconnect":
            reply(message)
            return
        else:
            reply(message)


if __name__ == "__main__":
    run()
