#!/usr/bin/env python3
"""Compare queries at every scalar boundary of the full-grammar injection fixtures."""

import argparse
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import tomllib

import core_inspect
import core_newlines
import core_syntax
from grammar_corpus import ROOT, verify_grammars
from grammar_editing import INJECTED

# Code after the selection can displace an earlier comment injection.
JSDOC = [
    ("typescript", "/**\n * Hello world.\n * @example\n * ```ts\n * const x = 1;\n * ```\n */\nlet x;\n"),
    ("javascript", "/**\n * A π constant.\n * @example\n * ```js\n * const π = 3.14;\n * use(π);\n * ```\n */\n"),
    ("typescript", "/** A plain comment. */\n/**\n * @example\n * ```ts\n * let a = 1;\n * ```\n */\n"),
    ("typescript", "/**\n * A comment without an example.\n * @param s Some text.\n */\n"),
]

EXPECTED = {
    "syntax": "4362f8e02b31e8be453590f6e62306c9cc814a2989b2d2d264ce49aa2d457e4b",
    "inspect": "afbfb76f511ea4f2129ae83ab1dadea86830c2868356d7bddf8adcff431f6c15",
    "injections": "ce292ad7f448765aa08219883396a3436a65c2a554250ce869797de2c2877792",
}


def fixtures(sources):
    grouped = {}
    for lang, text in sources:
        grouped.setdefault(lang, []).append(text)
    return core_syntax.batch(grouped, seed=236668)


def splits(sources):
    config = tomllib.loads((ROOT / "languages.toml").read_text())
    widths = {}
    for entry in config["language"]:
        unit = entry.get("indent", {}).get("unit", "    ")
        widths[entry["name"]] = 0 if unit.startswith("\t") else len(unit)
    for i, (lang, text) in enumerate(sources):
        data = text.encode()
        yield f"{lang}-{i}", lang, widths[lang], data, core_newlines.split_points(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, default=ROOT / "build/ts_all/runtime")
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps for Helix")
    args = parser.parse_args()
    runtime = args.runtime.resolve()
    verify_grammars(runtime)
    subprocess.run(
        ["make", "build/test_core_indent", "build/test_core_syntax", "build/test_core_inspect"],
        cwd=ROOT, check=True,
    )
    env = dict(os.environ, GOOSELIX_RUNTIME=str(runtime))
    sources = INJECTED + JSDOC
    batch = fixtures(sources)
    count = core_syntax.check(*batch, env, args.reference_dir, EXPECTED["syntax"])
    print(f"{count} structural editing cases in injected languages passed")
    count = core_inspect.check(*batch, env, args.reference_dir, EXPECTED["inspect"])
    print(f"{count} injected language inspection popups matched")
    with TemporaryDirectory() as tmp:
        reference = None
        if args.reference_dir:
            from core_reference import NEWLINES, native_adapter

            reference = native_adapter(
                args.reference_dir.resolve(), Path(tmp), env, "indent", NEWLINES
            )
        core_newlines.check("injections", splits(sources), env, reference, EXPECTED)


if __name__ == "__main__":
    main()
