"""Answers to interactive language server commands: late, malformed, failed and out of range.

Every expectation holds for the fork as well. Pass --reference to check it there.
"""
import argparse
import json
from pathlib import Path
import shutil
import sys
import threading
import time

from scripted import COLUMNS, ROWS, editors, script
import screen
from workspace_edits import ESC, LANGUAGES, insert, result

FILES = {"main.probe": "one two\nthree\n", "b.probe": "".join(f"line {i}\n" for i in range(60))}
COMMANDS = ("definition", "references", "hover", "codeAction", "documentSymbol", "rename")
CAPABILITIES = {name + "Provider": True for name in COMMANDS}


def span(row, start, end, last=None):
    return dict(start=dict(line=row, character=start), end=dict(line=row if last is None else last, character=end))


def failure(peer, message):
    peer.raw(dict(jsonrpc="2.0", id=message["id"], error=dict(code=-1, message="boom")))


class Session:
    def __init__(self, s, editor="", languages=LANGUAGES, **capabilities):
        self.s = s
        self.held = []
        s.configure(languages, editor)
        self.root = s.base / "w"
        self.root.mkdir()
        for name, text in FILES.items():
            (self.root / name).write_text(text)
        s.auto["initialize"] = result(dict(capabilities={**dict(textDocumentSync=1), **CAPABILITIES, **capabilities}))
        s.start(self.root / "main.probe")
        s.take("textDocument/didOpen")
        s.settle()
        self.peer = s.peers[0]
        s.drain()

    def location(self, name, *place):
        return dict(uri=(self.root / name).as_uri(), range=span(*place))

    def edit(self, text):
        return dict(changes={(self.root / "main.probe").as_uri(): [insert(text)]})

    def on(self, name, value):
        self.s.auto["textDocument/" + name] = result(value)

    def hold(self, name):
        self.held.clear()
        self.s.auto["textDocument/" + name] = lambda peer, message: self.held.append(message)

    def release(self, value):
        self.peer.result(self.held.pop(), value)
        self.s.settle()

    def press(self, keys, status=None):
        self.s.keys(keys)
        self.s.settle()
        if status is not None:
            assert self.s.status == status, (keys, self.s.status, status, self.s.text())

    def reset(self):
        self.press(ESC + ESC + ":o w/main.probe\r")
        self.press("gg0")

    def shows(self, *texts):
        for text in texts:
            assert text in self.s.text(), (text, self.s.text())

    def at(self, name, position):
        """The statusline names the document and the one-based position."""
        line = self.s.screen.row(22)
        assert f"w/{name}" in line and line.endswith(" " + position), (name, position, line)

    def replies(self):
        return [m for _, m in self.s.drain() if "method" not in m]


def locations(s):
    d = Session(s)
    for value in (None, [], [dict(uri="untitled:x", range=span(0, 0, 1))]):
        d.on("definition", value)
        d.press("gd", "No definition found.")
    s.auto["textDocument/definition"] = failure
    d.press("gd", "No definition found.")
    # A single target opens in the middle of the view with its symbol selected backwards.
    d.on("definition", d.location("b.probe", 30, 0, 4))
    d.press("gd")
    d.at("b.probe", "31:1")
    assert s.screen.row(10).split() == ["31", "line", "30"], s.text()
    d.press("d")
    assert s.screen.row(10).split() == ["31", "30"], s.text()
    d.press("u")
    d.reset()
    # The document opens even if the position doesn't exist in it.
    d.on("definition", [d.location("b.probe", 900, 1, 3)])
    d.press("gd")
    d.at("b.probe", "61:1")
    d.reset()
    link = dict(targetUri=d.location("b.probe", 0, 0, 0)["uri"], targetRange=span(9, 0, 4),
                targetSelectionRange=span(9, 2, 3))
    d.on("definition", [link])
    d.press("gd")
    d.at("b.probe", "10:1")
    d.reset()
    # One malformed entry spoils the list.
    d.on("references", [d.location("b.probe", 1, 0, 1), dict(uri="x")])
    d.press("gr", "No references found.")


def late(s):
    """Edits, splits and other documents don't invalidate these answers."""
    d = Session(s)
    target = d.location("main.probe", 1, 0, 5)
    for act in ("iq" + ESC, ":o w/b.probe\r", ":vs\r", "v"):
        d.hold("definition")
        d.press("gd")
        d.press(act)
        d.release(target)
        d.at("main.probe", "2:1")
        d.reset()
        d.press("\x17o")
        d.press(":e!\r")
    d.hold("hover")
    d.press(" k")
    d.press("iq" + ESC)
    d.release(dict(contents="explained"))
    d.shows("explained")
    d.press(ESC)
    # A jump closes a prompt. The text typed so far is gone.
    d.hold("definition")
    d.press("gd")
    d.press(":abc")
    d.release(target)
    d.at("main.probe", "2:1")
    assert ":abc" not in s.text(), s.text()


