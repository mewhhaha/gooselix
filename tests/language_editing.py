#!/usr/bin/env python3
"""Replay language-dependent edits with and without installed grammars."""

import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from cli import EXE
from interactive_reference import saved_text

ROOT = Path(__file__).resolve().parents[1]
CONFIG = """[editor]
insert-final-newline=false
auto-format=false
auto-completion=false
end-of-line-diagnostics="disable"
lsp.enable=false
"""
DIGESTS = {
    False: "c69acda7d873df982ff9e759a2ded8b1aea0f7c755feea192fe1836a509daf0d",
    True: "406ce7d356fb02dd96155c39a7f527e78891e568c233a7658114052420625b13",
}


def profile(name):
    fields = "[[language]]\nname=" + json.dumps(name) + "\n"
    if name == "example":
        fields += "scope='source.demo'\nfile-types=['dummy']\n"
    return fields


def pairs():
    for path, lang in (("code.rs", "rust"), ("code.go", "go"), ("code.dummy", "example")):
        fields = profile(lang)
        # When the syntax layer is absent, only the global map is used.
        for value, action, editor in itertools.product(
            ("false", "true", "{}", "{'?'='!'}", ""),
            ("i(<esc>", "i?<esc>"),
            ("", "auto-pairs={'?'='!'}\n"),
        ):
            yield path, "\n", action, editor, fields + ("auto-pairs=" + value if value else "")
        # This custom language uses the Rust parser, but retains its own
        # options. Also test a global ban on all pair processing.
        if lang == "example":
            fields += "grammar='rust'\n"
        for value, (action, text), editor in itertools.product(
            ("false", "true", "{}", "{'?'='!'}", "{'«'='»'}"),
            (
                ("i?<esc>", "\n"),
                ("i«<esc>", "\n"),
                ("li<backspace><esc>", "?!\n"),
                ("li<space><esc>", "?!\n"),
                ("li!<esc>", "?!\n"),
                ("li<backspace><esc>", "()\n"),
            ),
            ("", "auto-pairs=false\n"),
        ):
            yield path, text, action, editor, fields + "auto-pairs=" + value


def comments():
    # Keep the no-grammar customization separate from the built-in Rust
    # profile. Rust provides block tokens even on a line-only override.
    def settings():
        for value in ("['##','###']", "'#'", "[]", "['']", "[';','']"):
            for action, text in (
                ("<C-c>", "foo\n"),
                ("j<C-c>", "x\n### hi\n"),
                ("J", "## hi\n## xy\n"),
                ("A<ret><esc>", "## hi\n"),
                ("o<esc>", "### hi\n"),
                ("%<C-c>", "## test\n## two\n"),
                ("J", "foo\nbar\n"),
            ):
                yield text, action, "comment-tokens=" + value
        for value in ("['(*','*)']", "[['(*','*)'],['<<','>>']]", "[]"):
            for text in ("foo\n", "(* hi *)\n", "<< hi >>\n", "(* hi *)\n(* hi *)\n"):
                yield text, "%<space>C", "block-comment-tokens=" + value
        for value in ("[]", "['']", "[';','']", "['','!!']", "['!!',';']"):
            for action, text in (
                ("<C-c>", "abc\n"),
                ("%<C-c>", "/* ab */\n"),
                ("%<space>C", "hi\n"),
                ("J", "a\nb\n"),
                ("o<esc>", "a\n"),
                ("%<C-c>", "!! a\n!! b\n"),
                ("A<ret><esc>", "a\n"),
                ("%<C-c>", "\nabc\n"),
                ("A<ret><esc>", "!! ok\n"),
                # Escape can discard a blank line's whitespace. Type a
                # marker to check indentation and the space after a token.
                ("A<ret>X<esc>", "a\n"),
                ("oX<esc>", "a\n"),
                ("OX<esc>", "a\n"),
                ("oX<esc>", "!! ok\n"),
                ("A<ret>X<esc>", "!! ok\n"),
                ("oX<esc>", "    ok\n"),
                ("A<ret>X<esc>", "   hi\n"),
                ("li<ret>X<esc>", "{}\n"),
                ("oX<esc>", "\n"),
                ("A<ret>X<esc>", "  \n"),
                ("%J", "; a\nb\n; c\n"),
            ):
                yield text, action, "comment-tokens=" + value
        for value in ("[]", "['','']", "['+', '']", "['', '-']", "[['',''],['(*','*)']]", "['%%','%%']"):
            for action, text in (
                ("%<space>C", "abc\n"),
                ("%<space>C", "/* hi */\n"),
                ("%<space>C", "+ a\n"),
                ("%<space>C", "a -\n"),
                ("%<C-c>", "/* hi */\n"),
                ("%<C-c>", "+ abc\n"),
                ("%<C-c>", "abc -\n"),
                ("%<C-c>", "abc\n"),
                ("%<space>C", "(* hi *)\n"),
            ):
                yield text, action, "block-comment-tokens=" + value

    for path, lang in (("code.rs", "rust"), ("code.dummy", "example")):
        fields = profile(lang)
        for text, action, setting in settings():
            yield path, text, action, "", fields + setting


