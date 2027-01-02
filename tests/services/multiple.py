"""Two language servers with different offsets, response order and feature filters."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import traceback

from peer import read, write

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).absolute()


def server(log):
    name = os.environ["TEST_NAME"]
    first = name == "First"
    pos = 5 if first else 3
    expected = None
    if not first:
        assert sys.argv[1:] == ["--server", "", "two words", ""]
        assert os.environ["GOOSE_HELIX_TEST.SCOPE"] == "new"
        assert "GOOSE_HELIX_TEST_OLD" not in os.environ
        expected = {"a.b": 64, "a": {"b": "new"}, "flags": [False, 1.5, None, "1979-05-27"],
                    "plugins": [{"name": "alpha"}, {"name": "beta"}]}

    def span(line=0):
        at = pos if line == 0 else 0
        return dict(start=dict(line=line, character=at), end=dict(line=line, character=at + 2))

    def reply(result):
        write({"jsonrpc": "2.0", "id": request["id"], "result": result})

    uri = None
    while request := read():
        method = request["method"]
        p = request.get("params")
        print(method, file=log, flush=True)
        if method == "initialize":
            assert p.get("initializationOptions") == expected
            reply(dict(capabilities=dict(positionEncoding="utf-8" if first else "utf-16",
                                         textDocumentSync=1, hoverProvider=True,
                                         definitionProvider=True, referencesProvider=True,
                                         codeActionProvider=True, documentFormattingProvider=True,
                                         documentSymbolProvider=True, completionProvider={})))
        elif method == "workspace/didChangeConfiguration":
            assert not first and p["settings"] == expected
        elif method == "textDocument/didOpen":
            doc = p["textDocument"]
            assert doc["languageId"] == "pair-id"
            uri = doc["uri"]
            write(dict(jsonrpc="2.0", method="textDocument/publishDiagnostics",
                       params=dict(uri=uri, diagnostics=[dict(range=span(), message=name)])))
        elif method == "textDocument/hover":
            assert p["position"]["character"] == pos
            if first:
                time.sleep(0.02)
            reply(dict(contents=name))
        elif method == "textDocument/definition":
            reply(dict(uri=uri, range=span(0 if first else 1)))
        elif method == "textDocument/references":
            if first:
                reply([dict(uri=uri, range=span())])
            else:
                write(dict(jsonrpc="2.0", id=request["id"], error=dict(code=-32603, message="test")))
        elif method == "textDocument/codeAction":
            diag, = p["context"]["diagnostics"]
            assert diag["range"] == span() and diag["message"] == "Second"
            reply([dict(title=name, kind="quickfix" if first else "source.organizeImports",
                        edit=dict(changes={uri: [dict(range=span(), newText=name)]}))])
        elif method == "textDocument/completion":
            assert p["position"]["character"] == pos + 2
            reply([dict(label="pr" + name, textEdit=dict(newText="pr" + name, range=span()))])
        elif method == "textDocument/documentSymbol":
            reply([dict(name=name, kind=12, range=span(), selectionRange=span())])
        elif method == "textDocument/formatting":
            assert not first
            reply([dict(range=span(), newText=name)])
        elif method == "shutdown":
            reply(None)
        elif method == "exit":
            return
        elif method not in ("initialized", "textDocument/didClose"):
            raise AssertionError(request)


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        root = Path(directory)
        (root / "main.test").write_text("💡 pr\npr\n")
        config = root / "helix" / "languages.toml"
        config.parent.mkdir()
        config.write_text(f"""
[[language]]
name = "paired"
scope = "source.paired"
file-types = []
language-id = "pair-id"
roots = ["main.test"]
language-servers = [
  {{ name = "first", except-features = ["format", "diagnostics"] }},
  {{ name = "second", only-features = ["hover", "goto-definition", "goto-reference",
      "code-action", "completion", "document-symbols", "format", "diagnostics"] }}
]
[[language]]
name = "reversed"
scope = "source.reversed"
file-types = []
language-id = "pair-id"
roots = ["main.test"]
language-servers = [
  {{ name = "second", only-features = ["hover", "goto-definition", "goto-reference",
      "code-action", "completion", "document-symbols", "format", "diagnostics"] }},
  {{ name = "first", except-features = ["format", "diagnostics"] }}
]
[language-server.first]
command = {json.dumps(sys.executable)}
args = ["-B", {json.dumps(str(Path(__file__).resolve()))}, "--server"]
environment = {{TEST_NAME = 'First'}}
[language-server.second]
command = {json.dumps(sys.executable)}
args = ["-B", {json.dumps(str(Path(__file__).resolve()))}, "--server"]
[language-server.second.environment]
GOOSE_HELIX_TEST_OLD = 'old'
[language-server.second.config]
old = true
""")
        other = root / "goose-helix" / "languages.toml"
        other.parent.mkdir()
        # The command is inherited, while environment, args and config
        # are each replaced in full by the second layer.
        other.write_text(f"""
[language-server.second]
args = ["-B", {json.dumps(str(Path(__file__).resolve()))}, "--server", "", "two words", ""]
[language-server.second.environment]
TEST_NAME = "Second"
"GOOSE_HELIX_TEST.SCOPE" = "new"
[language-server.second.config]
"a.b" = 0x40
a.b = "new"
flags = [false, 1.5, nan, 1979-05-27]
[[language-server.second.config.plugins]]
name = "alpha"
[[language-server.second.config.plugins]]
name = "beta"
""")
        env = dict(os.environ, XDG_CONFIG_HOME=directory, GOOSE_HELIX_TEST_PAIR=directory)
        env.pop("GOOSE_HELIX_LSP", None)
        result = subprocess.run([SERVICES, "--allow-files", "/",
                                 "--allow-env", "*", "--"], cwd=ROOT, env=env, timeout=15)
        for name, count in (("First", 1), ("Second", 2)):
            log = root / (name + ".log")
            trace = log.read_text() if log.exists() else ""
            assert trace.count("exit") == count and "Traceback" not in trace, (name, trace)
            if name == "Second":
                assert trace.count("workspace/didChangeConfiguration") == count
        result.check_returncode()


if __name__ == "__main__":
    if "--server" in sys.argv:
        with open(os.environ["TEST_NAME"] + ".log", "a") as out:
            try:
                server(out)
            except Exception:
                traceback.print_exc(file=out)
    else:
        main()
