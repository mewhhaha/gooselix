"""Debugger commands, reverse requests and startup errors with a scripted adapter.

Every expectation holds for the fork as well. Pass --reference to check it there.
"""
import argparse
import json
from pathlib import Path

from scripted import editors, script

ESC = "\x1b[27u"
LANGUAGE = """
[[language]]
name = "probe"
scope = "source.probe"
file-types = ["probe"]
language-servers = []
[language.debugger]
name = "test"
transport = "%s"
%s
[[language.debugger.templates]]
name = "demo"
request = "launch"
completion = %s
args = %s
"""


def reply(body=None):
    return lambda peer, message: peer.answer(message, body)


def stack(path):
    def answer(peer, message):
        thread = message["arguments"]["threadId"]
        peer.answer(message, dict(stackFrames=[dict(id=thread * 10, name="main", line=3, column=1,
                                                    source=dict(path=str(path)))]))
    return answer


def adapter(**caps):
    return {
        "initialize": reply(dict(supportsConfigurationDoneRequest=True, **caps)),
        "launch": lambda peer, message: (peer.answer(message), peer.event("initialized")),
        "configurationDone": reply(),
        "disconnect": reply(),
        "terminate": reply(),
        "scopes": reply(dict(scopes=[])),
        "setBreakpoints": reply(dict(breakpoints=[])),
        "threads": reply(dict(threads=[dict(id=1, name="one"), dict(id=2, name="two")])),
    }


class Session:
    def __init__(self, s, editor="", transport="stdio", command="@relay@", completion="[]", args="{ x = 1 }"):
        self.s = s
        s.configure(LANGUAGE % (transport, command, completion, args), editor)
        self.file = s.base / "main.probe"
        self.file.write_text("".join(f"line {i}\n" for i in range(12)))
        s.auto["stackTrace"] = stack(self.file)
        s.start(self.file.name)

    def launch(self, status="Debugged application started"):
        self.s.keys(ESC + ":debug-start demo\r")
        self.s.expect_status(status)

    def debug(self, keys):
        self.s.keys(f"{ESC} G{keys}")

    def stop(self, thread=1):
        self.s.peers[-1].event("stopped", reason="pause", threadId=thread)
        self.s.expect_status(f"Thread {thread} stopped because of pause")
        self.s.take("stackTrace")
        self.s.settle()


def selected_thread(s):
    """A thread picked while the target runs accepts the commands of a stopped one."""
    d = Session(s)
    d.launch()
    d.debug("v")
    s.expect_status("Cannot access variables while target is running.")
    d.debug("st")
    s.wait(lambda: "one" in s.text() and "unknown" in s.text(), "thread picker")
    s.keys("\r")
    assert s.take("stackTrace")["arguments"] == {"threadId": 1}
    s.wait(lambda: s.screen.row(2).startswith("▶"), "frame marker")
    d.debug("v")
    assert s.take("scopes")["arguments"] == {"frameId": 10}
    d.debug("n")
    assert s.take("next")["arguments"] == {"threadId": 1}
    # A second step may be sent before the first one is acknowledged.
    d.debug("i")
    assert s.take("stepIn")["arguments"] == {"threadId": 1}


def empty_lists(s):
    d = Session(s)
    s.auto["threads"] = reply(dict(threads=[]))
    s.auto["stackTrace"] = reply(dict(stackFrames=[]))
    d.launch()
    d.debug("st")
    s.wait(lambda: "0/0" in s.text(), "empty thread picker")
    s.keys(ESC)
    s.wait(lambda: "0/0" not in s.text(), "closed picker")
    d.stop()
    assert s.status == "Thread 1 stopped because of pause", s.status
    d.debug("v")
    s.expect_status("Failed to get stack frame for thread 1 and frame 0.")
    d.debug("sf")
    s.wait(lambda: "0/0" in s.text(), "empty frame picker")


def terminate(s):
    """The session ends with the terminated event, not with the reply."""
    d = Session(s)
    d.launch()
    d.stop()
    d.debug("t")
    assert s.take("terminate")["arguments"] == {"restart": False}
    s.settle()
    assert s.status == "Terminating debug session..." and s.received() == [["initialize", "launch", "configurationDone"]]
    assert not s.screen.row(2).startswith("▶")
    # Its commands are gone, and another session can start.
    d.debug("n")
    s.settle()
    assert "next" not in s.received()[0]
    s.peers[0].event("terminated")
    assert s.take("disconnect")["arguments"] == {"restart": False}
    s.expect_status("Terminated debugging session and disconnected debugger.")


