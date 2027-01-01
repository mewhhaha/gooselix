"""A language server for the scenarios of frames.py.

It gives the fixed answers below, or those of a JSON file named with --script.
"""

import json
import sys
import threading

WARNING = "an error message that is long enough to go past the edge of the screen for sure, yes it does"
DIAGNOSTICS = [
    (0, 0, 0, 5, 1, WARNING), (0, 6, 0, 10, 2, "warn here"), (1, 4, 1, 4, 3, "info\nsecond line"),
    (2, 2, 2, 8, 4, "hint text 漢字 wide"), (3, 0, 4, 3, 1, "over several lines"),
    (5, 0, 5, 3, 1, "unnecessary"), (6, 10, 6, 14, 2, "deprecated"), (6, 0, 6, 3, 1, "first"),
    (6, 3, 6, 6, 3, "second"),
]
COLORS = [(0, 2, 1, 0, 0), (1, 3, 0, .5, 1), (1, 8, .2, .9, .1), (4, 0, 1, 1, 1)]
HOVER = (
    "# Title\n\nSome *text* and `code` with **bold** words that wrap around the popup quite a lot, #ff0000.\n\n"
    "```frames\nfn foo(a: u8) -> u8 {\n\t1\n}\n```\n\n- one\n- two\n  - nested\n\n1. a\n2. b\n\n---\n\n> quote\n"
)
CAPABILITIES = {
    "textDocumentSync": 1, "colorProvider": True, "inlayHintProvider": True, "hoverProvider": True,
    "completionProvider": {"triggerCharacters": ["."]}, "signatureHelpProvider": {"triggerCharacters": ["("]},
    "documentSymbolProvider": True, "documentHighlightProvider": True,
}


def span(line, start, last, end):
    return {"start": {"line": line, "character": start}, "end": {"line": last, "character": end}}


def symbol(name, kind, *area, children=()):
    return {"name": name, "kind": kind, "range": span(*area), "selectionRange": span(*area),
            "children": list(children)}


ANSWERS = {
    "initialize": {"capabilities": CAPABILITIES, "serverInfo": {"name": "frames"}},
    "textDocument/documentColor": [
        {"range": span(line, at, line, at + 1), "color": {"red": r, "green": g, "blue": b, "alpha": 1}}
        for line, at, r, g, b in COLORS],
    "textDocument/inlayHint": [
        {"position": {"line": 0, "character": 5}, "label": ": u8", "kind": 1, "paddingLeft": True},
        {"position": {"line": 2, "character": 3}, "label": "param:", "kind": 2, "paddingRight": True},
        {"position": {"line": 2, "character": 5}, "label": "other 漢"}],
    "textDocument/hover": {"contents": {"kind": "markdown", "value": HOVER}},
    "textDocument/completion": [
        {"label": "alpha", "kind": 3, "documentation": {"kind": "markdown", "value": "Doc of **alpha**"}},
        {"label": "alphabet", "kind": 6, "detail": "detail text"},
        {"label": "color", "kind": 16, "documentation": "#ff8800"},
        {"label": "a_long_name_that_is_shortened_somewhere", "kind": 5, "deprecated": True}],
    "textDocument/signatureHelp": {
        "signatures": [
            {"label": "fn foo(a: u8, b: u8)", "documentation": "Docs",
             "parameters": [{"label": "a: u8"}, {"label": "b: u8"}]},
            {"label": "fn foo(c: u8)"}],
        "activeSignature": 0, "activeParameter": 1},
    "textDocument/documentSymbol": [
        symbol("alpha", 12, 0, 0, 2, 0, children=[symbol("beta", 13, 1, 0, 1, 3)])],
    "textDocument/documentHighlight": [{"range": span(0, 0, 0, 5)}, {"range": span(3, 0, 3, 5)}],
    "shutdown": None,
}
# Two-cell characters that panes and menus cut at their edges.
WIDE = {
    "textDocument/inlayHint": [{"position": {"line": 0, "character": 5}, "label": "漢字かな交じり文の長いヒント"}],
    "textDocument/completion": [
        {"label": "al漢字かな交じり文の長い長い名前", "kind": 5, "deprecated": True, "detail": "漢字かな交じり文 " * 2},
        {"label": "al", "kind": 6, "documentation": "漢字かな交じり文 " * 5}],
}
# Tabs, line breaks and other control characters in labels.
CONTROL = {
    "textDocument/inlayHint": [{"position": {"line": 0, "character": 5}, "label": "a\tb\nc"}],
    "textDocument/completion": [
        {"label": "al\tpha", "kind": 3, "detail": "de\ttail\x01"}, {"label": "alp\nhabet", "kind": 6},
        {"label": "al\x01b", "kind": 5}, {"label": "", "kind": 2, "filterText": "al"},
        {"label": "al\u200bz", "kind": 4}, {"label": "al\x7fy\u0301", "kind": 1}],
    "textDocument/documentSymbol": [
        symbol("al\tpha\nx", 12, 0, 0, 2, 0, children=[symbol("be\x01ta", 13, 1, 0, 1, 3)]), symbol("", 13, 3, 0, 3, 3)],
}

