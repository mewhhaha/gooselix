"""What --grammar fetch and build print, and the checkouts that they leave.

Every expectation comes from the fork. Pass --reference to check it there.
"""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

from cli import EXE

FETCH, BUILD, STRICT = ("-g", "fetch"), ("-g", "build"), ("--strict",)
ONLY = 'use-grammars = { only = ["a", "bb"] }\n'
GIT = '[[grammar]]\nname = "%s"\nsource = { git = "$REMOTE", rev = "%s" }\n'
LOCAL = ONLY + '[[grammar]]\nname = "a"\nsource = { path = "%s" }\n'
SOURCES = "$ROOT/config/helix/runtime/grammars/sources"
PATHSPEC = "Git command failed.\nStdout: \nStderr: error: pathspec 'v1' did not match any file(s) known to git\n"
MISSING = "Git command failed.\nStdout: \nStderr: fatal: couldn't find remote ref nope\n"
HINT = "Did you use 'gx --grammar fetch'?"


def started(verb, *names):
    lines = [f"{verb} {len(names)} grammars"]
    lines += [f"{verb} grammars ({i}/{len(names)}): {name}" for i, name in enumerate(names, 1)]
    return "\n".join(lines) + "\n"


def failed(text, name="a"):
    return f"Failure 1/1: {name} {text}\n"


def commit(root, git):
    """Leave a revision, a change and a file of the user's own in the checkout."""
    checkout = root / "config/helix/runtime/grammars/sources/a"
    (checkout / "extra").write_text("extra")
    (checkout / "version").write_text("changed")
    git(checkout, "commit", "-qam", "changed")


def folder(name):
    return lambda root, git: (root / name).mkdir(parents=True)


# The configuration, then the steps with their output. A function prepares the next command.
SESSIONS = [
    (ONLY + GIT % ("a", "$REV") + GIT % ("bb", "$REV"), [
        (FETCH, started("Fetching", "a", "bb") + "2 updated grammars\n\ta  now on $REV\n\tbb now on $REV\n"),
        (FETCH, started("Fetching", "a", "bb") + "2 up to date git grammars\n")]),
    # A branch is checked out by its name, and a tag is unknown to the shallow clone.
    (ONLY + GIT % ("a", "br") + GIT % ("bb", "v1"), [
        (FETCH, started("Fetching", "a", "bb") + "1 updated grammars\n\ta now on br\n" + failed(PATHSPEC, "bb")),
        (FETCH, started("Fetching", "a", "bb") + "1 updated grammars\n\ta now on br\n" + failed(PATHSPEC, "bb"))]),
    (ONLY + GIT % ("a", "nope"), [
        (FETCH, started("Fetching", "a") + failed(MISSING)),
        (STRICT + FETCH, started("Fetching", "a") + failed(MISSING) + "!1 grammars failed to fetch\n")]),
    (ONLY + GIT % ("a", "$REV"), [
        (FETCH, started("Fetching", "a") + "1 updated grammars\n\ta now on $REV\n"), commit,
        (FETCH, started("Fetching", "a") + "1 updated grammars\n\ta now on $REV\n")]),
    (LOCAL % "x", [
        (FETCH, "Fetching 0 grammars\n"),
        (BUILD, started("Building", "a") + failed(f'Failed to read directory "x". {HINT}')),
        (STRICT + BUILD, started("Building", "a") + failed(f'Failed to read directory "x". {HINT}')
         + "!1 grammars failed to build\n")]),
    (ONLY + GIT % ("a", "$REV"), [
        (BUILD, started("Building", "a") + failed(f'Failed to read directory "{SOURCES}/a". {HINT}'))]),
    (ONLY, [(FETCH, "Fetching 0 grammars\n"), (BUILD, "Building 0 grammars\n")]),
    (LOCAL % "../x", [folder("x"), (BUILD, started("Building", "a") + failed(f'Directory "../x" is empty. {HINT}'))]),
    (LOCAL % "../x", [folder("x/y"), (BUILD, started("Building", "a") + failed("No such file or directory (os error 2)"))]),
    (LOCAL % "../x", [folder("x/src"),
                      (BUILD, started("Building", "a") + failed("Cannot read grammar input $ROOT/x/src/parser.c"))]),
]


def variant(name, key):
    return f"data did not match any variant of untagged enum {name}\nin `{key}`\n"


