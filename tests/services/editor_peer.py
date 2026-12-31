#!/usr/bin/env python3
"""A local language server fixture for editor.py."""
import json
import os
import sys
import time
import traceback
from pathlib import Path

from peer import read, write


def span():
    return dict(start=dict(line=0, character=0), end=dict(line=0, character=2))


def run(log):
    uri = (Path.cwd() / "main.rs").as_uri()
    other = (Path.cwd() / "more text.rs").as_uri()
    renamed = (Path.cwd() / "renamed helper.rs").as_uri()
    created = (Path.cwd() / "modules" / "new file.rs").as_uri()
    choices = [dict(title="Dismiss"), dict(title="Proceed", data=dict(target=42))]
    dialog = os.environ.get("REQUEST_DIALOG")
    tree = json.loads(Path('resources.json').read_text()) if 'TREE_EDIT' in os.environ else None
    versions = {}
    texts = {}
    completion_ids = set()
    while message := read():
        method = message.get("method")
        p = message.get("params")
        doc = (p or {}).get("textDocument", {})
        file = doc.get("uri", "")
        print(method or ("reply:" + str(message["id"])), Path(file).name, file=log, flush=True)
        if method == "textDocument/completion":
            completion_ids.add(message["id"])
        elif method == "$/cancelRequest" and p["id"] in completion_ids:
            print("cancelled completion", p["id"], file=log, flush=True)
        if tree and file:
            print("path", method, file, file=log, flush=True)
        result = None
        if method == "initialize":
            snippets = p["capabilities"]["textDocument"]["completion"]["completionItem"]["snippetSupport"]
            assert snippets == ("EXPECT_OPTIONS" not in os.environ)
            options = dict(filters=[dict(pattern=dict(glob="**/*.rs", matches="file"))])
            workspace = dict(fileOperations=dict(didCreate=options, didRename=options, didDelete=options))
            if tree:
                folder = dict(filters=[dict(pattern=dict(glob="**", matches="folder"))])
                workspace["fileOperations"] = dict(willRename=folder, didRename=folder,
                                                   willDelete=folder, didDelete=folder)
            if "WILL_OPERATIONS" in os.environ:
                operations = p["capabilities"]["workspace"]["fileOperations"]
                assert all(operations["will" + name] for name in ("Create", "Rename", "Delete"))
                workspace["fileOperations"].update(willCreate=options, willRename=options, willDelete=options)
            result = dict(capabilities=dict(textDocumentSync=dict(change=1, save=True),
                                             workspace=workspace, hoverProvider=True,
                                             documentLinkProvider=dict(resolveProvider="LINK_RESOLVE" in os.environ),
                                             workspaceSymbolProvider=True, documentSymbolProvider=True,
                                             referencesProvider=True, documentHighlightProvider=True,
                                             codeActionProvider=True,
                                             executeCommandProvider=dict(commands=["fixture.request", "fixture.after"]),
                                             signatureHelpProvider=({} if "INITIAL_SIGNATURE" in os.environ else
                                                                    dict(triggerCharacters=["(", ","])),
                                             renameProvider=dict(prepareProvider=True),
                                             completionProvider=dict(resolveProvider="RESOLVE_ITEM" in os.environ)))
            if os.environ.get("HOLD_COMPLETION") == "first":
                result["capabilities"]["positionEncoding"] = "utf-8"
        elif tree and method in ("workspace/willRenameFiles", "workspace/didRenameFiles",
                                 "workspace/willDeleteFiles", "workspace/didDeleteFiles"):
            print(method, json.dumps(p["files"]), file=log, flush=True)
            if method.startswith("workspace/did"):
                continue
            if method == "workspace/willDeleteFiles" and "REPLACE_DIRECTORY" in os.environ:
                Path("old").rename("saved")
                Path("old").symlink_to("protected", target_is_directory=True)
            result = tree.get("before")
            if result and p["files"][0].get("oldUri") != result.get("only", p["files"][0].get("oldUri")):
                result = None
        elif method == "workspace/willRenameFiles":
            assert p["files"] == [dict(oldUri=uri, newUri=(Path.cwd() / "moved.rs").as_uri())]
            assert (Path.cwd() / "main.rs").exists() and not (Path.cwd() / "moved.rs").exists()
            write(dict(jsonrpc="2.0", id="cfg", method="workspace/configuration", params=dict(items=[])))
            reply = read()
            assert reply["id"] == "cfg" and reply["result"] == [], reply
            result = dict(documentChanges=[
                dict(textDocument=dict(uri=key, version=versions.get(key)),
                     edits=[dict(range=span(), newText="moved")]) for key in (uri, other)])
        elif method == "workspace/willCreateFiles":
            assert p["files"] == [dict(uri=created)], p
            assert not (Path.cwd() / "modules/new file.rs").exists()
            end = span()["end"]
            result = dict(changes={uri: [dict(range=dict(start=end, end=end), newText="+new")]})
        elif method == "workspace/willDeleteFiles":
            assert p["files"] == [dict(uri=other)]
            assert (Path.cwd() / "more text.rs").exists()
            result = dict(changes={uri: [dict(range=span(), newText="PR")]})
        elif method == "workspace/didRenameFiles":
            if "RENAME_HELPER" in os.environ:
                assert p["files"] == [dict(oldUri=other, newUri=renamed)], p
                continue
            assert p["files"] == [dict(oldUri=uri, newUri=(Path.cwd() / "moved.rs").as_uri())]
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="RENAMED")))
            continue
        elif method == "workspace/didCreateFiles":
            assert "FILE_RESOURCES" in os.environ and p["files"] == [dict(uri=created)], p
            continue
        elif method == "workspace/didDeleteFiles":
            target = uri if "DELETE_ACTIVE" in os.environ else other
            assert p["files"] == [dict(uri=target)]
            continue
        elif method == "textDocument/codeAction" and "CHECK_HINTS" in os.environ:
            start = p["range"]["start"]["character"]
            assert p["context"]["diagnostics"][0]["code"] == 73
            if p["context"]["triggerKind"] == 2:
                print("AUTO" + str(start), file=log, flush=True)
                if start == 0:
                    result = [dict(title="Automatic only", command="example")]
                else:
                    result = [dict(title="Disabled", disabled=dict(reason="fixture"))]
                    write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="NOHINT")))
            else:
                print("MANUAL" + str(start), file=log, flush=True)
                result = [dict(title="Manual action", command="manual")]
        elif tree and method == "textDocument/codeAction":
            changes = tree["changes"]
            result = [dict(title="Organize folder", command="fixture.request")]
        elif method == "textDocument/codeAction":
            def edit(file, name):
                return dict(textDocument=dict(uri=file, version=versions.get(file)),
                            edits=[dict(range=span(), newText=name)])

            changes = [edit(uri, "ok"), edit(other, "fn"),
                       dict(kind="rename", oldUri=other, newUri=renamed),
                       edit(renamed, "helper"), edit(uri, "helper")]
            # The earlier edit of this document has advanced its version.
            changes[-1]["textDocument"]["version"] = None
            if "DELETE_ACTIVE" in os.environ:
                changes = [dict(kind="delete", uri=uri)]
                result = [dict(title="Delete document", command="fixture.request")]
            elif "FILE_RESOURCES" in os.environ:
                create = dict(kind="create", uri=created,
                              options=dict(overwrite="OVERWRITE" in os.environ))
                zero = dict(line=0, character=0)
                changes = [dict(kind="create", uri=uri, options=dict(ignoreIfExists=True)),
                           dict(kind="delete", uri=renamed, options=dict(ignoreIfNotExists=True)),
                           create,
                           dict(textDocument=dict(uri=created, version=None), edits=[
                               dict(range=dict(start=zero, end=zero), newText="generated\n")]),
                           dict(kind="delete", uri=other)]
                if "REJECT_RESOURCES" in os.environ:
                    changes.append(dict(kind="delete", uri=Path.cwd().as_uri()))
                result = [dict(title="Organize files", command="fixture.request")]
            elif "APPLY_REQUEST" in os.environ:
                result = [dict(title="Rename helper", command="fixture.request")]
            else:
                result = [dict(title="Rename helper", kind="refactor",
                               edit=dict(documentChanges=changes),
                               command=dict(command="fixture.after", title="Verify", arguments=[777]))]
        elif method == "workspace/executeCommand":
            if p["command"] == "fixture.request":
                write(dict(jsonrpc="2.0", method="workspace/applyEdit", id="rename/helper",
                           params=dict(edit=dict(documentChanges=changes))))
            else:
                assert p == dict(command="fixture.after", arguments=[777]), p
                assert texts == {uri: "helper\n", renamed: "helper();\n"}, texts
                write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="AFTERRENAME")))
        elif not method and message["id"] == "progress":
            assert message["result"] is None, message

            def progress(kind, **fields):
                write(dict(jsonrpc="2.0", method="$/progress",
                           params=dict(token="build", value=dict(kind=kind, **fields))))

            def wait_for(phase):
                until = time.monotonic() + 5
                while not Path("progress-" + phase).exists():
                    assert time.monotonic() < until, phase
                    time.sleep(0.01)

            progress("begin", title="Analysis", message="Checking workspace", percentage=7)
            wait_for("report")
            progress("report", percentage=42)
            wait_for("end")
            progress("end")
            continue
        elif not method and message["id"] == "display":
            assert message["result"] == {"success": os.environ["SHOW_DOCUMENT"] != "directory"}, message
            print("DOCUMENT-REPLIED", file=log, flush=True)
            continue
        elif not method and message["id"] == "select":
            assert message["result"] == (choices[1] if dialog == "accept" else None), message
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="DIALOGREPLIED")))
            continue
        elif tree and not method and message["id"] == "rename/helper":
            print(message["result"], file=log, flush=True)
            status = "ACCEPTED" if message["result"]["applied"] else "DENIED"
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message=status)))
            continue
        elif not method and message["id"] == "rename/helper":
            assert message["result"]["applied"] == (
                "REJECT_RENAME" not in os.environ and "REJECT_RESOURCES" not in os.environ), message
            if "REJECT_RESOURCES" in os.environ:
                assert message["result"]["failedChange"] == 5, message
            elif "REJECT_RENAME" in os.environ:
                assert message["result"]["failedChange"] == 2, message
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="APPLIED")))
            continue
        elif method == "workspace/symbol":
            query = p["query"]
            print("query=" + query, file=log, flush=True)
            if query == "":
                result = [dict(name="InitialSymbol", kind=12, location=dict(uri=uri, range=span()))]
            elif query == "ta":
                result = [dict(name="TargetInitial", kind=12, location=dict(uri=other, range=span()))]
            elif query == "tar":
                result = [dict(name="TargetFinal", kind=12, location=dict(uri=other, range=span()))]
            elif query == "needle":
                result = [dict(name="WrongPath", kind=6, containerName="peer", location=dict(uri=uri, range=span())),
                          dict(name="WrongKind", kind=5, containerName="peer", location=dict(uri=other, range=span())),
                          dict(name="Chosen", kind=6, containerName="peer", location=dict(uri=other, range=span()))]
            elif query == "slow":
                time.sleep(0.35)
                result = [dict(name="SlowTarget", kind=12, location=dict(uri=other, range=span()))]
            else:
                result = []
        elif method == "textDocument/documentSymbol":
            result = [dict(name="CurrentSymbol", kind=12, range=span(), selectionRange=span())]
            if "PICKER_COLUMNS" in os.environ:
                short = span()
                short["start"]["character"] = 1
                result = [dict(name="CurrentSymbol", kind=12, location=dict(uri=uri, range=span())),
                          dict(name="Chosen", kind=5, containerName="support", location=dict(uri=uri, range=short))]
        elif method == "textDocument/documentHighlight":
            result = [dict(range=span())]
        elif method == "textDocument/references":
            assert not p["context"]["includeDeclaration"]
            result = [dict(uri=other, range=span())]
        elif method == "textDocument/didOpen":
            assert file not in versions
            versions[file] = doc["version"]
            texts[file] = doc["text"]
            if file == (Path.cwd() / "created.rs").as_uri():
                write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="CREATED")))
            if file == uri:
                reports = [dict(range=span(), severity=2, message="Rename this call", source="lint", code=73)]
                if "MOTION_DIAGNOSTICS" in os.environ:
                    for col in (3, 6, 9, 12):
                        target = span()
                        target["start"]["character"] = col
                        target["end"]["character"] = col + 2
                        reports.append(dict(range=target, severity=2, message=f"Diagnostic {col}", source="lint"))
                if "PICKER_COLUMNS" in os.environ:
                    reports.append(dict(range=span(), severity=1, message="Adjacent failure", source="probe", code="E42"))
                    write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                               params=dict(uri=other, diagnostics=[
                                   dict(range=span(), severity=1, message="Other failure", source="probe", code="E42")])))
                write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                           params=dict(uri=uri, diagnostics=reports)))
            continue
        elif method == "textDocument/didChange":
            assert doc["version"] > versions[file]
            versions[file] = doc["version"]
            texts[file] = p["contentChanges"][0]["text"]
            if "REPEAT_DIAGNOSTICS" in os.environ and texts[file] == "head\npr\n":
                hint = dict(range=span(), severity=4, message="Hidden Hint", source="other")
                write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                           params=dict(uri=uri, version=doc["version"], diagnostics=[hint, *reports])))
                write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="REPORTED")))
            continue
        elif method == "textDocument/didClose":
            del versions[file]
            del texts[file]
            continue
        elif method == "textDocument/didSave":
            if "DELETE_ACTIVE" in os.environ:
                assert file == uri and texts[file] == "pr(saved)\n"
                write(dict(jsonrpc="2.0", method="window/showMessage",
                           params=dict(type=3, message="RESTORED")))
            elif file in (other, renamed, created):
                write(dict(jsonrpc="2.0", method="window/showMessage",
                           params=dict(type=3, message="SAVEDOTHER")))
            continue
        elif method == "textDocument/documentLink":
            result = [dict(range=span(), target=other)] if p["textDocument"]["uri"] == uri else []
            if result and "LINK_RESOLVE" in os.environ:
                result.extend([dict(range=span(), data=17), dict(range=span(), data=19)])
        elif method == "documentLink/resolve":
            assert p["data"] == 17
            time.sleep(0.08)
            result = dict(p, target=renamed)
        elif method == "textDocument/signatureHelp":
            assert "context" not in p, p
            if "INITIAL_SIGNATURE" in os.environ:
                position = p["position"]["character"]
                if position == 0:
                    result = dict(signatures=[dict(label="initial()", documentation="INITIAL")])
                print("POSITION", position, file=log, flush=True)
            elif texts[file].startswith("pr(") and ")" not in texts[file][:p["position"]["character"]]:
                extra = " UPDATED" if p["position"]["character"] > 3 else ""
                if extra and "DELAY_SIGNATURE" in os.environ:
                    write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="WAITING")))
                    until = time.monotonic() + 5
                    while not Path("resume-signature").exists():
                        assert time.monotonic() < until
                        time.sleep(0.01)
                result = dict(signatures=[dict(label="pr(argument)", documentation="SIGNATURE",
                                               parameters=[dict(label=[3, 11], documentation="PARAMETER")]),
                                          dict(label="pr()", documentation="OVERLOAD" + extra)])
        elif method == "textDocument/hover":
            if os.environ.get("HOVER_PAGE") == "Secondary":
                time.sleep(0.08)
            result = dict(contents=os.environ.get("HOVER_PAGE", "Display the argument"))
        elif method == "textDocument/prepareRename":
            result = dict(range=span(), placeholder="oldName")
        elif method == "textDocument/rename":
            assert p["newName"] == "newName", p
            edit = dict(range=span(), newText="newName")
            if other in versions:
                assert texts[other] == "pr(); // unsaved\n", texts[other]
                result = dict(documentChanges=[
                    dict(textDocument=dict(uri=key, version=versions[key]), edits=[edit])
                    for key in (uri, other)])
            else:
                result = dict(changes={uri: [edit], other: [edit]})
        elif method == "textDocument/completion":
            held = os.environ.get("HOLD_COMPLETION")
            repeated = held == "restart" and Path("release").is_file()
            if held and held != "first":
                if held != "second":
                    write({"jsonrpc": "2.0", "method": "window/showMessage",
                           "params": {"type": 3, "message": "WAITING"}})
                until = time.monotonic() + 6
                while not Path("release").is_file() and time.monotonic() < until:
                    time.sleep(0.005)
            case = os.environ.get("FILTER_ITEMS")
            if case and p["context"]["triggerKind"] == 3:
                assert case == "incomplete" and texts[uri] == "pri\n", (case, texts)
                end = dict(line=0, character=3)
                assert p["position"] == end
                result = [dict(label="priorityResult", kind=3,
                               textEdit=dict(range=dict(start=span()["start"], end=end), newText="priority()"))]
            elif case:
                assert p["position"] == span()["end"] and p["context"]["triggerKind"] == 1, p
                edits = [] if case != "additional" else [
                    dict(range=dict(start=dict(line=0, character=3), end=dict(line=0, character=7)),
                         newText="other")]
                result = dict(isIncomplete=case == "incomplete", items=[
                    dict(label="print", kind=3, additionalTextEdits=edits,
                         textEdit=dict(range=span(), newText="printed")),
                    dict(label="property", preselect=True, kind=3),
                    dict(label="peek", preselect=True, kind=3, textEdit=dict(range=span(), newText="peeked"))])
            elif os.environ.get("RESOLVE_ITEM") == "rapid":
                result = [dict(label=f"print{i}", detail=f"DETAIL{i}", kind=3) for i in range(2)]
            elif os.environ.get("RESOLVE_ITEM") in ("complete", "empty"):
                extra = dict(range=dict(start=dict(line=1, character=0), end=dict(line=1, character=4)),
                             newText="there")
                result = [dict(label="print", kind=3, detail="print()", documentation="BEFORE",
                               textEdit=dict(range=span(), newText="printed"),
                               additionalTextEdits=[extra] if os.environ["RESOLVE_ITEM"] == "complete" else [])]
            elif "INITIAL_SIGNATURE" in os.environ:
                assert p["position"]["character"] == 0
                result = [dict(label="printLine", kind=3)]
            elif "INSERT_REPLACE" in os.environ:
                assert p["position"] == span()["end"], p
                replace = dict(start=span()["start"], end=dict(line=0, character=5))
                result = [dict(label="print", kind=3, documentation="PREVIEWDOC",
                               textEdit=dict(insert=span(), replace=replace, newText="SUGGESTED"))]
            else:
                assert p["position"] == span()["end"], p
                snippet = os.environ.get("TEST_SNIPPET", "print(${1:input})$0")
                if repeated:
                    snippet = "fresh"
                if held in ("first", "second"):
                    snippet = "print" + held.title()
                label = snippet if held in ("first", "second") else "print"
                result = [dict(label=label, kind=3, insertTextFormat=2,
                               textEdit=dict(range=span(), newText=snippet))]
        elif method == "completionItem/resolve" and os.environ.get("RESOLVE_ITEM") == "rapid":
            print("request:", p["label"], file=log, flush=True)
            result = dict(p, documentation="DOC" + p["label"])
        elif method == "completionItem/resolve":
            assert p["label"] == "print"
            if "NO_REPLY" in os.environ:
                continue
            result = dict(p, detail="fn print(value)", documentation=dict(kind="markdown", value="ITEMDOC"))
            if "DELAY_RESOLVE" in os.environ:
                time.sleep(0.06)
                result["textEdit"]["newText"] = "resolved(${1:input})$0"
        elif method == "exit":
            return
        elif "id" not in message:
            continue
        write(dict(jsonrpc="2.0", id=message["id"], result=result))
        if method == "textDocument/completion" and "HOLD_COMPLETION" in os.environ:
            if held == "first":
                Path("first-replied").touch()
            else:
                write({"jsonrpc": "2.0", "method": "window/showMessage",
                       "params": {"type": 3, "message": "DONE"}})
        if method == "textDocument/hover" and "SHOW_DOCUMENT" in os.environ:
            mode = os.environ["SHOW_DOCUMENT"]
            params = dict(uri=other, takeFocus=mode == "focus",
                          selection=dict(start=dict(line=0, character=3), end=dict(line=0, character=5)))
            if mode == "directory":
                params = dict(uri=Path.cwd().as_uri())
            elif mode == "external":
                params = dict(uri="https://example.invalid/foo?name=a%20b#frag", external=True)
            write(dict(jsonrpc="2.0", id="display", method="window/showDocument", params=params))
        if method == "textDocument/documentLink":
            if "WORK_DONE" in os.environ:
                write(dict(jsonrpc="2.0", id="progress", method="window/workDoneProgress/create",
                           params=dict(token="build")))
            elif dialog:
                write(dict(jsonrpc="2.0", method="window/showMessageRequest", id="select",
                           params=dict(type=3, message="Select a target", actions=choices)))
            else:
                write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="Peer ready")))


if __name__ == "__main__":
    with open("peer.log", "a") as out:
        try:
            run(out)
        except Exception:
            traceback.print_exc(file=out)
            sys.exit(1)
