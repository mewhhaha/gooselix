#!/usr/bin/env python3
"""Check exact highlights where Helix gives different results by position.

Ropey keeps a text of 1,088 bytes in two chunks of 544. The predicates
`#eq?` and `#any-of?` of tree-house-bindings compare a wrong part of a token
that lies in both chunks. goose-helix always compares the whole token.
reference_spans.txt has the cases known from tests/grammar_sources.py, with
the spans that Helix gives if the token is in one chunk. Further cases there
do not depend on chunks and mark no token.

Each token moves across the boundary, both in new files and with edits in
one editor session. The regular Helix xtask confirms the spans, and that it
differs only for a token in two chunks, with --reference.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory

from terminal import Terminal

ROOT = Path(__file__).resolve().parents[1]
SIZE = 1088
BOUNDARY = SIZE // 2
# The grammars of the file and of its injections, then a title. The source
# follows, with marks around the token and around another span that shows the
# result of the predicate, then a line of dashes and the spans.
HEADER = re.compile(r"^=== (\S+) (.+)\n", re.M)


class Case:
    def __init__(self, languages, title, body):
        self.grammars = languages.split("+")
        self.language, self.title = self.grammars[0], title
        marked, self.spans = body.split("---\n")
        self.source = re.sub("[«»‹›]", "", marked).encode()
        token = marked.translate({ord("‹"): None, ord("›"): None})
        self.start = token.find("«")
        self.size = token.find("»") - self.start - 1
        # A span that a wrong result changes: the token or another one.
        visible = re.search("‹(.*)›", marked) or re.search("«(.*)»", marked)
        if visible:
            text = visible[1]
            self.visible = self.source.index(text.encode())
            self.scope = re.search(rf'^(.*)\t"{re.escape(text)}"$', self.spans, re.M)[1]

    def moved(self, start):
        """The source with blank lines around it that put the token there."""
        before = start - self.start
        return b"\n" * before + self.source + b"\n" * (SIZE - before - len(self.source))

    def positions(self):
        """Starts of the token before, across and after the boundary."""
        return range(BOUNDARY - self.size - 1, BOUNDARY + 2) if self.size > 0 else []

    def is_split(self, start):
        return start < BOUNDARY < start + self.size


def cases():
    text = (ROOT / "tests/reference_spans.txt").read_text()
    parts = HEADER.split(text)[1:]
    return [Case(*parts[i:i + 3]) for i in range(0, len(parts), 3)]


def dump(tool, language, source, env):
    with TemporaryDirectory(dir=env["HOME"]) as folder:
        path = Path(folder) / "source"
        path.write_bytes(source)
        return subprocess.run([*tool, "highlight-check", "--dump", language, path], env=env, check=True,
                              stdout=subprocess.PIPE).stdout.decode()


def check_files(case, goose, rust, env):
    assert dump(goose, case.language, case.source, env) == case.spans, f"{case.title}: other spans"
    if rust:
        assert dump(rust, case.language, case.source, env) == case.spans, f"{case.title}: other spans in Helix"
    for start in case.positions():
        source = case.moved(start)
        assert dump(goose, case.language, source, env) == case.spans, f"{case.title}: other spans at {start}"
        if rust:
            differs = dump(rust, case.language, source, env) != case.spans
            assert differs == case.is_split(start), f"{case.title}: Helix gives {differs} at {start}"


class Editor(Terminal):
    """Move a token across the boundary with edits in one session."""

    def runTest(self):
        """Used without the test loader."""

    def check(self, case, env):
        self.env = dict(env, HOME=str(self.root), XDG_CONFIG_HOME=str(self.root / "config"))
        scopes = set(re.findall(r"^(.*)\t", case.spans, re.M))
        self.file("config/helix/themes/scopes.toml",
                  "".join(f'"{scope}" = "red"\n' for scope in {"ui.selection", *scopes}).encode())
        self.file("config/helix/config.toml", b'theme = "scopes"\n')
        starts = case.positions()
        self.file("source", case.moved(starts[0]))
        self.start("source")
        self.send(f":lang {case.language}\r".encode())
        before = case.source[:case.visible]
        row = starts[0] - case.start + before.count(b"\n") + 1
        column = len(before) - (before.rfind(b"\n") + 1)
        for edit, step in [(b"ggO\x1b[27u", 1)] * (len(starts) - 1) + [(b"ggd", -1)] * (len(starts) - 1):
            self.send(edit)
            row += step
            self.data = b""
            self.send(f"{row}gg{column}l:tree-sitter-highlight-name\r".encode())
            self.expect(case.scope.encode())
        self.send(b":q!\r")
        self.finish()


def check_editor(case, env):
    editor = Editor()
    editor.setUp()
    try:
        editor.check(case, env)
    finally:
        editor.doCleanups()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--goose", type=Path, default=ROOT / "build/xtask")
    parser.add_argument("--reference", type=Path, help="xtask from the pinned Rust checkout")
    parser.add_argument("--runtime", type=Path, default=ROOT / "build/ts_check/runtime")
    args = parser.parse_args()
    goose = [args.goose.resolve(), "--allow-files", "/", "--allow-env", "*", "--"]
    rust = [args.reference.resolve()] if args.reference else None
    grammars = args.runtime.resolve() / "grammars"
    chosen = [case for case in cases() if all((grammars / f"{name}.tsg").exists() for name in case.grammars)]
    assert chosen, "no grammars"
    with TemporaryDirectory(prefix="reference-spans-") as root:
        (Path(root) / "grammars").symlink_to(grammars, target_is_directory=True)
        (Path(root) / "queries").symlink_to(ROOT / "runtime/queries", target_is_directory=True)
        env = dict(PATH=os.environ["PATH"], HOME=root, LANG="C.UTF-8", TERM="xterm-256color",
                   HELIX_RUNTIME=root, GOOSE_HELIX_RUNTIME=root)
        with ThreadPoolExecutor(2) as pool:
            list(pool.map(lambda case: check_files(case, goose, rust, env), chosen))
        moved = [case for case in chosen if case.size > 0]
        for case in moved:
            check_editor(case, env)
    print(f"{len(chosen)} reference spans passed, {len(moved)} across chunks and in the editor, "
          f"{len(cases()) - len(chosen)} without a grammar")


if __name__ == "__main__":
    main()
