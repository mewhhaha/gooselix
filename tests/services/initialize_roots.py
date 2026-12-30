"""Observe process directories, initialize roots and file URIs over LSP."""

import argparse
import json
from pathlib import Path
import sys
import tempfile

from peer import read, write

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cli import EXE
from interactive_reference import terminal_exit
from workspace_sessions import environment


def serve(log):
    while request := read():
        method = request.get("method")
        p = request.get("params")
        if method == "initialize":
            init = [str(Path.cwd()), p["rootPath"], p["rootUri"], p["workspaceFolders"]]
            result = {"capabilities": {"textDocumentSync": 1}}
        elif method == "textDocument/didOpen":
            log.write_text(json.dumps([*init, p["textDocument"]["uri"]]))
            write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="ROOTREADY")))
            continue
        elif method == "shutdown":
            result = None
        elif method == "exit":
            return
        else:
            continue
        write(dict(jsonrpc="2.0", id=request["id"], result=result))


def cases():
    # Project marker, file, language markers, manual roots, required
    # patterns, expected process directory, whether rootUri is present.
    for marked in (True, False):
        yield marked, "p/file", [], [], [], ".", marked
        yield marked, "p/nested/file", [], [], [], ".", marked
        yield marked, "p/nested/file", ["local"], [], [], "p", True
        yield marked, "p/nested/file", ["deep"], [], [], "p/nested", True
        yield marked, "p/nested/file", ["*.toml"], [], [], ".", True
        yield marked, "p/nested/file", ["*.toml"], ["p"], [], "p", True
        yield marked, "p/nested/file", ["missing"], ["p"], [], ".", True
        yield marked, "p/nested/file", ["missing"], ["other"], [], ".", marked
        yield marked, "p/nested/file", ["a?b"], [], [], "p", True
        yield marked, "p/nested/file", ["p/local"], [], [], ".", marked
        yield marked, "p/nested/file", ["broken"], [], [], "p", True
        yield marked, "p/nested/file", ["{local,broken}"], [], ["a*b"], "p", True
        yield marked, "p/nested/file", ["*.toml"], [], ["p/local"], None, False
        yield marked, "space α/file", ["local"], [], [], "space α", True
        yield marked, "../outside/file", ["local"], [], [], ".", False


def check(exe, marked, name, markers, manual, required, expected, named):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / "p/nested/.jj").mkdir(parents=True)
        (root / "space α").mkdir()
        (base / "outside/.svn").mkdir(parents=True)
        if marked:
            (root / ".helix").mkdir()
        for item in ("top.toml", "p/local", "p/pkg.toml", "p/nested/local", "p/nested/deep", "p/a\nb",
                     "../outside/local", "space α/local"):
            (root / item).touch()
        (root / "p/broken").symlink_to("missing")
        start = root / "start.txt"
        start.write_text("start\n")
        file = root / (name + ".probe")
        file.write_text("language\n")
        log = base / "report.json"
        config = base / "config/helix"
        config.mkdir(parents=True)
        (config / "config.toml").write_text(f"editor.workspace-lsp-roots = {json.dumps(manual)}\n")
        plan = (f"required-root-patterns = {json.dumps(required)}\n" if required else "")
        (config / "languages.toml").write_text(f"""
[[language]]
name = "probe"
scope = "source.probe"
file-types = ["probe"]
roots = {json.dumps(markers)}
language-servers = ["fixture"]

[language-server.fixture]
command = {json.dumps(sys.executable)}
args = {json.dumps(["-B", str(Path(__file__).resolve()), "--server", str(log)])}
{plan}
""")
        steps = [(f':o "{name}.probe"\r'.encode(), 5 if expected else 0.3, b"ROOTREADY" if expected else None),
                 (b":qa!\r", 5, None)]
        code = terminal_exit(exe, start, environment(tmp), steps)
        assert code == 0, (exe, name, code)
        if expected is None:
            assert not log.exists(), (exe, name, log.read_text())
            return
        directory = root / expected
        uri = directory.as_uri() if named else None
        folders = [{"uri": uri, "name": uri.rsplit("/", 1)[1]}] if named else []
        want = [str(directory), str(directory), uri, folders, file.resolve().as_uri()]
        actual = json.loads(log.read_text())
        assert actual == want, (exe, name, markers, manual, required, want, actual)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="ordinary interactive Helix executable")
    parser.add_argument("--server", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.server:
        serve(args.server)
        return
    count = 0
    for case in cases():
        if args.reference:
            check(args.reference.absolute(), *case)
        check(EXE, *case)
        count += 1
    print(f"{count} language server initialization sessions passed")


if __name__ == "__main__":
    main()
