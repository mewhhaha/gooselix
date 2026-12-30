"""Replay --health language diagnostics through pipes and controlling terminals."""

import argparse
import errno
import fcntl
import hashlib
import os
import select
import shutil
import struct
import subprocess
import tempfile
import termios
import time
import tomllib
from pathlib import Path

from interactive_reference import controlling_tty

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = {
    "excluded": "662897ae690ccc3c0c477dd0de4a7b848cbc59493bce0f32174586b3e6eec660",
    "workspace": "80bb04b00bde47d3f5bf9814926e73b979dff2dc4884842477cf9458e32e7928",
    "defaults": "19b79b4f4b51ca90208c054af55b3dc3cd8ec137c684011dd0b1393cfe9b22a3",
    "overlay": "58ffe20976efb8a6cc0a701bcaa3e22493e711bce0ffdd3d672d37f8e2f13444",
    "installed": "8a889745a8faa688e582012a53b4e4982a5686b76a1b9b7c166a15f591575ea9",
    "terminal": "b03feadd4964cbcfcebbe55d77dd8bba874bee73d683dc3bf870c7c697103dff",
}
OVERLAY = """
use-grammars = { only = ["rust","c","river","βeta","foo"] }
[language-server.test-lsp]
command = "test-lsp"
args = ["serve"]
[language-server.unavailable]
command = "unavailable-cli"
[language-server."a\\u0000b"]
command = "test-lsp"
[language-server.""]
command = "unavailable-cli"
[[language]]
name = "rust"
language-servers = [ "test-lsp", "unavailable" ]
formatter = { command = "fmt", args = ["x"] }
[[language]]
name = "river"
scope = "source.river"
file-types = []
language-servers = ["unavailable", "test-lsp"]
grammar = "rust"
debugger = {name = "test adapter", transport = "stdio", command = "adapter", templates = []}
[[language]]
name = "βeta"
scope = "source.β"
file-types = ["βeta"]
language-servers = ["a\\u0000b", "", "a", "b"]
[[language]]
name = "foo"
scope = "source.foo"
file-types = []
formatter = { command = "", args = [] }
[[language]]
name = "colors"
scope = "source.colors"
file-types = []
language-servers = ["non-existing"]
"""

EXTRAS = ["rust", "c", "river", "βeta", "foo", "colors", "rx", "βzz", "funknown", "c___",
          "languages", "all-languages"]


WORKSPACE = """
use-grammars = { only = ["workbench"] }
[language-server.test-lsp]
command = "project-tool"
[[language]]
name = "rust"
formatter = { command = "local-fmt" }
[[language]]
name = "river"
language-servers = ["test-lsp"]
debugger = { name = "project adapter", command = "project-tool", transport = "stdio", templates = [] }
[[language]]
name = "workbench"
scope = "source.workbench"
file-types = ["wb"]
language-servers = ["test-lsp", "unavailable"]
formatter = { command = "project-tool" }
grammar = "rust"
"""


def workspace(root, env, excluded):
    """Health reads workspace profiles even before an editor trust decision."""
    project = root / "project"
    (project / ".helix").mkdir(parents=True)
    (project / ".helix/languages.toml").write_text(WORKSPACE)
    if excluded:
        records = Path(env["XDG_DATA_HOME"]) / "helix/workspace_trust"
        records.mkdir()
        record = records / hashlib.sha256(os.fsencode(project)).hexdigest()
        record.write_text(f"path = {project}\nexcluded = true\n")
    cwd = project / "app"
    cwd.mkdir()
    program = root / "bin/project-tool"
    program.write_text('#!/bin/sh\n: > "$HOME/ran"\n')
    program.chmod(0o755)
    queries = Path(env["XDG_CONFIG_HOME"]) / "helix/runtime/queries/workbench"
    queries.mkdir(parents=True)
    (queries / "highlights.scm").write_text("")
    (queries / "textobjects.scm").write_bytes(b"bad \xff")
    (queries / "tags.scm").write_text("; comment only\n")
    return cwd


def defaults():
    languages = tomllib.loads((ROOT / "languages.toml").read_text())["language"]
    for item in languages:
        yield item["name"]
    for first in sorted({item["name"][0] for item in languages}):
        yield first + "__missing"
    yield from ("all-languages", "languages", "clipboard", "9unknown")


