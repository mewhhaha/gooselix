#!/usr/bin/env python3
"""A deterministic stdio language server used by integration.py."""
import json
import os
import sys
import traceback
from pathlib import Path

from peer import read, write

root = Path(os.environ["GOOSELIX_TEST_REPOSITORY"])
source = (root / "💡 test.rs").as_uri()
other = (root / "second.rs").as_uri()
logs = root / ".git" / "lsp.log"


def send(**fields):
    write({"jsonrpc": "2.0", **fields}, fragment=True)


def span(row=0, start=3, end=5):
    return {"start": {"line": row, "character": start},
            "end": {"line": row, "character": end}}


def server():
    caps = {
        "textDocumentSync": {"change": 2, "save": {"includeText": True}},
        "positionEncoding": "utf-16",
        "hoverProvider": True,
        "signatureHelpProvider": {},
        "definitionProvider": True,
        "declarationProvider": True,
        "documentHighlightProvider": True,
        "documentLinkProvider": {"resolveProvider": True},
        "completionProvider": {"resolveProvider": True},
        "documentSymbolProvider": True,
        "workspaceSymbolProvider": True,
        "referencesProvider": True,
        "renameProvider": {"prepareProvider": True},
        "codeActionProvider": {"resolveProvider": True},
        "documentFormattingProvider": True,
        "documentRangeFormattingProvider": True,
        "diagnosticProvider": {"identifier": "lint"},
        "inlayHintProvider": True,
        "executeCommandProvider": {"commands": ["fixture.apply"]},
    }
    operations = dict(filters=[dict(scheme="file", pattern=dict(glob="**/*.rs", matches="file"))])
    caps["workspace"] = dict(fileOperations=dict(
        didCreate=operations, didDelete=operations, didRename=operations))
    renamed = (root / "renamed test.rs").as_uri()
    watched = [(source, 1), (source, 3), (renamed, 1), (renamed, 3), (source, 2)]
    version = -1
    resolutions = []
    hover_count = 0
    pending = None
    while message := read():
        assert message["jsonrpc"] == "2.0"
        method = message.get("method")
        identifier = message.get("id")
        p = message.get("params")
        reply = None
        with logs.open("a") as out:
            print(method or ("reply:" + str(identifier)), file=out)
        if not method:
            assert "error" not in message
            if identifier == "configuration":
                assert message["result"] == [None]
            elif identifier == "workspace":
                assert message["result"][0]["uri"] == root.as_uri()
            elif identifier == "prompt":
                assert message["result"] == {"title": "Yes", "unrecognized": {"id": 92}}
            else:
                assert identifier == 300
            continue
        if method == "initialize":
            assert p["rootUri"] == root.as_uri(), p
            assert p["clientInfo"]["name"] == "gooselix" and p["clientInfo"]["version"]
            workspace = p["capabilities"]["workspace"]
            assert workspace["diagnostic"]["refreshSupport"]
            assert workspace["didChangeWatchedFiles"]["relativePatternSupport"]
            assert workspace["workspaceEdit"]["failureHandling"] == "abort"
            assert not workspace["workspaceEdit"]["normalizesLineEndings"]
            window = p["capabilities"]["window"]
            assert window["showMessage"]["messageActionItem"]["additionalPropertiesSupport"]
            text = p["capabilities"]["textDocument"]
            item = text["completion"]["completionItem"]
            assert item["snippetSupport"] and item["deprecatedSupport"]
            assert item["tagSupport"]["valueSet"] == [1]
            for symbol in [workspace["symbol"], text["documentSymbol"]]:
                assert symbol["symbolKind"]["valueSet"] == list(range(1, 27))
            action = text["codeAction"]
            assert action["isPreferredSupport"] and action["disabledSupport"] and action["dataSupport"]
            assert action["codeActionLiteralSupport"]["codeActionKind"]["valueSet"] == [
                "", "quickfix", "refactor", "refactor.extract", "refactor.inline", "refactor.rewrite",
                "source", "source.organizeImports", "source.fixAll"
            ]
            reply = {"capabilities": caps}
        elif method == "initialized":
            send(method="workspace/configuration", params={"items": [{"section": "x"}]}, id="configuration")
            send(method="workspace/workspaceFolders", id="workspace")
            send(method="client/registerCapability", id=300,
                 params={"registrations": [{"method": "workspace/didChangeWatchedFiles",
                                            "id": "watch",
                                            "registerOptions": {"watchers": [{"globPattern": "**/*.rs"}]}}]})
            continue
        elif method == "textDocument/didOpen":
            doc = p["textDocument"]
            assert doc["languageId"] == "rust" and doc["uri"] == source, doc
            assert doc["text"] == "💡 pr\npr\n"
            version = doc["version"]
            send(method="textDocument/publishDiagnostics", params={
                "version": version - 1, "uri": source, "diagnostics": [
                    {"range": span(), "message": "stale", "severity": 1}]})
            send(method="textDocument/publishDiagnostics", params={
                "version": version, "uri": source, "diagnostics": [
                    {"range": span(), "message": "Check pr", "severity": 2, "data": {"custom": 9}}]})
            continue
        elif method == "textDocument/diagnostic":
            assert p["identifier"] == "lint"
            reply = {"kind": "full", "items": [
                {"range": span(1, 0, 2), "severity": 1, "message": "Pull diagnostic"}]}
        elif method == "textDocument/inlayHint":
            reply = [{"position": span()["end"], "label": ": u32"}]
        elif method == "textDocument/documentLink":
            assert p == {"textDocument": {"uri": source}}
            reply = [{"range": span(1, 1, 2), "data": {"id": 79}},
                     {"range": span(1, 0, 1), "data": {"id": 77}},
                     {"range": span(1, 0, 1), "data": {"id": 777}},
                     {"range": span(1, 0, 2), "data": {"id": 78}},
                     {"range": span(0, 4, 5), "target": "https://example.invalid/"},
                     {"range": span(), "target": other},
                     {"range": span(0, 3, 4), "target": other}]
        elif method == "documentLink/resolve":
            resolutions.append((identifier, p))
            assert p["data"]["id"] == 76 + len(resolutions), resolutions
            if len(resolutions) == 3:
                # The editor should open the two distinct targets in request
                # order even though the last target arrives first.
                for request, link in reversed(resolutions):
                    target = other if link["data"]["id"] == 79 else source
                    send(id=request, result={**link, "target": target})
                resolutions.clear()
            continue
        elif method == "textDocument/hover":
            assert p["position"] == span()["start"], p
            hover_count += 1
            if hover_count > 1:
                pending = identifier
                continue
            reply = {"contents": {"kind": "markdown", "value": "💡 help"}}
        elif method == "textDocument/signatureHelp":
            reply = {"signatures": [{"label": "pr(input)", "documentation": "Show input"}]}
        elif method == "textDocument/documentHighlight":
            reply = [{"range": span()}, {"range": span(1, 0, 2)}]
        elif method == "textDocument/definition":
            reply = {"uri": source, "range": span()}
        elif method == "textDocument/declaration":
            reply = [{"targetUri": other, "targetRange": span(), "targetSelectionRange": span(0, 4, 5)}]
        elif method == "textDocument/references":
            reply = [{"uri": source, "range": span(1, 0, 2)}]
            if p["context"]["includeDeclaration"]:
                reply.insert(0, {"uri": source, "range": span()})
        elif method == "workspace/didCreateFiles":
            assert p == dict(files=[dict(uri=source)])
            continue
        elif method == "workspace/didRenameFiles":
            assert p == dict(files=[dict(oldUri=source, newUri=(root / "renamed test.rs").as_uri())])
            continue
        elif method == "workspace/didDeleteFiles":
            assert p == dict(files=[dict(uri=(root / "renamed test.rs").as_uri())])
            continue
        elif method == "textDocument/prepareRename":
            assert p["position"] == span()["start"]
            reply = {"range": span(), "placeholder": "original"}
        elif method == "textDocument/rename":
            assert p["newName"] == "print"
            reply = {"changes": {source: [{"range": span(), "newText": p["newName"]}],
                                 other: [{"range": span(), "newText": p["newName"]}]}}
        elif method in ("textDocument/formatting", "textDocument/rangeFormatting"):
            assert p["options"]["insertSpaces"] and p["options"]["tabSize"] == 4
            if "range" in p:
                assert p["range"] == span()
            reply = [{"range": span(), "newText": "PR"}]
        elif method == "textDocument/documentSymbol":
            reply = [{"name": "pr", "kind": 12, "selectionRange": span(), "range": span()}]
        elif method == "workspace/symbol":
            assert p == {"query": "p"}
            reply = [{"name": "pr", "kind": 12, "location": {"uri": other, "range": span()}}]
        elif method == "textDocument/codeAction":
            assert p["range"] == span()
            assert p["context"]["diagnostics"][0]["data"] == {"custom": 9}
            reply = [{"title": "Organize", "kind": "source.organizeImports"},
                     {"title": "Extract", "kind": "refactor.extract.method"},
                     {"title": "Prefer", "kind": "quickfix", "isPreferred": True},
                     {"title": "First", "kind": "refactor.inline"},
                     {"title": "Second", "kind": "refactor.inline"},
                     {"title": "Fix pr", "kind": "quickfix", "diagnostics": p["context"]["diagnostics"],
                      "data": {"fix": 1}},
                     {"title": "Fallback", "kind": "refactor.move", "edit": {"changes": {
                         source: [{"range": span(), "newText": "original"}]}}},
                     {"title": "Unavailable", "disabled": {"reason": "x"}}]
        elif method == "codeAction/resolve":
            if p["title"] == "Fallback":
                send(id=identifier, error={"code": -32603, "message": "Resolution unavailable"})
                continue
            assert p["data"] == {"fix": 1}
            reply = {"title": p["title"], "edit": {"documentChanges": [
                {"textDocument": {"uri": source, "version": version}, "edits": [{"range": span(), "newText": "print"}]}]}}
        elif method == "workspace/executeCommand":
            assert p["command"] == "fixture.apply"
            if "arguments" in p:
                assert p["arguments"] == [10, True, "hello world", [1, 2], {"a": "x"}], p
            send(method="window/showMessageRequest", params={"message": "Proceed?", "type": 3,
                 "actions": [{"title": "No"}, {"title": "Yes", "unrecognized": {"id": 92}}]}, id="prompt")
        elif method == "textDocument/completion":
            assert p["position"] == span()["end"]
            reply = {"isIncomplete": False, "items": [
                {"label": "print", "kind": 3, "insertTextFormat": 2, "data": {"item": 1}},
                {"label": "println", "kind": 3, "insertText": "println()"}]}
        elif method == "completionItem/resolve":
            if p["label"] == "println":
                send(id=identifier, error={"code": -32603, "message": "Resolution unavailable"})
                continue
            assert p["data"] == {"item": 1}
            reply = {**p, "documentation": {"kind": "markdown", "value": "Print a line"},
                     "textEdit": {"range": span(), "newText": "print(${1:input})$0"}}
        elif method == "$/cancelRequest":
            if p["id"] == pending:
                send(id=pending, result={"contents": "stale hover"})
                pending = None
            continue
        elif method == "textDocument/didChange":
            assert p["textDocument"]["version"] > version
            assert p["contentChanges"] == [{"range": span(0, 5, 5), "text": "int(input)"}], p
            version = p["textDocument"]["version"]
            continue
        elif method == "textDocument/didSave":
            assert p["text"] == "💡 print(input)\npr\n"
            send(method="window/showMessage", params={"type": 3, "message": "Saved"})
            continue
        elif method == "workspace/didChangeWatchedFiles":
            path, kind = watched.pop(0)
            assert p["changes"] == [{"uri": path, "type": kind}]
            continue
        elif method == "textDocument/didClose":
            assert p["textDocument"]["uri"] == source and not watched
            continue
        elif method == "shutdown":
            pass
        elif method == "exit":
            return
        else:
            raise AssertionError(message)
        assert identifier is not None, method
        send(id=identifier, result=reply)


if __name__ == "__main__":
    try:
        server()
    except Exception:
        with logs.open("a") as out:
            traceback.print_exc(file=out)
        raise