def repeated(s):
    """Repeating a command cancels nothing. Every answer is used, in the order of arrival."""
    d = Session(s, renameProvider=dict(prepareProvider=True), documentHighlightProvider=True,
                documentFormattingProvider=True)

    def twice(name, keys, other=None):
        """Issue a command on the first two rows. Return functions that answer them."""
        d.hold(name)
        d.press("gg" + keys)
        d.press(other or "j" + keys)
        assert len(d.held) == 2, (name, d.held)
        sent = [m["method"] for _, m in s.drain()]
        assert "$/cancelRequest" not in sent, (name, sent)

        def answer(message, value):
            d.peer.result(message, value)
            s.settle()
        return [lambda value, message=message: answer(message, value) for message in d.held]

    def outline(name):
        return [dict(name=name, kind=12, range=span(1, 0, 3), selectionRange=span(1, 0, 3))]

    first, second = twice("definition", "gd")
    second(d.location("b.probe", 4, 0, 1))
    d.at("b.probe", "5:1")
    first(d.location("b.probe", 8, 0, 1))
    d.at("b.probe", "9:1")
    d.reset()
    first, second = twice("hover", " k")
    second(dict(contents="later"))
    d.shows("later")
    first(dict(contents="earlier"))
    d.shows("earlier")
    assert "later" not in s.text(), s.text()
    d.reset()
    # There is only one menu of code actions.
    first, second = twice("codeAction", " a")
    second([dict(title="later")])
    d.shows("later")
    first([dict(title="earlier")])
    d.shows("earlier")
    d.press(ESC)
    assert "later" not in s.text() and "earlier" not in s.text(), s.text()
    # Each list of symbols belongs to the file it was asked for.
    d.reset()
    first, second = twice("documentSymbol", " s", ":o w/b.probe\r s")
    first(outline("earlier"))
    d.shows("earlier", "two")
    second(outline("later"))
    d.shows("later", "line 1")
    d.press(ESC)
    d.shows("earlier", "two")
    d.press("\r")
    d.at("main.probe", "2:1")
    d.reset()
    first, second = twice("documentHighlight", " h")
    second([dict(range=span(1, 0, 2))])
    assert "1 sel" in s.screen.row(22), s.text()
    first([dict(range=span(0, 0, 1)), dict(range=span(0, 2, 3))])
    d.shows("2 sels")
    d.press(",")
    d.reset()
    # Only the question for the latest name is asked.
    first, second = twice("prepareRename", " r")
    first(span(0, 0, 3))
    assert "rename-to:" not in s.text(), s.text()
    second(span(1, 0, 2))
    d.shows("rename-to:th")
    d.reset()
    first, second = twice("formatting", ":format\r", ":format\r")
    first([insert("A")])
    second([insert("B")])
    assert s.screen.row(0).split()[1] == "Aone", s.text()


def signatures(s):
    """The parameters of a call appear even if the user typed, moved or left Insert mode meanwhile."""
    d = Session(s, signatureHelpProvider=dict(triggerCharacters=["("]))

    def held(count):
        s.wait(lambda: len(d.held) >= count, "signature help")

    def answer(label):
        d.peer.result(d.held.pop(0), dict(signatures=[dict(label=label)]))
        s.settle()

    d.hold("signatureHelp")
    d.press("ia(")
    held(1)
    d.press(ESC)
    answer("unseen()")
    assert "unseen()" not in s.text(), s.text()
    assert "$/cancelRequest" not in [m["method"] for _, m in s.drain()]
    d.press("u")
    for act in ("b", "\x1b[D"):
        d.hold("signatureHelp")
        d.press("ia(")
        held(1)
        s.keys(act)
        s.wait(lambda: " 1:3" not in s.screen.row(22), act)
        answer("shown()")
        d.shows("shown()")
        d.press(ESC + ESC)
        d.press("u")


def covered_signatures(s):
    """A hover that arrives in Insert mode doesn't keep the signature from being asked for."""
    d = Session(s, signatureHelpProvider=dict(triggerCharacters=["("]))
    d.on("signatureHelp", dict(signatures=[dict(label="shown()")]))
    d.hold("hover")
    d.press(" k")
    s.keys("i")
    s.wait(lambda: "INS" in s.screen.row(22), "Insert mode")
    d.release(dict(contents="explained"))
    d.shows("shown()")
    d.press(ESC)


def spellings(s):
    """Repeated slashes and dots in a URI, or a slash at its end, still name the same file."""
    d = Session(s)
    base = d.root.as_uri()
    for spelling in ("/%2E/main.probe", "//main.probe", "/../w/main.probe"):
        d.peer.notify("textDocument/publishDiagnostics", dict(uri=base + spelling, diagnostics=[
            dict(range=span(0, 0, 3), message="from " + spelling[1:])]))
        s.settle()
        d.shows("from " + spelling[1:])
    d.on("definition", dict(uri=base + "/", range=span(0, 0, 1)))
    d.press("gd")
    d.shows(f'failed to open path: "{d.root}": IrregularFile'[:COLUMNS])


def slow_details(s):
    """An accepted item waits for its edits elsewhere in the file as long as the server may take."""
    d = Session(s, completionProvider=dict(resolveProvider=True))
    d.on("completion", [dict(label="alphabet")])
    d.press("jio al\x18")
    d.shows("alphabet")

    def later(peer, message):
        edits = [insert("import ")]
        threading.Timer(2, peer.result, (message, dict(label="alphabet", additionalTextEdits=edits))).start()
    s.auto["completionItem/resolve"] = later
    s.keys("\x0e\r")
    s.wait(lambda: "import one two" in s.text(), "the edit that came with the details")
    d.shows("alphabetthree")


