"""Check which workspace the editor acts on after changing the active document."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from cli import EXE
from interactive_reference import terminal_exit
from screen import Session
from workspace_trust import record


def cases():
    yield "", "."
    yield ":cd child<ret>", "."
    yield ":o child/sub/other.txt<ret>", "child"
    yield ":o sibling/f.txt<ret>", "sibling"
    yield ":vsplit child/sub/other.txt<ret>", "child"
    yield ":hsplit sibling/f.txt<ret>", "sibling"
    yield ":o child/sub/other.txt<ret>:o sibling/f.txt<ret>:bp<ret>", "child"
    yield ":o child/sub/other.txt<ret>:bp<ret>", "."
    yield ":o child/sub/other.txt<ret>:cd sibling<ret>", "child"
    yield ":cd child<ret>:new<ret>", "child"
    yield ":new<ret>:cd child<ret>", "."
    yield ":new<ret>:w child/sub/saved.txt<ret>", "child"
    yield ":mv! sibling/moved.txt<ret>", "sibling"


def environment(tmp):
    return dict(PATH=os.environ["PATH"], HOME=tmp, TERM="xterm-256color", LANG="C.UTF-8",
                XDG_CONFIG_HOME=f"{tmp}/config", XDG_CACHE_HOME=f"{tmp}/cache", XDG_DATA_HOME=f"{tmp}/data")


def exercise(exe, keys, command, folder, headless=False):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / ".helix").mkdir(parents=True)
        (root / "child/sub").mkdir(parents=True)
        (root / "child/.jj").mkdir()
        (root / "sibling/.svn").mkdir(parents=True)
        for file in ("start.txt", "child/sub/other.txt", "sibling/f.txt"):
            (root / file).write_text(file + "\n")
        config = base / "config/helix"
        config.mkdir(parents=True)
        (config / "config.toml").write_text("editor.workspace-trust.prompt = false\n")
        env = environment(tmp)
        records = base / "data/helix/workspace_trust"

        def name(directory):
            return hashlib.sha256(os.fsencode(directory)).hexdigest()

        def value(directory, exclude=False):
            return f"path = {directory}\nexcluded = {str(exclude).lower()}\n"

        expected = {}
        selected = root / folder
        if command == "untrust":
            records.mkdir(parents=True)
            for directory in (root, root / "child", root / "sibling"):
                (records / name(directory)).write_text(value(directory))
                if directory != selected:
                    expected[name(directory)] = value(directory)
        else:
            expected[name(selected)] = value(selected, command == "exclude")

        initial = root / "start.txt"
        keys += f":workspace-{command}<ret>:qa!<ret>"
        if headless:
            subprocess.run([exe, "--keys", keys, initial.name], stdin=subprocess.DEVNULL,
                           cwd=root, env=env, capture_output=True, timeout=10, check=True)
        else:
            payload = keys.replace("<ret>", "\r").encode()
            steps = []
            if b":w " in payload:
                before, after = payload.split(b":workspace-", 1)
                steps.append((before, 5, b"written"))
                payload = b":workspace-" + after
            steps.append((payload, 5, None))
            code = terminal_exit(exe, initial, env, steps)
            assert code == 0, (keys, code)
        got = {p.name: p.read_text() for p in records.iterdir()} if records.exists() else {}
        if got != expected:
            raise AssertionError((keys, headless, exe, list(expected.values()), list(got.values())))


PROMPT_LANGUAGES = """
[[language]]
name = "stub"
scope = "source.stub"
file-types = ["stub"]
language-servers = ["missing"]
[[language]]
name = "adapter"
scope = "source.adapter"
file-types = ["adapter"]
debugger = {name = "stub", transport = "stdio", command = "missing", templates = []}
[[language]]
name = "javascript"
language-servers = []
[[language]]
name = "lua"
language-servers = []
"""


def prompt_cases():
    # A workspace without local settings needs a modal at level "none"
    # only if the language declares a server or a debug adapter.
    for extension in ("txt", "lua", "rs", "js", "sh", "adapter", "stub"):
        yield "none", extension, None, extension not in ("txt", "lua")
    yield "servers", "rs", None, False
    for level in ("servers", "none", "insecure"):
        for name in ("config.toml", "languages.toml"):
            yield level, "txt", name, level != "insecure"


def prompt(exe, level, extension, local, expected, never):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / ".helix").mkdir(parents=True)
        project = root / "child"
        (project / ".helix").mkdir(parents=True)
        initial = root / "start.txt"
        initial.write_text("start\n")
        file = project / f"other.{extension}"
        file.write_text("child\n")
        if local:
            (project / ".helix" / local).write_text("# local\n")
        config = base / "config/helix"
        config.mkdir(parents=True)
        (config / "config.toml").write_text(
            f'editor.workspace-trust.level = "{level}"\neditor.lsp.enable = false\n'
        )
        (config / "languages.toml").write_text(PROMPT_LANGUAGES)
        env = environment(tmp)
        # Down then Enter selects Never. If no modal appears the same
        # keystrokes leave the trust directory unchanged.
        choice = b"\x0e\r" if never else b"\r"
        steps = [(f":o child/{file.name}\r".encode(), 5, b"Never" if expected else b"child/"),
                 (choice + b":qa!\r", 5, None)]
        code = terminal_exit(exe, initial, env, steps)
        assert code == 0, (level, extension, local, code)
        records = list((base / "data/helix/workspace_trust").glob("*"))
        assert len(records) == int(expected), (level, extension, local, records)
        if expected:
            lines = records[0].read_text().splitlines()
            assert lines[0] == f"path = {project}", lines
            assert lines[-1] == f"excluded = {str(never).lower()}", lines


def check_prompts(reference):
    count = 0
    for case in prompt_cases():
        for never in ((True, False) if case[-1] else (True,)):
            if reference:
                prompt(reference.absolute(), *case, never)
            prompt(EXE, *case, never)
            count += 1
    print(f"{count} workspace prompt decisions matched in interactive sessions")


def startup(exe, settings, accepted):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        local = root / ".helix"
        local.mkdir(parents=True)
        initial = root / "start.local"
        initial.write_text("start\n")
        (local / "config.toml").write_text('keys.normal.h = ":cq! 31"\n')
        (local / "languages.toml").write_text(
            '[[language]]\nname = "local"\nscope = "source.local"\nfile-types = ["local"]\n'
        )
        config = base / "config/helix"
        config.mkdir(parents=True)
        if settings is not None:
            (config / "config.toml").write_text(settings)
        trust = base / "data/helix/workspace_trust" / hashlib.sha256(os.fsencode(root)).hexdigest()
        expected = record(root, False)
        steps = []
        if accepted:
            trust.parent.mkdir(parents=True)
            trust.write_bytes(expected)
        else:
            # A partial redraw may reuse the f from the previous status.
            marker = b"Failed to load config" if settings is None else b"reshed"
            steps.append((b"\r", 5, marker))
        # A stored grant can supply a language on startup even if the
        # missing global editor configuration prevents loading keymaps.
        language = b"text" if not accepted and settings is None else b"local"
        steps.extend([(b':echo "GO%{language}END"\r', 5, b"GO" + language + b"END"),
                      (b"h", 0.1, None), (b":cq! 19\r", 5, None)])
        status = terminal_exit(exe, initial, environment(tmp), steps, ready=None if accepted else b"Never")
        assert status == (19 if settings is None else 31), (exe, settings, accepted, status)
        assert trust.read_bytes() == expected


def check_startup(reference):
    count = 0
    for settings in (None, "", 'editor.line-number = "absolute"\n'):
        for accepted in (False, True):
            if reference:
                startup(reference.absolute(), settings, accepted)
            startup(EXE, settings, accepted)
            count += 1
    print(f"{count} workspace startup and refresh sessions matched")


def policy_cases():
    # The source document has no debugger. A launch will either fail
    # the trust check or get as far as the adapter lookup.
    yield "servers", False, ":set workspace-trust.level none", False
    for level in ("servers", "insecure"):
        yield "none", False, f":set workspace-trust.level {level}", True
    for pattern in ("~/work", "~/wo*", "$HOME/work", "~/[wx]ork", "~/{other,work}"):
        yield "none", False, f':set workspace-trust.trusted ["{pattern}"]', True
    yield "none", True, ":set workspace-trust.trusted []", False
    yield "none", True, ":set workspace-trust.trusted.0 ~/other", False
    yield "none", False, ":toggle workspace-trust.level none servers", True
    yield "servers", False, ":toggle workspace-trust.level none servers", False


def policy(exe, level, initial, command, allowed, headless=False):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / ".helix").mkdir(parents=True)
        start = root / "start.txt"
        start.write_text("test\n")
        config = base / "config/helix"
        config.mkdir(parents=True)
        trusted = 'trusted = ["~/work"]\n' if initial else ""
        (config / "config.toml").write_text(
            f'[editor.workspace-trust]\nlevel = "{level}"\nprompt = false\n{trusted}'
        )
        env = environment(tmp)
        marker = "debug adapter available" if allowed else "not trusted"
        if headless:
            proc = subprocess.run([exe, "--json", "--keys", command + "<ret>:debug-start<ret>", start.name],
                                  cwd=root, env=env, input=b"", capture_output=True, timeout=10, check=True)
            result = json.loads(proc.stdout)
            assert result["error"] and marker in result["status"], (command, result["status"])
        else:
            steps = [(command.encode() + b"\r", 0.1, None),
                     (b":debug-start\r", 5, marker.encode()), (b":qa!\r", 5, None)]
            code = terminal_exit(exe, start, env, steps)
            assert code == 0, (command, code)


def check_policy(reference):
    count = 0
    for case in policy_cases():
        if reference:
            policy(reference.absolute(), *case)
        policy(EXE, *case)
        policy(EXE, *case, headless=True)
        count += 1
    print(f"{count} trust policy changes matched in headless and interactive sessions")


def service_restart(exe, grant, refresh):
    # A fixture launch records the selected configuration in its label.
    # Editing a language file alone should not change a later restart.
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        project = root / ".helix"
        project.mkdir(parents=True)
        initial = root / "start.rs"
        initial.write_text("fn main() {}\n")
        config = base / "config/helix"
        config.mkdir(parents=True)
        glob = 'trusted = ["~/work"]\n' if grant == "glob" else ""
        (config / "config.toml").write_text(f'[editor.workspace-trust]\nprompt=false\nlevel="servers"\n{glob}')
        server = Path(__file__).parent / "services/trust.py"

        def language(label):
            return (f'[[language]]\nname = "rust"\nlanguage-servers = ["fixture"]\n'
                    f'[language-server.fixture]\ncommand = "{sys.executable}"\n'
                    f'args = ["-B", "{server.resolve()}", "{label}"]\n')

        user = config / "languages.toml"
        user.write_text(language("USER"))
        local = project / "languages.toml"
        local.write_text(language("PROJECT"))
        if grant == "record":
            trust = base / "data/helix/workspace_trust" / hashlib.sha256(os.fsencode(root)).hexdigest()
            trust.parent.mkdir(parents=True)
            trust.write_bytes(record(root, False))
        original = "USER" if grant == "user" else "PROJECT"
        expected = ("USER" if grant == "record" else "UPDATED") if refresh else original

        def steps():
            (user if grant == "user" else local).write_text(language("UPDATED"))
            if refresh:
                yield b":config-reload\r", 0.3, None
            yield b":echo NEXT\r", 5, b"NEXT"
            yield b":lsp-restart fixture\r", 5, f"OPEN_{expected}".encode()
            yield b" k", 5, f"HOVER_{expected}".encode()
            yield b"\x1b[27u:qa!\r", 5, None

        code = terminal_exit(exe, initial, environment(tmp), steps(), ready=f"OPEN_{original}".encode())
        assert code == 0, (grant, refresh, code)
        log = (root / "trust.log").read_text()
        assert "Traceback" not in log and f"{expected} textDocument/hover" in log, log
        if expected != "UPDATED":
            assert "UPDATED" not in log, log


def debugger_templates(exe, refresh):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / ".helix").mkdir(parents=True)
        initial = root / "start.rs"
        initial.write_text("fn main() {}\n")
        config = base / "config/helix"
        config.mkdir(parents=True)
        (config / "config.toml").write_text('editor.workspace-trust.trusted = ["~/work"]\neditor.lsp.enable = false\n')
        local = root / ".helix/languages.toml"
        settings = """
