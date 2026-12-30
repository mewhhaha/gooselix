"""Deterministic stdio DAP launch races for the actual editor."""
from pathlib import Path
import traceback

from peer import read
from variables import event, reply, send


def run(mode, log):
    while message := read():
        command = message.get("command", "")
        print(command, file=log, flush=True)
        if command == "initialize":
            if mode.startswith("slow"):
                # The client should remain responsive while this request
                # is outstanding, then close the stream on cancellation.
                continue
            if mode == "reject":
                send(type="response", command=command, request_seq=message["seq"],
                     success=False, message="adapter refused")
                return
            reply(message, supportsConfigurationDoneRequest=True)
        elif command == "launch":
            assert message["arguments"]["program"] == mode
            reply(message)
            event("initialized")
        elif command == "configurationDone":
            reply(message)
            event("stopped", reason="breakpoint", threadId=11)
        elif command == "stackTrace":
            reply(message, stackFrames=[dict(id=11, name=mode, source=dict(path=str(Path.cwd() / "main.rs")),
                                             line=1, column=1)])
            event("output", output=f"ready-{mode}")
        elif command == "evaluate":
            assert message["arguments"]["frameId"] == 11
            reply(message, result=f"evaluated-{mode}", variablesReference=0)
        elif command == "disconnect":
            reply(message)
            return
        else:
            raise AssertionError(message)


if __name__ == "__main__":
    mode = Path("next-adapter").read_text()
    with Path(f"{mode}.log").open("a") as log:
        try:
            run(mode, log)
        except Exception:
            traceback.print_exc(file=log)
            raise