def renames(s):
    d = Session(s)
    d.hold("rename")
    d.press(" r")
    d.press("X\r")
    d.press("iq" + ESC)
    d.release(d.edit("R"))
    assert s.status == "Rename target changed before the server responded", s.text()
    assert s.screen.row(0).split()[1] == "qone", s.text()
    d.press("u")
    # A second name doesn't cancel the first. Only one of them still fits the text.
    d.hold("rename")
    for name in "AB":
        d.press(" r\x15" + name + "\r")
    first, second = d.held
    assert "$/cancelRequest" not in [m["method"] for _, m in s.drain()]
    d.peer.result(first, d.edit("A"))
    s.settle()
    assert s.screen.row(0).split()[1] == "Aone", s.text()
    d.peer.result(second, d.edit("B"))
    s.expect_status("Rename target changed before the server responded")
    d.held.clear()
    d.press("u")
    # The names have a history of their own, in the selected register.
    d.press('"a r')
    d.press("Y\r")
    d.release(d.edit("R"))
    d.press("u")
    d.press('"a r\x15\x10')
    d.shows("rename-to:oneY")
    d.press(ESC)
    s.auto["textDocument/rename"] = failure
    d.press(" r")
    d.press("Z\r", "protocol error: ServerError(-1): boom")


def prepares(s):
    d = Session(s, renameProvider=dict(prepareProvider=True))
    for value, shown in ((span(0, 1, 2), "rename-to:n"), (dict(range=span(0, 0, 3), placeholder="ph"), "rename-to:ph"),
                         (dict(defaultBehavior=True), "rename-to:one")):
        d.on("prepareRename", value)
        d.press("gg r")
        d.shows(shown)
        d.press(ESC)
    s.auto["textDocument/prepareRename"] = failure
    d.press("gg r", "protocol error: ServerError(-1): boom")


def commands(s):
    """A server that declares no commands gets none, whether an action or a prompt names them."""
    d = Session(s)
    d.on("codeAction", [dict(title="plain", command="x"), dict(title="nested", command=dict(title="b", command="y"))])
    for keys in ("\r", "\x0e\r"):
        d.press(" a")
        d.press(keys, "Language server does not support executing commands")
    assert "workspace/executeCommand" not in s.received()[0]


def exits(s):
    d = Session(s)
    d.peer.close()
    s.settle()
    assert s.status == "Language server exited: one", s.text()
    d.press("gd", "No definition found.")


def questions(s):
    """A newer question covers the older one. Prompts keep their text below both."""
    d = Session(s)
    actions = [dict(title="Yes", data=dict(z=1)), dict(title="No")]
    d.press(":abc")
    for key in ("first", "second"):
        d.peer.call("window/showMessageRequest", dict(type=1, message=key, actions=actions), key)
        s.settle()
        d.shows(key)
    d.press("\x0e\r")
    assert d.replies() == [dict(id="second", result=actions[1])]
    d.shows("first", ":abc")
    d.press("\r")
    assert d.replies() == [dict(id="first", result=actions[0])]
    d.shows(":abc")


def covering_questions(s):
    """A question covers a picker that was open before it, and lies below one that opens later."""
    d = Session(s)
    ask = lambda key: d.peer.call("window/showMessageRequest", dict(type=1, message=key, actions=[dict(title="Yes")]), key)
    d.press(" f")
    ask("first")
    s.settle()
    d.shows("first", "│ >")
    # Neither text nor the picker's own keys reach it.
    d.press("\r")
    assert d.replies() == [dict(id="first", result=dict(title="Yes"))]
    d.shows("│ >")
    ask("second")
    s.settle()
    d.press("b")
    assert d.replies() == [dict(id="second", result=None)]
    d.shows("│ b ", "w/b.probe")
    # A paste goes to the layer below and leaves the question alone.
    ask("pasted")
    s.settle()
    d.press("\x1b[200~.probe\x1b[201~")
    d.shows("│ b.probe ", "pasted")
    d.press("\r")
    assert d.replies() == [dict(id="pasted", result=dict(title="Yes"))]
    d.press(ESC)
    d.hold("references")
    d.press("gr")
    ask("third")
    s.settle()
    d.shows("third")
    d.release([d.location("b.probe", 1, 0, 4), d.location("b.probe", 2, 0, 4)])
    d.shows("│ >")
    d.press(ESC)
    assert d.replies() == []
    d.shows("third")
    d.press("\r")
    assert d.replies() == [dict(id="third", result=dict(title="Yes"))]


def starting(s):
    """Commands don't wait for a server that is still starting."""
    held = []
    s.configure(LANGUAGES)
    (s.base / "main.probe").write_text("one two\n")
    s.auto["initialize"] = lambda peer, message: held.append(message)
    s.start(s.base / "main.probe")
    s.wait(lambda: held, "initialize")
    assert "initializationOptions" not in held[0]["params"]
    edit = dict(edit=dict(changes={(s.base / "main.probe").as_uri(): [insert("X")]}))
    s.peers[0].call("workspace/applyEdit", edit)
    s.settle()
    reason = "Server must be initialized to request workspace edits"
    errors = [m["error"] for _, m in s.drain() if "error" in m]
    assert errors == [dict(code=-32600, message=reason)] and "Xone" not in s.text(), (errors, s.text())
    for keys, status in (
            ("gd", "No definition found."), ("gr", "No references found."), ("gy", "No type definition found."),
            (" k", "No configured language server supports hover"),
            (" a", "No configured language server supports code actions"),
            (" r", "No configured language server supports symbol renaming"),
            (" h", "No configured language server supports document-highlight"),
            (" s", "No language server supporting document symbols or syntax info available"),
            ("=", "No configured language server supports range formatting"),
            (":format\r", "'format': A formatter isn't available, and no language server provides formatting capabilities")):
        s.keys(ESC + keys)
        s.expect_status(status)
    s.peers[0].result(held[0], dict(capabilities=dict(hoverProvider=True)))
    s.take("textDocument/didOpen")
    s.settle()
    assert s.received() == [["initialized"]], s.received()