def indentation_and_width():
    for path, lang in (("code.rs", "rust"), ("code.dummy", "example")):
        fields = profile(lang)
        for unit in ("\t", "  ", "x", "  x"):
            for action in ("i<tab><esc>", "<gt><gt>", "A<ret><tab><esc>"):
                yield path, "abcd\n", action, "", fields + "indent=[8," + json.dumps(unit) + "]"
        for width in (0, 1, 7, 18, 80, 65536):
            yield (
                path,
                "alpha bravo charlie delta\n",
                "%:reflow<ret>",
                "",
                fields + f"text-width={width}",
            )


def reloads():
    # The asynchronous config event must finish before the next edit.
    profile = ("[[language]]\nname='custom'\nscope='source.custom'\nfile-types=['dummy']\n"
               "shebangs=['sample']\ncomment-tokens=['!!']\nindent={tab-width=6,unit='   '}\n")
    for filename, text in (("app.rs", "word\n"), ("app.py", "word\n"), ("app.dummy", "word\n"),
                           ("app.other", "word\n"), ("app.other", "#!/bin/sample\nword\n"),
                           ("app.other", "word"), ("app.other", "word\r\n  word\r\n")):
        for language in ("rust", "python", "custom", "text", ""):
            select = f":lang {language}<ret>" if language else ""
            for before, after in (("", "<C-c>"), ("", "i<tab><esc>"), ("", "A<ret><esc>"),
                                  (":indent-style 7<ret>", "i<tab><esc>")):
                yield filename, text, select + before + ":config-reload<ret>" + after, "", profile


def completed_names():
    for tail in ["\nsecond", "\rreturn", "\tcolumn", "\0nul", "%percent", " with'space", "λ", "漢字"]:
        name = "testdialect" + tail
        profile = (f"[[language]]\nname={json.dumps(name, ensure_ascii=False)}\n"
                   "scope='source.example'\nfile-types=['custom']\ncomment-tokens=['!!']\n")
        yield "plain.txt", "word\n", ":lang testdialect<tab><ret><C-c>", "", profile


def cases():
    yield from completed_names()
    yield from dict.fromkeys(itertools.chain(pairs(), comments(), indentation_and_width()))
    yield from reloads()
    yield from aliases()


ALIASES = (
    "example", "Rüst", "code review", "_Rust+", "れんしゅう", "🐝",
    "x" * 64, "x" * 65, "a" * 96 + "α", "β" * 127 + "x", "β" * 128,
)


