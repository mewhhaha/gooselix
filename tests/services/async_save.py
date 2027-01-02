"""A language server that depends on editor events while computing a save."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import traceback

from peer import read, write


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()


def languages():
    return f'''[[language]]
name = "rust"
auto-format = true
language-servers = ["async-save"]
code-actions-on-save = ["source.fixAll", "source.organizeImports"]

[language-server.async-save]
command = "{sys.executable}"
args = ["-B", "{Path(__file__).resolve()}", "--server"]
'''


def server(root, log):
    current = (root / "main.rs").as_uri()
    helper = (root / "helper.rs").as_uri()
    documents = {}
    versions = {}
    pending = None

    def send(**params):
        write(dict(jsonrpc="2.0", **params))

    def notify(text):
        send(method="window/showMessage", params=dict(type=3, message=text))

    def edit(uri, text):
        end = len(documents[uri].rstrip("\n"))
        return dict(range=dict(start=dict(line=0, character=0), end=dict(line=0, character=end)),
                    newText=text)

    def changes(uri, text):
        return dict(documentChanges=[
            dict(textDocument=dict(uri=uri, version=versions[uri]), edits=[edit(uri, text)])])

    def release(text):
        nonlocal pending
        send(id=pending, result=[edit(current, text)])
        pending = None

    while message := read():
        method = message.get("method")
        seq = message.get("id")
        params = message.get("params", {})
        doc = params.get("textDocument", {})
        uri = doc.get("uri")
        print(method or ("reply:" + str(seq)), file=log, flush=True)
        if method == "initialize":
            caps = dict(textDocumentSync=dict(change=1, save=dict(includeText=True)), hoverProvider=True,
                        documentFormattingProvider=True, codeActionProvider=dict(resolveProvider=True))
            send(id=seq, result=dict(capabilities=caps))
        elif method == "textDocument/didOpen":
            documents[uri] = doc["text"]
            versions[uri] = doc["version"]
            if uri == current:
                notify("ASYNCSAVE")
        elif method == "textDocument/didChange":
            assert doc["version"] > versions[uri]
            versions[uri] = doc["version"]
            documents[uri] = params["contentChanges"][0]["text"]
            if pending and uri == current:
                release("obsolete")
        elif method == "textDocument/didClose":
            documents.pop(uri)
        elif method == "textDocument/hover":
            send(id=seq, result=dict(contents="editing"))
            if pending and documents[current] == "delayed\n":
                release("HIDDEN")
        elif method == "textDocument/codeAction":
            kind, = params["context"]["only"]
            if uri != current:
                send(id=seq, result=[])
                continue
            assert params["range"] == dict(start=dict(line=0, character=0), end=dict(line=1, character=0))
            if kind == "source.fixAll":
                assert documents[current] == "value\n", documents
                send(id=seq, result=[dict(title="fix", kind=kind, data="resolve")])
            else:
                assert documents[current] == "fixed\n", documents
                assert kind == "source.organizeImports"
                send(id=seq, result=[dict(title="order", kind=kind, edit=changes(current, "ordered"),
                                          command=dict(command="ignored", title="Ignore"))])
        elif method == "codeAction/resolve":
            assert params["data"] == "resolve"
            send(id=seq, result=dict(params, edit=changes(current, "fixed")))
        elif method == "textDocument/formatting":
            if uri == helper:
                send(id=seq, result=[edit(helper, "manual")])
                continue
            assert uri == current
            if os.environ.get("GOOSE_HELIX_TEST_ASYNC_SAVE"):
                assert params["options"] == dict(tabSize=6, insertSpaces=False), params
            pending = seq
            if documents[current] == "ordered\n":
                send(id="confirm", method="window/showMessageRequest",
                     params=dict(type=3, message="Finish formatting?", actions=[dict(title="Accept")]))
            elif documents[current] in ("ORDERED\n", "stale\n", "delayed\n"):
                notify("FORMATWAIT")
            else:
                release("NEW")
        elif method == "$/cancelRequest":
            if params["id"] == pending:
                release("obsolete")
        elif method == "textDocument/didSave":
            if documents[uri] == "new unsaved\n":
                assert uri == current and params["text"] == "NEW\n", (params, documents)
                notify("SNAPSHOT")
                continue
            assert params["text"] == documents[uri], (params, documents)
            notify("SAVEDMAIN" if uri == current else "SAVEDHELPER")
        elif method == "shutdown":
            send(id=seq, result=None)
        elif method == "exit":
            return
        elif method is None and seq == "confirm":
            assert message["result"] == {"title": "Accept"}, message
            # Deliberately send both messages before the next editor tick.
            # Only the second may be seen by the normal edit dispatcher.
            release("ORDERED")
            send(id="helper", method="workspace/applyEdit", params=dict(edit=changes(helper, "updated")))
        elif method is None and seq == "helper":
            assert message["result"]["applied"], message
            notify("APPLIED")
        elif method != "initialized":
            raise AssertionError(message)


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        path = Path(directory)
        (path / "main.rs").write_text("value\n")
        (path / "helper.rs").write_text("helper\n")
        (path / "Cargo.toml").write_text("")
        (path / "helix").mkdir()
        (path / "helix" / "languages.toml").write_text(languages())
        env = dict(os.environ, XDG_CONFIG_HOME=directory, GOOSE_HELIX_TEST_ASYNC_SAVE=directory)
        env.pop("GOOSE_HELIX_LSP", None)
        result = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--"],
                                env=env, cwd=ROOT, timeout=15)
        log = (path / "async-save.log").read_text()
        assert "Traceback" not in log and log.endswith("exit\n"), log
        assert "reply:confirm" in log and "reply:helper" in log, log
        assert log.count("textDocument/codeAction") == 2, log
        assert log.count("codeAction/resolve") == 1, log
        assert log.count("textDocument/formatting") == 4, log
        assert log.count("textDocument/didSave") == 2, log
        result.check_returncode()


if __name__ == "__main__":
    if "--server" in sys.argv:
        with open("async-save.log", "a") as out:
            try:
                server(Path.cwd(), out)
            except Exception:
                traceback.print_exc(file=out)
    else:
        main()