def empty_hover(s):
    """An empty text still opens a popup."""
    d = Session(s, hoverProvider=True)
    for value in ("", [], [""], ["", ""], dict(kind="markdown", value="")):
        d.on("hover", dict(contents=value))
        d.press(" k", "")
        assert s.screen.row(1) == "    2    ree", s.text()
        d.press(ESC)
    d.on("hover", None)
    d.press(" k", "No hover results available.")


def versions(s):
    """Versions count the edits of one document. An edit that changes nothing counts too."""
    d = Session(s, textDocumentSync=2)
    d.press(":o w/b.probe\r")
    opened = s.take("textDocument/didOpen")["params"]["textDocument"]
    assert opened["version"] == 0, opened
    s.drain()
    replace = dict(start=dict(line=0, character=0), end=dict(line=0, character=1))
    at = lambda column: dict(start=dict(line=0, character=column), end=dict(line=0, character=column))

    def changes():
        return [(m["params"]["textDocument"]["version"], m["params"]["contentChanges"])
                for _, m in s.drain() if m.get("method") == "textDocument/didChange"]

    # Every key of a burst is a change of its own.
    d.press("iab" + ESC)
    assert changes() == [(1, [dict(range=at(0), text="a")]), (2, [dict(range=at(1), text="b")])]
    d.press("ghyR")
    assert changes() == [(3, [dict(range=replace, text="a")])]
    d.press("u")
    version, items = changes()[0]
    assert version == 4, (version, items)
    # Another document has a count of its own.
    d.press(":o w/main.probe\r")
    d.press("gghrz")
    assert changes() == [(1, [dict(range=replace, text="z")])]


def leaving(s):
    """A server gets the last change, but no didClose, before it has to exit."""
    d = Session(s)
    d.press(":o w/b.probe\r")
    s.drain()
    d.press("ix" + ESC)
    s.quit()
    s.wait_closed()
    sent = [m.get("method") for _, m in s.drain()]
    assert sent == ["textDocument/didChange", "shutdown", "exit"], sent


def documents(s):
    """The server learns of a document before the answer that it was shown."""
    d = Session(s)
    d.peer.call("window/showDocument", dict(uri=d.location("b.probe", 0, 0, 0)["uri"], selection=span(40, 1, 3)))
    s.settle()
    sent = [m.get("method") or m["result"] for _, m in s.drain()]
    assert sent.index("textDocument/didOpen") < sent.index(dict(success=True)), sent
    d.at("b.probe", "41:2")


def shown_documents(s):
    """A message that came first stays, and showing the same document again leaves a jump."""
    d = Session(s)
    shown = dict(uri=d.location("b.probe", 0, 0, 0)["uri"])
    d.peer.notify("window/showMessage", dict(type=3, message="look here"))
    d.peer.call("window/showDocument", shown)
    s.settle()
    assert s.status == "look here", s.status
    d.press("l")
    d.peer.call("window/showDocument", shown)
    s.settle()
    d.press("l")
    d.at("b.probe", "1:3")
    for name, place in (("b.probe", "1:2"), ("main.probe", "1:1")):
        d.press("\x0f")
        d.at(name, place)
    # No program opens a directory of this name, which the server isn't told.
    s.drain()
    d.peer.call("window/showDocument", dict(uri="file:///", external=True))
    s.settle()
    assert [m["result"] for m in d.replies()] == [dict(success=True)]


def refreshed(s):
    """Diagnostics are asked for again before the refresh is answered. Any other version is stale."""
    s.auto["textDocument/diagnostic"] = result(dict(kind="full", items=[]))
    d = Session(s, diagnosticProvider=dict(interFileDependencies=False, workspaceDiagnostics=False))
    d.peer.call("workspace/diagnostic/refresh", None)
    s.settle()
    sent = [m.get("method") or m["id"] for _, m in s.drain()]
    assert sent == ["textDocument/diagnostic", "call"], sent
    for version, seen in ((-1, False), (1, False), (0, True), (None, True)):
        report = dict(range=span(0, 0, 3), message=f"version {version}", severity=1)
        d.peer.notify("textDocument/publishDiagnostics", dict(uri=d.location("main.probe", 0, 0, 0)["uri"],
                                                              version=version, diagnostics=[report]))
        s.settle()
        assert (report["message"] in s.text()) == seen, (version, s.text())


def annotations(s):
    d = Session(s, "[editor]\nidle-timeout = 50\n[editor.lsp]\ndisplay-inlay-hints = true\n",
                inlayHintProvider=True, documentHighlightProvider=True)
    hint = dict(position=dict(line=0, character=3), label=": T")
    d.on("inlayHint", [hint])
    d.press("ix" + ESC)
    d.shows("xon: Te two")
    # A failed or malformed answer keeps the old hints.
    s.auto["textDocument/inlayHint"] = failure
    d.press("ix" + ESC, "protocol error: ServerError(-1): boom")
    d.shows("xxon: Te two")
    d.on("inlayHint", [hint, dict(label="no position")])
    d.press("ix" + ESC)
    assert s.status.startswith("failed to parse: "), s.text()
    d.shows("xxxon: Te two")
    d.on("inlayHint", [])
    d.press("ix" + ESC)
    d.shows("xxxxone two")