def aliases():
    # Parser selection is independent of the language's query folder.
    # Linux limits a single folder entry to 255 bytes. A longer name can
    # still select the parser, along with language-specific auto-pairs.
    for name in ALIASES:
        profile = f"""[[language]]
name='{name}'
scope='source.example'
file-types=['custom']
grammar='rust'
auto-pairs={{'?'='!'}}
indent={{tab-width=2,unit='  '}}
"""
        for text, keys in (
            ("\n", "i?<esc>"),
            ("\n", ":config-reload<ret>i?<esc>"),
            ("fn hello() { 1 }\n", "mifcX<esc>"),
            ("fn hello() { 1 }\n", "mafcX<esc>"),
            ("fn main() {\n}\n", "A<ret>X<esc>"),
            ("fn foo() {}\nfn bar() {}\n", "]fcX<esc>"),
            ("fn foo() { let x = 1; }\n", "5lmmcX<esc>"),
        ):
            yield "code.custom", text, keys, "", profile


def query_runtime(runtime):
    queries = runtime / "queries"
    queries.mkdir()
    for path in (ROOT / "runtime/queries").iterdir():
        (queries / path.name).symlink_to(path, target_is_directory=True)
    for name in ALIASES:
        if len(name.encode()) > 255:
            continue
        folder = queries / name
        folder.mkdir()
        for kind in ("highlights", "textobjects", "indents", "injections", "locals"):
            (folder / f"{kind}.scm").write_text("; inherits: rust\n")


def key_bytes(keys):
    for name, value in (
        ("gt", ">"),
        ("ret", "\r"),
        ("tab", "\t"),
        ("esc", "\x1b[27u"),
        ("C-c", "\x03"),
        ("backspace", "\x7f"),
        ("space", " "),
    ):
        keys = keys.replace(f"<{name}>", value)
    return keys.encode()


def update(digest, case, result):
    digest.update(json.dumps(case, ensure_ascii=False, separators=(",", ":")).encode() + b"\n")
    digest.update(result + b"\0")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="regular interactive Helix executable")
    parser.add_argument(
        "--runtime", type=Path, help="runtime with Rust and Go grammars and the Goose helper"
    )
    args = parser.parse_args()
    digest = hashlib.sha256()
    with TemporaryDirectory() as work:
        root = Path(work)
        config = root / "config" / "helix"
        config.mkdir(parents=True)
        runtime = root / "runtime"
        runtime.mkdir()
        query_runtime(runtime)
        if args.runtime:
            grammars = args.runtime.resolve() / "grammars"
            for name in ("rust", "go"):
                if not (grammars / f"{name}.tsg").is_file():
                    parser.error(f"missing grammar for {name}")
            (runtime / "grammars").symlink_to(grammars, target_is_directory=True)
        env = dict(
            PATH=os.environ["PATH"],
            LANG="C.UTF-8",
            TERM="xterm-256color",
            HOME=work,
            XDG_CONFIG_HOME=str(root / "config"),
            XDG_CACHE_HOME=str(root / "cache"),
            XDG_DATA_HOME=str(root / "data"),
            HELIX_RUNTIME=str(runtime),
            GOOSE_HELIX_RUNTIME=str(runtime),
            GOOSE_HELIX_LSP="",
        )
        for i, case in enumerate(cases(), 1):
            filename, text, keys, user, languages = case
            (config / "config.toml").write_text(CONFIG + user)
            (config / "languages.toml").write_text(languages)
            path = root / filename
            path.write_text(text)
            actual = subprocess.check_output(
                [EXE, "--keys", keys, filename], cwd=root, env=env, stdin=subprocess.DEVNULL, timeout=10
            )
            if args.reference:
                steps = []
                if ":config-reload<ret>" in keys:
                    before, keys = keys.split(":config-reload<ret>")
                    steps.append((key_bytes(before) + b":config-reload\r", 5, b"refreshed"))
                steps.append((key_bytes(keys) + b":wq!\r", 5, None))
                expected = saved_text(args.reference.resolve(), path, env, steps)
                if expected != actual:
                    raise AssertionError((i, case, expected, actual))
            update(digest, case, actual)
    result = digest.hexdigest()
    if args.reference:
        print(f"Reference edits digest {result}")
    assert result == DIGESTS[bool(args.runtime)], f"Unexpected edits ({result}). Check with --reference."
    print(f"{i} language editing sessions passed")


if __name__ == "__main__":
    main()