def breakpoints(s):
    d = Session(s)
    s.auto["launch"] = None
    s.keys(ESC + "2gg Gb")
    s.keys(ESC + " G\x0c")
    s.expect_status("log-message:")
    s.keys("hello\r")
    s.keys(ESC + ":debug-start demo\r")
    launch = s.take("launch")
    # The adapter has replied to initialize but not yet asked for breakpoints.
    s.keys(ESC + "4gg Gb")
    s.expect_status("Failed to set breakpoints: Can't edit breakpoint: debugger does not support logpoints")
    s.keys(ESC + "2gg Gb")
    assert s.take("setBreakpoints")["arguments"]["breakpoints"] == [{"line": 4}]
    s.keys(ESC + "4gg G\x03")
    s.expect_status("condition:")
    s.keys("x > 1\r")
    s.expect_status("Failed to set breakpoints: Can't edit breakpoint: debugger does not support conditional breakpoints")
    # The rejected condition is not kept.
    s.peers[0].event("initialized")
    assert s.take("setBreakpoints")["arguments"]["breakpoints"] == [{"line": 4}]
    s.peers[0].answer(launch)
    s.take("configurationDone")


def reverse_requests(s):
    script = 'pwd > out; printf "%s-" "${PROBE-unset}" "$@" >> out'
    d = Session(s, editor=f'[editor.terminal]\ncommand = "sh"\nargs = ["-c", {json.dumps(script)}, "sh"]\n')
    d.launch()
    peer = s.peers[0]
    out = s.base / "out"

    def request(command="runInTerminal", **arguments):
        peer.send(type="request", command=command, arguments=arguments)
        answer = s.take(command)
        assert answer["type"] == "response"
        return answer["success"], answer.get("message") or answer.get("body")

    # The fork starts the terminal in the editor's directory and environment.
    for args, fields in ((["a b", "$c", ""], {}), ([], {}), (["d"], dict(argsCanBeInterpretedByShell=True))):
        ok, body = request(cwd="/", args=args, env={"PROBE": "set", "OTHER": None}, **fields)
        assert ok and body["processId"] > 0, body
        s.wait(lambda: out.exists() and out.read_text().endswith("-"), "terminal output")
        s.settle(0.1)
        assert out.read_text() == f"{s.base}\n" + "".join(arg + "-" for arg in ["unset", *args])
        out.unlink()
    error = "Error starting external terminal: nul byte found in provided data"
    assert request(cwd="/", args=["a\0b"]) == (False, error)
    s.expect_status(error)
    for wrong in (dict(args=["a"]), dict(cwd="/", args=[1]), dict(cwd="/"), dict(cwd="/", args=["a"], env={"A": 1})):
        ok, message = request(**wrong)
        assert not ok and message.startswith("failed to parse: "), message
    assert request("unknown") == (False, "Unhandled")
    error = "Child debugger requires a TCP parent"
    assert request("startDebugging", request="launch", configuration={}) == (False, error)
    s.expect_status("Failed to create child debugger: " + error)


def missing_terminal(s):
    d = Session(s, editor='[editor.terminal]\ncommand = "/no/terminal"\nargs = []\n')
    d.launch()
    assert s.take("initialize")["arguments"]["supportsRunInTerminalRequest"]
    s.peers[0].send(type="request", command="runInTerminal", arguments=dict(cwd="/", args=["a"]))
    error = "Error starting external terminal: No such file or directory (os error 2)"
    assert s.take("runInTerminal")["message"] == error
    s.expect_status(error)


def child(s):
    d = Session(s)
    s.auto["attach"] = lambda peer, message: (peer.answer(message), peer.event("initialized"))
    port = s.tcp()
    s.keys(f"{ESC}:debug-remote 127.0.0.1:{port} demo\r")
    s.expect_status("Debugged application started")
    # Any JSON value is a configuration. Only the adapter interprets it.
    s.peers[0].send(type="request", command="startDebugging", arguments=dict(request="attach", configuration=[1]))
    assert s.take("attach", 1)["arguments"] == [1]
    answer = s.take("startDebugging", 0)
    assert answer["success"] and answer["body"] == {"success": True}
    s.peers[1].event("stopped", reason="pause", threadId=7)
    s.take("stackTrace", 1)
    # The parent still reports breakpoints.
    point = dict(id=1, verified=True, line=6, source=dict(path=str(d.file)))
    s.peers[0].event("breakpoint", reason="new", breakpoint=point)
    s.wait(lambda: s.screen.row(5).startswith("\u25cf"), "breakpoint")
    d.debug("c")
    assert s.take("continue", 1)["arguments"] == {"threadId": 7}