def action_hints(s):
    """The marker needs an enabled action in a well-formed answer."""
    d = Session(s, '[editor]\ngutters = ["code-action-hint", "spacer", "line-numbers"]\n')
    marked = lambda: "\u22ee" in s.screen.row(0)
    action = dict(title="fix")
    for value, expected in (([action], True), (None, False), ([dict(action, disabled=dict(reason="no"))], False),
                            ([dict(title="run", command="run")], True), ([action, 5], False), ([action], True)):
        d.on("codeAction", value)
        d.press("l" if s.screen.row(22).endswith("1:1") else "h")
        time.sleep(0.4)
        s.settle()
        assert marked() == expected, (value, s.text())
    # Reports about this document ask again, others don't.
    requests = []
    for name in ("b.probe", "main.probe"):
        s.drain()
        report = dict(uri=d.location(name, 0, 0, 0)["uri"], diagnostics=[dict(range=span(0, 0, 3), message="m")])
        d.peer.raw(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics", params=report))
        time.sleep(0.4)
        s.settle()
        requests.append(sum(m.get("method") == "textDocument/codeAction" for _, m in s.drain()))
    assert requests == [0, 1], requests
    # Stopping the server keeps the marker until the selection changes.
    d.press("h")
    time.sleep(0.4)
    s.settle()
    assert marked(), s.text()
    d.press(":lsp-stop\r")
    time.sleep(0.4)
    s.settle()
    assert marked(), s.text()
    d.press("l")
    assert not marked(), s.text()


def asked(d, name):
    """The requests of one kind since the last look. Each one cancels an equal one before it."""
    d.s.settle()
    spans = [m["params"].get("range") or m["params"]["position"]
             for _, m in d.s.drain() if m.get("method") == "textDocument/" + name]
    return [item for i, item in enumerate(spans) if spans[i + 1:i + 2] != [item]]


def highlight_events(s):
    """Setting a selection asks for highlights, even where it already was. Focusing a split does not."""
    d = Session(s, "[editor.lsp]\nauto-document-highlight = true\n", documentHighlightProvider=True)
    at = lambda column, row=0: dict(line=row, character=column)
    for keys, expected in (("l", [at(1)]), ("h", [at(0)]), ("h", [at(0)]), (";", [at(0)]), ("v", [at(0)]), (ESC, []),
                           ("zz", []), (":vs\r", [at(0)]), ("\x17w", []), ("j", [at(0, 1)]), ("\x17w", []),
                           ("i", [at(0)]), ("x", [at(1)]), (ESC, []), ("\x17w", []), (":o w/b.probe\r", [at(0)]), ("ga", []),
                           ("u", [at(0)])):
        s.keys(keys)
        asks = asked(d, "documentHighlight")
        assert asks == expected, (keys, asks, expected)


def hint_events(s):
    """New reports concern every split with the document. The marker needs no answer for the same place again."""
    d = Session(s, '[editor]\ngutters = ["code-action-hint", "line-numbers"]\n')
    d.on("codeAction", [dict(title="fix")])
    place = lambda row, a, b: dict(start=dict(line=row, character=a), end=dict(line=row, character=b))
    top, second, lower = place(0, 0, 1), place(0, 1, 2), place(1, 0, 1)

    def report(name):
        d.peer.notify("textDocument/publishDiagnostics", dict(
            uri=(d.root / name).as_uri(), diagnostics=[dict(range=span(0, 0, 3), message="m")]))

    steps = (("l", [second]), ("h", [top]), ("h", [top]), (ESC, []), (":vs\r", [top]), ("\x17w", []), ("j", [lower]),
             ("\x17w", []), (None, [top, lower]), (":o w/b.probe\r", [top]), (None, [lower]), ("ga", []))
    for keys, expected in steps:
        s.keys(keys) if keys else report("main.probe")
        time.sleep(0.4)
        asks = asked(d, "codeAction")
        assert sorted(asks, key=str) == sorted(expected, key=str), (keys, asks, expected)
        d.shows("\u22ee")


def unmarked(s):
    """A document hides the diagnostics that its language turns off. The pickers and totals keep them."""
    bar = '[editor.statusline]\nright = ["diagnostics", "workspace-diagnostics", "position"]\n'
    hidden = '{name = "one", except-features = ["diagnostics"]}'
    d = Session(s, bar, languages=LANGUAGES.replace('language-servers = ["one"]', f"language-servers = [{hidden}]"))

    def report(name, *items):
        d.peer.notify("textDocument/publishDiagnostics", dict(uri=(d.root / name).as_uri(), diagnostics=list(items)))
        s.settle()

    report("main.probe", dict(range=span(0, 0, 3), message="first", severity=1))
    report("b.probe", dict(range=span(0, 0, 3), message="second", severity=2))
    assert s.screen.row(22).split()[-6:] == ["W", "\u25cf", "1", "\u25cf", "1", "1:1"], s.text()
    d.press("]d")
    d.at("main.probe", "1:1")
    d.press(" d")
    d.shows("ERROR", "first")
    d.press(ESC + " D")
    d.shows("first", "second")
    d.press(ESC + ":o w/b.probe\r")
    assert "second" not in s.text(), s.text()
    # Stopping the server empties the pickers, but the totals stay.
    d.press(":lsp-stop\r")
    assert s.screen.row(22).split()[-6:] == ["W", "\u25cf", "1", "\u25cf", "1", "1:1"], s.text()
    d.press(" D")
    assert "first" not in s.text(), s.text()


def shared_server(s):
    """Two languages share a server. Each of them filters its features."""
    other = """
[[language]]
name = "other"
scope = "source.other"
file-types = ["other"]
language-servers = [{name = "one", except-features = ["hover"]}]
"""
    d = Session(s, languages=LANGUAGES + other, colorProvider=True)
    (d.root / "c.other").write_text("one\n")
    d.on("hover", dict(contents="explained"))
    d.press(":o w/c.other\r")
    d.press(" k", "No configured language server supports hover")
    d.press(":vs w/main.probe\r")
    d.press(" k")
    d.shows("explained")
    assert len(s.peers) == 1, s.peers


def stopped(s):
    """Stopping a server ends the requests that it has yet to answer."""
    d = Session(s, hoverProvider=True)
    for name, keys, status in (("hover", " k", "No hover results available."), ("definition", "gd", "No definition found."),
                               ("rename", " rz\r", "server closed the stream"), ("codeAction", " a", "No code actions available")):
        d.hold(name)
        d.press(keys)
        s.wait(lambda: d.held, name)
        d.press(":lsp-stop\r")
        s.wait(lambda: s.status == status, status)
        d.press(":lsp-restart\r")
        s.take("textDocument/didOpen")


def rejected(s):
    """A server that fails to initialize is unused, without a message."""
    s.configure(LANGUAGES)
    (s.base / "main.probe").write_text("one\n")
    s.auto["initialize"] = failure
    s.start(s.base / "main.probe")
    time.sleep(0.5)
    s.settle()
    assert s.status == "Loaded 1 file.", s.text()
    s.keys("gd")
    s.settle()
    assert s.status == "No definition found.", s.text()
    # Its input is closed, so nothing can follow.
    s.keys(":lsp-stop\r")
    s.settle()
    assert s.received() == [["initialize"]], s.received()


def covering_popups(s):
    """A late hover opens at the text cursor, above a picker or prompt, and takes the next key first."""
    d = Session(s, hoverProvider=True)
    for keys, shown in ((" f", "│ >"), (":ab", ":ab"), ("/", "search:")):
        d.reset()
        d.hold("hover")
        d.press("j k" + keys)
        d.shows(shown)
        d.release(dict(contents="explained"))
        assert "explained" in s.screen.row(3), s.text()
        d.press(ESC)
        assert "explained" not in s.text(), s.text()
        d.shows(shown)
        d.press(ESC)


def launched(s):
    """A server sees its resolved path as its name, and its environment replaces variables of the editor."""
    report = s.base / "launched.txt"
    line = f'echo "$0 $ONE $HOME" > {report}; exec {sys.executable} -I {s.base}/relay.py {s.path}'
    command = f"command = 'sh'\nargs = ['-c', {json.dumps(line)}]\n"
    variables = "environment = { ONE = 'a=b $HOME', HOME = '/other', PATH = '/none' }"
    Session(s, languages=LANGUAGES.replace("@relay@", command + variables))
    assert report.read_text() == f"{shutil.which('sh')} a=b $HOME /other\n", report.read_text()


def large_document(s):
    """Only messages from a server have a size limit."""
    d = Session(s)
    size = 65 << 20
    (s.base / "large.probe").write_text(("x" * 1023 + "\n") * (size >> 10))
    s.keys(f":open {s.base}/large.probe\r")
    opened = s.wait(lambda: next((m for m in s.peers[0].queue if m.get("method") == "textDocument/didOpen"), None),
                    "large didOpen", 60)
    assert len(opened["params"]["textDocument"]["text"]) == size
    d.press("gg")
    s.expect_status("")


def covering_menus(s):
    """A late answer opens above the picker or prompt, which comes back when it closes."""
    d = Session(s, renameProvider=dict(prepareProvider=True))
    actions = [dict(title="one fix", kind="quickfix"), dict(title="other fix")]
    d.on("documentSymbol", [dict(name=name, kind=12, range=span(row, 0, 3), selectionRange=span(row, 0, 3))
                            for row, name in enumerate(("alpha", "beta"))])
    # A list of places covers the symbols, which keep their query.
    d.hold("references")
    d.press("gr")
    d.press(" s")
    d.press("al")
    d.shows("alpha", "1/2")
    d.release([d.location("main.probe", 0, 0, 1), d.location("b.probe", 1, 0, 1)])
    d.shows("w/b.probe", "2/2")
    d.press(ESC)
    d.shows("alpha", "1/2")
    # The code actions open at the text cursor. The menu takes Return, and a letter reaches the picker.
    for keys, shown in (("\r", "beta"), ("p", "1/2")):
        d.reset()
        d.hold("codeAction")
        d.press(" a")
        d.press(" s")
        d.release(actions)
        assert "one fix" in s.screen.row(1) and "other fix" in s.screen.row(2), s.text()
        d.press(keys)
        d.shows("alpha", shown)
        assert "other fix" not in s.text(), s.text()
        d.press(ESC)
    d.reset()
    d.hold("codeAction")
    d.press(" a")
    d.press(":foo")
    d.release(actions)
    d.shows("one fix", ":foo")
    d.press(ESC)
    assert s.screen.row(23) == ":foo" and "one fix" not in s.text(), s.text()
    d.press(ESC)
    # The question for a new name waits above the symbols.
    d.reset()
    d.hold("prepareRename")
    d.press(" r")
    d.press(" s")
    d.release(span(0, 0, 3))
    d.shows("rename-to:one", "alpha")
    d.press("X")
    d.shows("rename-to:oneX")
    d.press(ESC)
    d.shows("alpha", "2/2")
    assert "rename-to:" not in s.text(), s.text()


def preview_marks(s):
    """The preview of a file that no buffer holds underlines its diagnostics."""
    full = screen.Screen(ROWS, COLUMNS)
    feed = s.screen.feed
    s.screen.feed = lambda chunk: (feed(chunk), full.feed(chunk))
    d = Session(s)
    d.peer.notify("textDocument/publishDiagnostics",
                  dict(uri=(d.root / "b.probe").as_uri(),
                       diagnostics=[dict(range=span(1, 2, 4), message="bad", severity=1)]))
    s.settle()
    d.press(" D")
    row = next(row for row in full.cells if "line 1 " in "".join(ch for ch, _ in row))
    left = "".join(ch for ch, _ in row).index("line 1")
    marked = [x - left for x in range(left, COLUMNS) if row[x][1][3]]
    assert marked == [2, 3], (marked, s.text())


def diagnostic_lines(s):
    """The more permissive filter applies until the cursor has rested on its line."""
    d = Session(s, '[editor.inline-diagnostics]\ncursor-line = "hint"\nother-lines = "error"\n')
    items = [dict(range=span(0, 0, 3), message="first", severity=2), dict(range=span(1, 0, 3), message="second", severity=3)]
    d.peer.raw(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                    params=dict(uri=d.location("main.probe", 0, 0, 0)["uri"], diagnostics=items)))
    s.settle()
    d.shows("\u2514\u2500first")
    d.press("j")
    d.shows("\u2514\u2500second")
    # Insert mode never finishes the wait.
    d.press("ik")
    d.press("\x1b[A")
    d.shows("\u2514\u2500first")


