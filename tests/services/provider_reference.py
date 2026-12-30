"""Isolated editor sessions with a language server provided by the test."""

import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cli import EXE
from interactive_reference import terminal_exit
from workspace_sessions import environment


def fixture(base, script, contents, *args, name="fixture", language="", editor=""):
    file = base / "main.probe"
    file.write_text(contents)
    config = base / "config/helix"
    config.mkdir(parents=True)
    if editor:
        (config / "config.toml").write_text(editor)
    argv = ["-B", str(Path(script).resolve()), "--server", *map(str, args)]
    (config / "languages.toml").write_text(f"""
[[language]]
name = "probe"
scope = "source.probe"
file-types = ["probe"]
roots = []
language-servers = [{json.dumps(name)}]
{language}

[language-server.{json.dumps(name)}]
command = {json.dumps(sys.executable)}
args = {json.dumps(argv)}
""")
    return file


def session(exe, file, steps, ready, *, status_row=False):
    code = terminal_exit(exe, file, environment(str(file.parent)), steps, ready=ready, status_row=status_row)
    assert code == 0, (exe, steps, code)


def editors(reference):
    if reference:
        yield reference.resolve()
    yield EXE