def unusual_answers(s):
    """Lists without entries, names with control characters and frames without a file."""
    d = Session(s)
    d.launch()
    d.stop()
    d.debug("v")
    s.take("scopes")
    s.settle()
    assert s.status == "", s.text()
    # The popup without rows takes the first Escape.
    s.keys(ESC)
    s.auto["scopes"] = reply(dict(scopes=[dict(name="lo\ncal", variablesReference=1, expensive=False)]))
    s.auto["variables"] = reply(dict(variables=[dict(name="a\nb", value="1\n\t2", variablesReference=0)]))
    d.debug("v")
    s.wait(lambda: "ab = 12" in s.text() and "local" in s.text(), "variables")
    s.auto["evaluate"] = reply(dict(result="nothing", variablesReference=0))
    s.keys(ESC + ESC + ":debug-eval ''\r")
    assert s.take("evaluate")["arguments"] == dict(expression="", frameId=10)
    s.expect_status("nothing")
    s.auto["stackTrace"] = stack(s.base)
    s.peers[0].event("stopped", reason="pause", threadId=1)
    message = "Unable to jump to stack frame: path must be a regular file, symlink, or directory"
    s.expect_status(message)
    s.auto["stackTrace"] = stack(s.base / "gone.probe")
    s.peers[0].event("stopped", reason="pause", threadId=1)
    s.wait(lambda: s.screen.row(22).split() == ["NOR", "gone.probe", "1", "sel", "1:1"], "missing file")


def last_words(s):
    """What arrives behind the terminated event is still reported, and waiting commands fail."""
    d = Session(s)
    d.launch()
    d.stop()
    s.auto["disconnect"] = None
    s.auto["threads"] = None

    def end(*events):
        s.peers[-1].event("terminated")
        message = s.take("disconnect")
        for name, body in events:
            s.peers[-1].event(name, **body)
        s.settle()
        assert not s.status.startswith(("Breakpoint", "Debug")), s.status
        s.peers[-1].answer(message)

    point = dict(id=9, verified=True, line=6, message="late", source=dict(path=str(d.file)))
    end(("output", dict(output="bye")), ("breakpoint", dict(reason="new", breakpoint=point)))
    s.expect_status("Breakpoint: late")
    assert s.screen.row(5).startswith("\u25cf"), s.text()
    d.launch()
    d.stop()
    d.debug("st")
    s.take("threads")
    end()
    s.expect_status("server closed the stream")


def fail(body=None):
    return lambda peer, message: peer.send(type="response", request_seq=message["seq"], command=message["command"],
                                           success=False, message="not shown", **({} if body is None else dict(body=body)))


DETAILS = dict(z=1, error=dict(format='a "b"\n', ids=[1.5, None, True, {}], id=-3))
SHOWN = ('Some(Object {"error": Object {"format": String("a \\"b\\"\\n"), "id": Number(-3), "ids": '
         'Array [Number(1.5), Null, Bool(true), Object {}]}, "z": Number(1)})')


def failed_replies(s):
    """A refusal shows the reply's body, not its message."""
    d = Session(s)
    d.launch()
    d.stop()
    for keys, name, prefix in (("n", "next", "Failed to resume debugger: "), ("st", "threads", ""),
                               ("v", "scopes", "Failed to get scopes: "), ("r", "restart", ""),
                               ("b", "setBreakpoints", "Failed to set breakpoints: ")):
        for body, text in ((None, "None"), (DETAILS, SHOWN), ([], "Some(Array [])")):
            s.auto[name] = fail(body)
            d.debug(keys)
            s.take(name)
            s.expect_status((prefix + text)[:120])
    s.auto["evaluate"] = fail("x")
    s.keys(ESC + ":debug-eval 1\r")
    s.expect_status("'debug-eval': Some(String(\"x\"))")
    # The target is still stopped.
    d.debug("i")
    assert s.take("stepIn")["arguments"] == {"threadId": 1}


def malformed_replies(s):
    d = Session(s)
    d.launch()
    d.stop()
    for body, text in ((dict(scopes=[dict(name="a")]), "missing field `variablesReference`"),
                       (dict(scopes=3), "invalid type: integer `3`, expected a sequence"),
                       ({}, "missing field `scopes`")):
        s.auto["scopes"] = reply(body)
        d.debug("v")
        s.expect_status("Failed to get scopes: failed to parse: " + text)
    s.auto["threads"] = reply(dict(threads=[dict(id="1", name="a")]))
    d.debug("st")
    s.expect_status('invalid type: string "1", expected isize')
    # Helix reads an empty reply as null, and these two don't accept that or more.
    for name, keys, body, text in (("setExceptionBreakpoints", "E", None, "invalid type: null, expected struct SetExceptionBreakpointsResponse"),
                                   ("restart", "r", {}, "invalid type: map, expected unit")):
        s.auto[name] = reply(body)
        d.debug(keys)
        s.expect_status(text)
    s.auto["restart"] = reply()
    d.debug("r")
    s.expect_status("Debugging session restarted")
    assert s.screen.row(2).startswith("▶"), s.text()