def failed_save(s):
    """A failed request for save actions leaves the file alone and the document modified."""
    d = Session(s, languages=LANGUAGES.replace("[[language]]", '[[language]]\ncode-actions-on-save = ["source.x"]'),
                codeActionProvider=dict(resolveProvider=True))
    error = "protocol error: ServerError(-1): boom"
    disk = (d.root / "main.probe").read_text
    s.auto["textDocument/codeAction"] = failure
    d.press("iq" + ESC)
    d.press(":w\r", "Async job failed: " + error)
    d.press(":wq\r", "'write-quit': " + error)
    d.on("codeAction", [5])
    d.press(":w\r")
    assert s.status.startswith("Async job failed: failed to parse: data did not match any variant"), s.text()
    assert disk().startswith("one two") and "[+]" in s.screen.row(22), s.text()
    d.press(":w --no-code-actions\r")
    assert disk().startswith("qone two"), s.text()
    # An action that cannot be resolved is skipped.
    s.auto["codeAction/resolve"] = failure
    d.on("codeAction", [dict(title="x", kind="source.x", edit=d.edit("fixed "))])
    d.press("iz" + ESC)
    d.press(":w\r")
    assert disk().startswith("qzone two"), disk()


def slow_format(s):
    """Saving waits for a formatter as long as the server's own timeout allows."""
    d = Session(s, languages=LANGUAGES.replace("[[language]]", "[[language]]\nauto-format = true"),
                documentFormattingProvider=True)
    d.hold("formatting")
    d.press(":w\r")
    time.sleep(5.5)
    d.release([insert("formatted ")])
    s.wait(lambda: (d.root / "main.probe").read_text().startswith("formatted one"), "save")


