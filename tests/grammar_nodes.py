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

# The braces enclosing an HCL object have named wrappers. In a template
# interpolation the opening brace is one character of a larger token.
HCL = [
    ("hcl", 'resource "r" "x" {\n  settings = {\n    label = "${join(",", var.items)}"\n    owner = "${var.name}"\n  }\n}\n'),
    ("hcl", 'data "template_file" "s" {\n  vars = { proxy = var.http_proxy }\n}\n'),
    ("hcl", 'variable "t" {\n  default = { a = [1, 2], b = { "hello" = "${var.name}" } }\n}\n'),
]

EXPECTED = {
    "syntax": "03a246c4355af742703e40c74cb9cfb9cfcff295d05a3f11b96c08df1352ef23",
    "inspect": "54e75953203eac466ebc949dd43c0fd65b7c51a83187e59b574ee46698ae9861",
    "injections": "8e81c8085e496327c49806a5abafa6d7c037eefaa1272ef89ac926df074bb8f4",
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


def structural_batch(batch):
    labels, data = batch
    labels = labels.copy()
    # On a large file the native cursor returns a branch. Sibling
    # wrappers still have children even when those children are omitted.
    for size in (0, 65536):
        text = "#" + "x" * size + "\n" + HCL[0][1]
        pairs = []
        for word in ("settings", "label", "join", "var.items", "owner", "var.name", "{", "}"):
            at = text.index(word)
            pairs.append(f"{at},{at + 1}")
            labels.append(("hcl", size, at, at + 1))
        data += f"hcl\t{';'.join(pairs)}\t{text}\0".encode()
    return labels, data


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
    env = dict(os.environ, GOOSE_HELIX_RUNTIME=str(runtime))
    sources = INJECTED + JSDOC + HCL
    batch = fixtures(sources)
    count = core_syntax.check(
        *structural_batch(batch), env, args.reference_dir, EXPECTED["syntax"]
    )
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