# Fields that are empty or left out, which is not the same.
BARE = {
    "textDocument/completion": [
        {"label": "alone", "kind": 3, "documentation": ""}, {"label": "also", "kind": 6, "detail": ""},
        {"label": "alas", "kind": 5}],
}


def send(message):
    body = json.dumps({"jsonrpc": "2.0", **message}).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()


def diagnostics(mode):
    if mode == "bare":
        yield {"range": span(0, 0, 0, 5), "message": "no severity"}
        yield {"range": span(0, 6, 0, 10), "severity": 4, "message": "a hint"}
        yield {"range": span(2, 2, 2, 8), "message": "alone"}
        return
    if mode == "control":
        yield {"range": span(0, 0, 0, 5), "severity": 1, "message": "an\terror x\r\nsecond\tline\n\nthird",
               "source": "fra\tmes\nx", "code": "a\x01b\nc"}
        return
    for *area, severity, message in DIAGNOSTICS:
        tags = {"unnecessary": [1], "deprecated": [2]}.get(message, [])
        yield {"range": span(*area), "severity": severity, "message": message, "source": "frames", "tags": tags}


def scripted(source, script):
    """Give the scripted answers, some of them late, and messages after a request.

    An answer {"$turns": [...]} gives a different value each time, and
    {"$after": ms, "$value": ...} waits.
    """
    turns = {}
    while message := receive(source):
        method = message.get("method")
        uri = (message.get("params") or {}).get("textDocument", {}).get("uri", "")
        turn = turns[method] = turns.get(method, -1) + 1
        answer = script.get(method)
        if isinstance(answer, dict) and "$turns" in answer:
            answer = answer["$turns"][min(turn, len(answer["$turns"]) - 1)]
        wait, value = 0, answer
        if isinstance(answer, dict) and "$after" in answer:
            wait, value = answer["$after"] / 1000, answer["$value"]
        if method == "exit":
            return
        if method and "id" in message:
            reply = value if isinstance(value, dict) and "error" in value else {"result": value}
            threading.Timer(wait, send, [{"id": message["id"], **reply}]).start()
        for push in script.get("then", {}).get(method, []):
            send(json.loads(json.dumps(push).replace("$URI", uri)))


def receive(source):
    size = 0
    while (line := source.readline()) != b"\r\n":
        if not line:
            return None
        if line.lower().startswith(b"content-length"):
            size = int(line.split(b":")[1])
    return json.loads(source.read(size))


def main():
    source = sys.stdin.buffer
    if "--script" in sys.argv:
        scripted(source, json.load(open(sys.argv[2])))
        return
    # A scenario can also bring its answers in a file of its workspace.
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    answers = json.load(open(mode)) if mode.endswith(".json") else \
        {"control": CONTROL, "wide": WIDE, "bare": BARE}.get(mode, {})
    while message := receive(source):
        method = message.get("method")
        if method == "textDocument/didOpen":
            send({"method": "textDocument/publishDiagnostics", "params": {
                "uri": message["params"]["textDocument"]["uri"],
                "diagnostics": answers.get("diagnostics", list(diagnostics(mode)))}})
        elif method in ANSWERS:
            send({"id": message["id"], "result": answers.get(method, ANSWERS[method])})
        elif method == "exit":
            return


if __name__ == "__main__":
    main()
