"""Exercise reverse DAP startDebugging through a shared local listener."""
import contextlib
import itertools
import socket

from peer import read, write


class Adapter:
    def __init__(self, stream):
        self.stream = stream
        self.seq = itertools.count(100)

    def send(self, **fields):
        write({"seq": next(self.seq), **fields}, stream=self.stream)

    def expect(self, command):
        message = read(self.stream)
        assert message and message["command"] == command, (message, command)
        return message

    def reply(self, request, **body):
        self.send(type="response", command=request["command"], request_seq=request["seq"],
                  success=True, body=body)

    def event(self, event, **body):
        self.send(type="event", event=event, body=body)

    def expect_eof(self):
        """The end of the editor closes the connection without a request."""
        message = read(self.stream)
        assert message is None, message

    def initialize(self):
        message = self.expect("initialize")
        assert message["arguments"]["supportsStartDebuggingRequest"]
        self.reply(message, supportsConfigurationDoneRequest=True)


@contextlib.contextmanager
def connection(listener):
    sock, _ = listener.accept()
    sock.settimeout(4)
    with sock, sock.makefile("rwb", buffering=0) as stream:
        yield Adapter(stream)


def run(listener):
    with connection(listener) as parent:
        parent.initialize()
        launch = parent.expect("launch")
        parent.event("initialized")
        parent.reply(parent.expect("configurationDone"))
        parent.reply(launch)
        parent.send(type="request", seq=42, command="startDebugging",
                    arguments={"request": "attach", "configuration": {"processId": 12}})
        with connection(listener) as child:
            child.initialize()
            attach = child.expect("attach")
            assert attach["arguments"] == {"processId": 12}
            # Verify parent I/O remains responsive without prematurely
            # acknowledging the outstanding startDebugging request.
            parent.send(type="request", seq=43, command="runInTerminal", arguments={})
            rejected = parent.expect("runInTerminal")
            assert not rejected["success"] and rejected["request_seq"] == 43
            child.reply(attach)
            ready = parent.expect("startDebugging")
            assert ready["success"] and ready["request_seq"] == 42
            child.event("initialized")
            child.reply(child.expect("configurationDone"))
            child.event("stopped", threadId=11, reason="pause")
            child.reply(child.expect("stackTrace"),
                        stackFrames=[{"id": 13, "name": "child", "line": 1, "column": 1}])
            evaluation = child.expect("evaluate")
            assert evaluation["arguments"]["frameId"] == 13
            child.reply(evaluation, result="42", variablesReference=0)
            child.reply(child.expect("disconnect"))
        parent.expect_eof()