def parallel_saves(s):
    """Saves ask their servers at once. One that waits stops neither typing nor the next save."""
    d = Session(s, languages=LANGUAGES.replace("[[language]]", '[[language]]\ncode-actions-on-save = ["source.x"]'))
    d.hold("codeAction")
    fix = dict(title="x", kind="source.x")
    read = lambda name: (d.root / name).read_text()
    d.press("ia" + ESC)
    d.press(":w\r")
    d.press("ib" + ESC)
    assert len(d.held) == 1 and "$/cancelRequest" not in methods(s)
    assert read("main.probe") == FILES["main.probe"], s.text()
    # The edit belongs to an older text. The document is still saved.
    d.peer.result(d.held.pop(), [dict(fix, edit=d.edit("stale "))])
    s.wait(lambda: read("main.probe") == "ab" + FILES["main.probe"], "save")
    s.settle()
    d.press("ic" + ESC)
    d.press(":w\r")
    d.press(":w\r")
    assert len(d.held) == 2, d.held
    d.held.clear()
    d.press(":o w/b.probe\r")
    d.press("ic" + ESC)
    d.press(":wa\r")
    assert len(d.held) == 2, d.held
    for message in d.held:
        d.peer.result(message, [dict(fix, edit=dict(changes={message["params"]["textDocument"]["uri"]: [insert("x")]}))])
    for name, text in ("b.probe", "xcline"), ("main.probe", "xabcone"):
        s.wait(lambda: read(name).startswith(text), name)


def methods(s):
    return [m["method"] for _, m in s.drain() if "method" in m]


def rewrite(s, name, old, new):
    path = s.base / "config/helix" / name
    text = path.read_text()
    assert old in text, text
    path.write_text(text.replace(old, new))


def reload(s):
    s.keys(":config-reload\r")
    s.wait(lambda: s.status == "Config refreshed", "reload")
    s.settle()