def prepare(work, runtime, overlay, installed):
    home = work / "home"
    tools = work / "bin"
    tools.mkdir()
    (home / "helix").mkdir(parents=True)
    if runtime is None:
        runtime = work / "runtime"
        (runtime / "grammars").mkdir(parents=True)
        (runtime / "queries").symlink_to(ROOT / "runtime/queries", target_is_directory=True)
    if overlay:
        (home / "helix/languages.toml").write_text(OVERLAY)
    # Only the launcher utilities and explicitly installed fake programs
    # should be found. A probe must never invoke the programs themselves.
    for name in ("dirname", "readlink"):
        (tools / name).symlink_to(shutil.which(name))
    if installed:
        for name in ("test-lsp", "adapter", "fmt", "clangd", "lldb-dap"):
            program = tools / name
            program.write_text("#!/bin/sh\nexit 1\n")
            program.chmod(0o755)
        (home / "helix/config.toml").write_text('editor.clipboard-provider = "none"\n')
    return dict(PATH=str(tools), HOME=str(home), XDG_CONFIG_HOME=str(home),
                XDG_DATA_HOME=str(home), XDG_CACHE_HOME=str(home), LANG="C.UTF-8",
                TERM="xterm-256color", HELIX_RUNTIME=str(runtime), GOOSELIX_RUNTIME=str(runtime))


def terminal(command, work, env, cols):
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 36, cols, 0, 0))
        process = subprocess.Popen(
            command, env=env, cwd=work, stdin=slave, stdout=slave, stderr=slave, preexec_fn=controlling_tty
        )
        os.close(slave)
        slave = None
        try:
            data = bytearray()
            end = time.monotonic() + 15
            while True:
                ready = select.select([master], [], [], max(0, end - time.monotonic()))[0]
                if not ready:
                    raise TimeoutError((command, cols))
                try:
                    chunk = os.read(master, 65536)
                except OSError as err:
                    if err.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                data.extend(chunk)
            assert process.wait(timeout=5) == 0, (command, data[-200:])
            return bytes(data)
        finally:
            if process.poll() is None:
                process.kill()
            process.wait()
    finally:
        if slave is not None:
            os.close(slave)
        os.close(master)


def read(executable, name, env, root, cols, cwd):
    command = [executable, "--health", name]
    if cols:
        data = terminal(command, cwd, env, cols)
    else:
        run = subprocess.run(command, env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                             capture_output=True, start_new_session=True, timeout=15, check=True)
        assert not run.stderr, (name, run.stderr[:200])
        data = run.stdout
    return data.replace(os.fsencode(root), b"<root>")


def commands(group):
    if group == "defaults":
        for name in defaults():
            yield name, 0, True
    elif group in ("workspace", "excluded"):
        for name in ("workbench", "rust", "river", "wxyz", "languages", "all-languages"):
            for cols in (0, 100):
                for plain in (False, True):
                    yield name, cols, plain
    elif group == "overlay":
        for name in EXTRAS:
            yield name, 0, True
    else:
        for plain in (False, True):
            for name in EXTRAS + ["clipboard"]:
                yield name, 90 if group == "terminal" else 0, plain
            if group == "terminal":
                for width in (24, 34, 40, 45, 60, 80, 96, 123, 200):
                    yield "languages", width, plain


def verify(group, binary, reference, runtime):
    digest = hashlib.sha256()
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        env = prepare(root, runtime, group != "defaults", group in ("installed", "terminal"))
        cwd = root
        if group in ("workspace", "excluded"):
            cwd = workspace(root, env, group == "excluded")
        for count, (name, cols, plain) in enumerate(commands(group), 1):
            variables = dict(env, NO_COLOR="1") if plain else env
            actual = read(binary, name, variables, root, cols, cwd)
            if reference:
                expected = read(reference, name, variables, root, cols, cwd)
                if expected != actual:
                    at = next((i for i, (a, b) in enumerate(zip(expected, actual)) if a != b),
                              min(len(expected), len(actual)))
                    raise AssertionError((group, name, cols, plain, at, expected[at:at+96], actual[at:at+96]))
            assert not (root / "home/ran").exists(), "a diagnostic executed a project tool"
            digest.update(name.encode() + b"\0" + actual + b"\0")
        code = digest.hexdigest()
        if runtime is None:
            assert code == EXPECTED[group], (group, code)
        print(f"{count} {group} health reports passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/hx")
    parser.add_argument("--reference", type=Path, help="Interactive Helix executable")
    parser.add_argument("--runtime", type=Path, help="Use installed native parsers in both editors")
    parser.add_argument("--quick", action="store_true", help="Run the custom profiles only")
    args = parser.parse_args()
    if args.runtime and not args.reference:
        parser.error("--runtime requires --reference")
    for group in EXPECTED:
        if args.quick and group == "defaults":
            continue
        verify(group, args.binary.resolve(), args.reference and args.reference.resolve(),
               args.runtime and args.runtime.resolve())


if __name__ == "__main__":
    main()