SELECTION, SOURCE = variant("GrammarSelection", "use-grammars"), variant("GrammarSource", "grammar.source")
UNKNOWN = "unknown field `bad`, expected `name` or `source`\nin `grammar`\n"
REJECTED = [
    ("use-grammars = {only = [1], except = false}", SELECTION),
    ("use-grammars = false", SELECTION),
    ('[use-grammars]\nonly = ["a",, "b"]', """Could not parse languages.toml

Caused by:
    TOML parse error at line 2, column 13
      |
    2 | only = ["a",, "b"]
      |             ^
    extra comma in array, expected value
    """),
    ('[[grammar]]\nname="a"\nsource={path=1}', SOURCE),
    ('grammar = [{name="a",source={git="file",rev=123}}]', SOURCE),
    ('[[grammar]]\nname=7\nsource={path="."}', "invalid type: integer `7`, expected a string\nin `grammar.name`\n"),
    ('[[grammar]]\nname="a"\nbad={path="."}', UNKNOWN),
    ('[[grammar]]\nname="a"\nsource={path="."}\nbad=1', UNKNOWN),
    ('[[grammar]]\nname="a"', "missing field `source`\nin `grammar`\n"),
    ('[[grammar]]\nsource={path="a"}', "missing field `name`\nin `grammar`\n"),
    ("grammar = 3", "invalid type: integer `3`, expected a sequence\nin `grammar`\n"),
    ("grammar = [3]", "invalid type: integer `3`, expected struct GrammarConfiguration\nin `grammar`\n"),
]


def unordered(text):
    """The workers of the fork take several grammars in any order."""
    return sorted(re.sub(r" \(\d/", " (", text).splitlines())


def session(exe, config, steps):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        env = dict(PATH=os.environ["PATH"], HOME=tmp, LANG="C.UTF-8", XDG_CONFIG_HOME=f"{tmp}/config",
                   XDG_CACHE_HOME=f"{tmp}/cache", XDG_DATA_HOME=f"{tmp}/data", GIT_CONFIG_NOSYSTEM="1",
                   GIT_TERMINAL_PROMPT="0", GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="maintenance.auto",
                   GIT_CONFIG_VALUE_0="false", GIT_ALLOW_PROTOCOL="file", GOOSE_HELIX_GRAMMAR_JOBS="1",
                   GOOSE_HELIX_RUNTIME=f"{tmp}/config/helix/runtime")

        def git(cwd, *args):
            command = ["git", "-c", "user.name=Test", "-c", "user.email=test@example.test", *args]
            return subprocess.check_output(command, cwd=cwd, env=env, timeout=10).decode().strip()

        for name in ("config/helix/runtime", "remote", "work"):
            (root / name).mkdir(parents=True)
        remote = root / "remote"
        git(remote, "init", "-q")
        (remote / "version").write_text("first\n")
        git(remote, "add", "version")
        git(remote, "commit", "-qm", "first")
        git(remote, "branch", "br")
        git(remote, "tag", "v1")
        revision = git(remote, "rev-parse", "HEAD")
        text = config.replace("$REMOTE", str(remote)).replace("$REV", revision)
        (root / "config/helix/languages.toml").write_text(text)
        for step in steps:
            if callable(step):
                step(root, git)
                continue
            args, expected = step
            result = subprocess.run([exe, *args], cwd=root / "work", env=env, stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=60)
            actual = result.stdout
            if result.stderr:
                actual += "!" + result.stderr.partition(": ")[2]
            actual = actual.replace(revision, "$REV").replace(tmp, "$ROOT").replace("'hx --grammar", "'gx --grammar")
            assert unordered(actual) == unordered(expected), (exe, config, args, actual, expected)
            assert result.returncode == ("!" in expected), (exe, config, args, result.returncode)
        for checkout in root.glob("config/helix/runtime/grammars/sources/*/version"):
            assert checkout.read_text() == "first\n" and not checkout.with_name("extra").exists(), (exe, config)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    reference = parser.parse_args().reference
    for exe in [reference.absolute(), EXE] if reference else [EXE]:
        for config, steps in SESSIONS:
            session(exe, config, steps)
        for config, problem in REJECTED:
            session(exe, config + "\n", [(FETCH, "!" + problem + "\n")])
        print(f"{len(SESSIONS)} grammar sessions and {len(REJECTED)} rejected configurations passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
