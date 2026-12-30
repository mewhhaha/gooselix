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
    "defaults": "19b79b4f4b51ca90208c054af55b3dc3cd8ec137c684011dd0b1393cfe9b22a3",
    "overlay": "461882be2b4843439c65602168cedf53b088177c93c17a840a45c62bbb47dd67",
    "installed": "ccfdee3f91d9b90b8ef1c12a77d9f34fa43cca04a0547d5574a261c7223af7ef",
    "terminal": "c0373ce1647b7e8d88c792afc6a4b1801a5d0a044fcb807d66464fdc28a845b5",
}
OVERLAY = """
use-grammars = { only = ["rust","c","river","βeta","foo"] }
[language-server.test-lsp]
command = "test-lsp"
args = ["serve"]
[language-server.unavailable]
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


def read(executable, name, env, root, cols):
    command = [executable, "--health", name]
    if cols:
        data = terminal(command, root, env, cols)
    else:
        run = subprocess.run(command, env=env, cwd=root, stdin=subprocess.DEVNULL,
                             capture_output=True, start_new_session=True, timeout=15, check=True)
        assert not run.stderr, (name, run.stderr[:200])
        data = run.stdout
    return data.replace(os.fsencode(root), b"<root>")


def commands(group):
    if group == "defaults":
        for name in defaults():
            yield name, 0, True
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
        for count, (name, cols, plain) in enumerate(commands(group), 1):
            variables = dict(env, NO_COLOR="1") if plain else env
            actual = read(binary, name, variables, root, cols)
            if reference:
                expected = read(reference, name, variables, root, cols)
                if expected != actual:
                    at = next((i for i, (a, b) in enumerate(zip(expected, actual)) if a != b),
                              min(len(expected), len(actual)))
                    raise AssertionError((group, name, cols, plain, at, expected[at:at+96], actual[at:at+96]))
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