def adapter_exit(s):
    """The end of the adapter shows nothing. What follows fails, and another session can start."""
    d = Session(s)
    d.launch()
    d.stop()
    s.auto["next"] = None
    d.debug("n")
    s.take("next")
    s.peers[0].close()
    s.expect_status("Failed to resume debugger: server closed the stream")
    assert s.screen.row(2).startswith("▶"), s.text()
    for keys, status in (("c", "Failed to resume debugger: channel closed"), ("st", "channel closed"),
                         ("v", "Failed to get scopes: channel closed"), ("l", "Debugger is already running")):
        d.debug(keys)
        s.expect_status(status)
    s.keys(ESC + ":debug-start demo\r")
    s.take("launch", 1)


def adapter_garbage(s):
    """A frame that is not a debugger message ends the connection."""
    d = Session(s)
    d.launch()
    d.stop()
    s.peers[0].send(type="event", body={})
    s.peers[0].event("output", output="late")
    s.settle()
    assert s.status == "Thread 1 stopped because of pause", s.status
    d.debug("c")
    s.expect_status("Failed to resume debugger: channel closed")


def failed_disconnect(s):
    """The session goes on when the adapter refuses to disconnect."""
    d = Session(s)
    d.launch()
    d.stop()
    s.auto["disconnect"] = fail(dict(a=1))
    s.peers[0].event("terminated")
    s.expect_status("Cannot disconnect debugger upon terminated event receival Other(Some(Object {\"a\": Number(1)}))")
    d.debug("n")
    assert s.take("next")["arguments"] == {"threadId": 1}


def restart_event(s):
    """Helix forgets the launch arguments before it reads the restart data."""
    d = Session(s)
    d.launch()
    d.stop()
    s.peers[0].event("terminated", restart=dict(a=1))
    assert s.take("disconnect")["arguments"] == {"restart": False}
    s.settle()
    d.debug("n")
    assert s.take("next")["arguments"] == {"threadId": 1}


def editor_exit(s):
    """The adapter gets no request when the editor ends."""
    d = Session(s)
    d.launch()
    d.stop()
    s.quit()
    s.wait_closed()
    assert s.received() == [["initialize", "launch", "configurationDone"]], s.received()


def parameters(s):
    completion = '[{ name = "bin", completion = "filename" }, { name = "second", default = "dd" }, { completion = "directory" }]'
    Session(s, completion=completion, args='{ x = "{0}", y = "{1}{2}" }')
    s.keys(" Gl")
    s.wait(lambda: "demo" in s.text(), "template picker")
    s.keys("\r")
    s.expect_status("bin:")
    s.settle()
    assert s.screen.row(22).startswith(" NOR "), s.text()  # no completions before typing
    s.keys("ma")
    s.wait(lambda: s.screen.row(22).startswith("main.probe"), "completions")
    s.keys("\t\r")
    # A default fills an empty answer. It is not text to edit.
    s.expect_status("second:")
    s.keys("\r")
    s.expect_status("directory:")
    s.keys("z\r")
    assert s.take("launch")["arguments"] == {"cwd": str(s.base), "x": str(s.base / "main.probe"), "y": "ddz"}


def failures(s, transport, command, error):
    Session(s, transport=transport, command=command).launch("Failed to start debug adapter: " + error)


STARTS = [
    ("stdio", 'command = "no-such-adapter"', "command 'no-such-adapter' not found: cannot find binary path"),
    ("tcp", 'command = "/no/adapter"\nport-arg = "{}"', "IO Error: No such file or directory (os error 2)"),
    ("tcp", 'command = "sh"\nargs = ["-c", "exit 3"]\nport-arg = "{}"',
     "Debug adapter exited before accepting a connection: exit status: 3"),
    ("tcp", 'command = "sh"\nargs = ["-c", "kill -9 $$"]\nport-arg = "{}"',
     "Debug adapter exited before accepting a connection: signal: 9 (SIGKILL)"),
    ("stdio", 'command = "true"', "server closed the stream"),
]


CAPABILITIES = {terminate: dict(supportsTerminateRequest=True), failed_replies: dict(supportsRestartRequest=True),
                malformed_replies: dict(supportsRestartRequest=True)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    cases = [(case, adapter(**CAPABILITIES.get(case, {}))) for case in (
        selected_thread, empty_lists, terminate, breakpoints, reverse_requests, missing_terminal, child, parameters,
        unusual_answers, last_words, failed_replies, malformed_replies, adapter_exit, adapter_garbage, failed_disconnect, restart_event, editor_exit)]
    for exe in editors(args.reference):
        for case, auto in cases:
            with script(exe, dict(auto)) as s:
                case(s)
        for start in STARTS:
            with script(exe, adapter()) as s:
                failures(s, *start)
        print(f"{len(cases) + len(STARTS)} debugger sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