def reconfigured(s):
    """New settings neither stop nor start servers for the documents that are open."""
    d = Session(s, editor="[editor.lsp]\nenable = true\n")
    d.on("hover", dict(contents="explained"))
    rewrite(s, "config.toml", "enable = true", "enable = false")
    reload(s)
    d.press("iq" + ESC)
    assert methods(s) == ["textDocument/didChange"]
    d.press(" k")
    d.shows("explained")
    d.press(ESC + ":o w/b.probe\r")
    d.press(" k", "No configured language server supports hover")
    # Enabling servers again reaches the documents that open from now on.
    d.press(":set lsp.enable true\r")
    d.press(" k", "No configured language server supports hover")
    s.drain()
    (d.root / "c.probe").write_text("new\n")
    d.press(":o w/c.probe\r")
    assert methods(s) == ["textDocument/didOpen"] and len(s.peers) == 1
    # The list of servers and features in languages.toml applies at once.
    old = 'language-servers = ["one"]'
    rewrite(s, "languages.toml", old, 'language-servers = [{name = "one", except-features = ["hover"]}]')
    reload(s)
    d.press(" k", "No configured language server supports hover")
    rewrite(s, "languages.toml", '[{name = "one", except-features = ["hover"]}]', '["one"]')
    reload(s)
    d.press(" k")
    d.shows("explained")
    assert len(s.peers) == 1


def directories(s):
    """A new working directory leaves the open documents with their servers."""
    d = Session(s)
    d.press(":cd w\r")
    assert methods(s) == []
    d.press("iq" + ESC)
    assert methods(s) == ["textDocument/didChange"]
    d.press(":o b.probe\r")
    assert methods(s)[-1:] == ["textDocument/didOpen"]
    d.press(":cd ..\r")
    assert not methods(s)


def relabeled(s):
    """Only a server that leaves or joins a document hears about its new language."""
    other = """
[[language]]
name = "other"
scope = "source.other"
file-types = ["other"]
language-servers = [{name = "one", except-features = ["hover"]}]

[[language]]
name = "third"
scope = "source.third"
file-types = ["third"]
language-servers = ["two", "one"]

[language-server.two]
@relay@
"""
    d = Session(s, languages=LANGUAGES + other)
    d.press(":set-language other\r")
    assert methods(s) == []
    d.press(" k", "No configured language server supports hover")
    d.press(":set-language third\r")
    assert [(i, m["method"]) for i, m in s.drain()] == [
        (1, "initialize"), (1, "initialized"), (1, "textDocument/didOpen")]
    d.press(":set-language text\r")
    assert sorted((i, m["method"]) for i, m in s.drain()) == [
        (0, "textDocument/didClose"), (1, "textDocument/didClose")]
    d.press(":set-language probe\r")
    assert [(i, m["method"]) for i, m in s.drain()] == [(0, "textDocument/didOpen")]


def crashed(s):
    """Documents keep a server that exits. It fails every request until they get another one."""
    d = Session(s)
    d.press(":o w/b.probe\r")
    d.peer.close()
    s.settle()
    assert s.status == "Language server exited: one", s.text()
    d.press("ga k", "No hover results available.")
    d.press("gd", "No definition found.")
    d.press(" a", "No code actions available")
    d.press(" rx\r", "server closed the stream")
    d.press(":w\r")
    assert "written" in s.status and len(s.peers) == 1, s.text()
    (d.root / "c.probe").write_text("new\n")
    d.press(":o w/c.probe\r")
    assert len(s.peers) == 2
    d.on("hover", dict(contents="explained"))
    d.press(" k")
    d.shows("explained")
    d.press(ESC + "ga k", "No hover results available.")
    d.press(":lsp-restart\r")
    d.press(" k")
    d.shows("explained")


def leftover_marks(s):
    """Marks of a restarted server stay beside the new ones, without the gutter's dot."""
    d = Session(s)

    def publish(peer, start, message):
        peer.notify("textDocument/publishDiagnostics", dict(
            uri=(d.root / "main.probe").as_uri(), diagnostics=[dict(range=span(0, start, start + 2), message=message)]))
        s.settle()

    publish(d.peer, 0, "before")
    assert s.screen.row(0).startswith("\u25cf"), s.text()
    d.press(":lsp-restart\r")
    d.shows("before")
    assert not s.screen.row(0).startswith("\u25cf"), s.text()
    publish(s.peers[1], 4, "after")
    d.press("gl")
    d.shows("after")
    reload(s)
    assert s.screen.row(0).startswith("\u25cf"), s.text()
    d.press("gh")
    assert "before" not in s.text(), s.text()


CASES = [locations, late, repeated, signatures, covered_signatures, spellings, slow_details, renames, prepares,
         commands, exits, questions, covering_questions, starting,
         empty_hover, versions, leaving, documents, annotations,
         action_hints, highlight_events, hint_events, unmarked, shared_server,
         reconfigured, directories, relabeled, crashed, leftover_marks,
         stopped, rejected, covering_popups, launched, large_document, covering_menus, preview_marks,
         diagnostic_lines, failed_save, slow_format, parallel_saves,
         shown_documents, refreshed]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    parser.add_argument("names", nargs="*")
    args = parser.parse_args()
    cases = [case for case in CASES if not args.names or case.__name__ in args.names]
    for exe in editors(args.reference):
        for case in cases:
            with script(exe) as s:
                case(s)
        print(f"{len(cases)} language command sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
