#!/usr/bin/env python3
"""A save chain that resolves edits, changes two files and then formats."""
import os
from pathlib import Path
import subprocess
import tempfile
import traceback

from peer import read, write


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()
LANGUAGES = ('[[language]]\nname = "rust"\nauto-format = true\n'
             'code-actions-on-save = ["source.fixAll", "source.organizeImports"]\n')


def server(path, log):
    current = (path / "save.rs").as_uri()
    other = (path / "helper.rs").as_uri()
    docs = {}
    versions = {}

    def send(**params):
        write(dict(jsonrpc="2.0", **params), fragment=True)

    def reply(result):
        send(id=message["id"], result=result)

    def notify(text):
        send(method="window/showMessage", params=dict(type=3, message=text))

    def edit(length, text):
        return dict(range=dict(start=dict(line=0, character=0), end=dict(line=0, character=length)),
                    newText=text)

    def ready(verb, old, new):
        return dict(title=new, kind=verb, edit=dict(changes={current: [edit(len(old), new)]}),
                    command=dict(title="Ignore", command="should-not-run"))

    while message := read():
        method = message.get("method")
        p = message.get("params", {})
        doc = p.get("textDocument", {})
        uri = doc.get("uri")
        print(method or ("reply:" + str(message["id"])), file=log, flush=True)
        if method == "initialize":
            reply(dict(capabilities=dict(textDocumentSync=dict(change=1, save=dict(includeText=True)),
                                         hoverProvider=True, documentFormattingProvider=True,
                                         codeActionProvider=dict(resolveProvider=True))))
        elif method == "textDocument/didOpen":
            versions[uri] = doc["version"]
            docs[uri] = doc["text"]
            if uri == current:
                notify("SAVEREADY")
        elif method == "textDocument/didChange":
            assert doc["version"] > versions[uri], (doc, versions)
            versions[uri] = doc["version"]
            docs[uri] = p["contentChanges"][0]["text"]
        elif method == "textDocument/hover":
            reply(dict(contents="ready"))
        elif method == "textDocument/codeAction":
            assert p["range"] == dict(start=dict(line=0, character=0), end=dict(line=1, character=0))
            kind, = p["context"]["only"]
            if uri != current:
                reply([])
            elif kind == "source.fixAll":
                assert docs[current] == "value\n", docs
                reply([dict(title="ignored", command="bare"),
                       ready("source.fixAllExtra", "value", "wrong"),
                       dict(ready(kind, "value", "ignored"), disabled=dict(reason="off")),
                       dict(kind=kind + ".custom", title="Fix", data=8),
                       ready(kind, "fixed", "fixed2")])
            else:
                assert kind == "source.organizeImports" and docs[current] == "fixed2\n", docs
                assert docs[other] == "fixedhelper\n", docs
                reply([ready(kind, "fixed2", "ordered")])
        elif method == "codeAction/resolve":
            assert p["data"] == 8
            changes = [dict(textDocument=dict(uri=key, version=versions[key]), edits=[edit(n, value)])
                       for key, n, value in ((current, 5, "fixed"), (other, 6, "fixedhelper"))]
            reply(dict(p, edit=dict(documentChanges=changes)))
        elif method == "textDocument/formatting":
            assert p["options"]["tabSize"] == 4 and p["options"]["insertSpaces"]
            if uri != current:
                reply([])
                continue
            assert docs[current] in ("ordered\n", "value\n"), docs
            send(method="workspace/configuration", params=dict(items=[dict(section="demo")]), id=66)
            response = read()
            assert response.get("id") == 66 and response["result"] == [None], response
            if "SAVE_APPLY" in os.environ:
                moved = (path / "renamed helper.rs").as_uri()
                changes = [dict(kind="rename", oldUri=other, newUri=moved),
                           dict(textDocument=dict(uri=moved, version=None), edits=[edit(11, "updated")])]
                send(method="workspace/applyEdit", params=dict(edit=dict(documentChanges=changes)), id="on-save")
                # The changes themselves arrive before the reply.
                while (response := read()).get("id") != "on-save":
                    assert response["method"] in ("textDocument/didClose", "textDocument/didOpen",
                                                  "textDocument/didChange"), response
                    item = response["params"]["textDocument"]
                    if response["method"] == "textDocument/didOpen":
                        docs[item["uri"]] = item["text"]
                        versions[item["uri"]] = item["version"]
                    elif response["method"] == "textDocument/didChange":
                        docs[item["uri"]] = response["params"]["contentChanges"][0]["text"]
                        versions[item["uri"]] = item["version"]
                    else:
                        del docs[item["uri"]]
                assert response["result"]["applied"] and docs[moved] == "updated\n", (response, docs)
                print("reply:on-save", file=log, flush=True)
                other = moved
            word = docs[current].strip()
            reply([edit(len(word), word.upper())])
        elif method == "textDocument/didSave":
            assert p["text"] == docs[uri]
            notify("SAVEDMAIN" if uri == current else "SAVEDHELPER")
        elif method == "textDocument/didClose":
            del docs[uri]
        elif method == "shutdown":
            reply(None)
        elif method == "exit":
            return
        elif method not in ("initialized", "$/cancelRequest"):
            raise AssertionError(message)


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        path = Path(directory)
        (path / "save.rs").write_text("value\n")
        (path / "helper.rs").write_text("helper\n")
        (path / "helix").mkdir()
        (path / "helix" / "languages.toml").write_text(LANGUAGES)
        env = dict(os.environ, GOOSE_HELIX_LSP=str(Path(__file__).resolve()), XDG_CONFIG_HOME=directory,
                   GOOSE_HELIX_TEST_SAVE=directory, PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--"],
                                env=env, cwd=ROOT, timeout=15)
        log = (path / "save.log").read_text()
        assert "Traceback" not in log and log.endswith("exit\n"), log
        assert log.count("textDocument/codeAction") == 2, log
        assert log.count("codeAction/resolve") == 1, log
        assert log.count("textDocument/formatting") == 1, log
        result.check_returncode()


if __name__ == "__main__":
    if "GOOSE_HELIX_TEST_SAVE" in os.environ:
        root = Path(os.environ["GOOSE_HELIX_TEST_SAVE"])
        with open(root / "save.log", "a") as out:
            try:
                server(root, out)
            except Exception:
                traceback.print_exc(file=out)
    else:
        main()