[[language]]
name = "rust"
[language.debugger]
name = "fixture"
transport = "stdio"
command = "missing"
templates = [{ name = "ORIGINAL", request = "launch", args = { program = "{0}" } }]
"""
        local.write_text(settings)

        def steps():
            local.write_text(settings.replace("ORIGINAL", "UPDATED"))
            if refresh:
                yield b":config-reload\r", 5, b"reshed"
            yield b" Gl", 5, b"UPDATED" if refresh else b"ORIGINAL"
            # Close the picker and the sticky debug keymap beneath it.
            yield b"\x1b[27u\x1b[27u:qa!\r", 5, None

        code = terminal_exit(exe, initial, environment(tmp), steps())
        assert code == 0, (refresh, code)


def check_service_restarts(reference):
    count = 0
    for grant in ("record", "glob", "user"):
        for refresh in (False, True):
            if reference:
                service_restart(reference.absolute(), grant, refresh)
            service_restart(EXE, grant, refresh)
            count += 1
    print(f"{count} language server restart sessions selected the expected configuration")
    for refresh in (False, True):
        if reference:
            debugger_templates(reference.absolute(), refresh)
        debugger_templates(EXE, refresh)
    print("Debugger templates matched before and after reload")


def directory_settings(exe, marked, commands, headless=False):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / "inside").mkdir(parents=True)
        (root / "other/.helix").mkdir(parents=True)
        if marked:
            (root / ".helix").mkdir()
        initial = root / "start.txt"
        initial.write_text("test\n")
        config = base / "config/helix"
        config.mkdir(parents=True)
        (config / "config.toml").write_text(
            'editor.lsp.enable = false\neditor.true-color = true\ntheme = "default"\n'
        )
        env = environment(tmp)
        setup = ":set line-number relative\r:theme base16_default\r:lang markdown\r" + commands
        queries = ((":get line-number", '"relative"'), (":theme", "base16_default"),
                   (':echo "GO%{language}END"', "GOmarkdownEND"))
        if headless:
            for query, want in queries:
                keys = (setup + query + "\r").replace("\r", "<ret>")
                p = subprocess.run([exe, "--json", "--keys", keys, initial.name], check=True, input=b"",
                                   env=env, cwd=root, capture_output=True, timeout=10)
                state = json.loads(p.stdout)
                assert state["status"] == want, (marked, commands, query, state)
            return
        steps = [(setup.encode(), 0.18, None)]
        for query, want in queries:
            steps.append(((query + "\r").encode(), 5, want.encode()))
        steps.append((b":qa!\r", 5, None))
        assert terminal_exit(exe, initial, env, steps, status_row=True) == 0


def check_directory_settings(reference):
    count = 0
    for marked in (True, False):
        for commands in (":cd inside\r", ":cd other\r", ":pushd other\r", ":pushd other\r:popd\r"):
            if reference:
                directory_settings(reference.absolute(), marked, commands)
            directory_settings(EXE, marked, commands)
            directory_settings(EXE, marked, commands, headless=True)
            count += 1
    print(f"{count} directory changes preserved runtime settings, themes and languages")


def events(exe, changed, arguments, steps):
    with tempfile.TemporaryDirectory() as tmp:
        base, root = Path(tmp), Path(tmp) / "work"
        for file, text in ((root / ".helix/config.toml", ""), (base / "config/helix/config.toml", ""),
                           (root / "a.txt", "text\n"), (root / "b.txt", "text\n")):
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text)
        if changed:
            trust = base / "data/helix/workspace_trust" / hashlib.sha256(os.fsencode(root)).hexdigest()
            trust.parent.mkdir(parents=True)
            trust.write_text(f"path = {root}\nhash = sha256:00\nexcluded = false\n")
        session = Session([exe, *arguments], root, environment(tmp))
        try:
            session.wait(lambda: " NOR " in session.screen.text(22), 10)
            for keys, shown, hidden in steps:
                session.send(keys.encode())
                session.idle(0.2, 5)
                text = "\n".join(session.screen.text(y) for y in range(24))
                assert shown in text and hidden not in text, (exe, arguments, keys, text)
        finally:
            session.close()


def check_events(reference):
    """Only opening a file asks for trust or mentions settings that changed since the grant."""
    stale = "config changed since"
    for exe in filter(None, (reference and reference.absolute(), EXE)):
        events(exe, False, [], [("", "[scratch]", "Never"), (":new\r", "[scratch]", "Never"),
                                (":o a.txt\r", "Never", "[scratch]")])
        events(exe, True, [], [("", "[scratch]", stale), (":config-reload\r", "Config refreshed", stale),
                               (":o a.txt\r", stale, "Never")])
        events(exe, True, ["a.txt"], [("", "Loaded 1 file.", stale), (":o b.txt\r", stale, "Never")])
    print("Opening a file asked for trust, other events did not")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="ordinary interactive Rust hx executable")
    args = parser.parse_args()
    check_directory_settings(args.reference)
    check_service_restarts(args.reference)
    check_policy(args.reference)
    check_startup(args.reference)
    check_prompts(args.reference)
    check_events(args.reference)
    count = 0
    for keys, directory in cases():
        for command in ("trust", "exclude", "untrust"):
            if args.reference:
                exercise(args.reference.absolute(), keys, command, directory)
            exercise(EXE, keys, command, directory)
            exercise(EXE, keys, command, directory, headless=True)
            count += 1
    print(f"{count} workspace command targets matched in headless and interactive sessions")


if __name__ == "__main__":
    main()
