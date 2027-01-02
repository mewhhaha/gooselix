#!/usr/bin/env python3
"""Compare the four Tree-sitter inspection popups with Helix and the default theme."""

import argparse
import hashlib
import os
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from core_syntax import ROOT, batch

ACTIONS = ("scopes", "layers", "subtree", "highlight-name")
EXPECTED = "f81462b4e9ab45a53ae49d06decd60acd5d5c84c0acbde7c1a9de353b0b9cca0"


def cases():
    labels, data = batch()
    large = "fn call() { other(value); }\n" * 2500
    extras = [
        # The document exceeds the native branch threshold. Ask for the
        # identifier, enclosing call and function at one position.
        ("rust", large, [(18, 19), (12, 23), (0, 27)]),
        ("text", "No grammar\n", [(0, 1)]),
        ("rust", "", [(0, 0)]),
        # Anonymous tokens immediately after hidden zero-width siblings.
        ("bash", "tarname=npm-$(node ../../cli.js -v).tgz\n", [(11, 12), (12, 13)]),
        (
            "tsx",
            "function View({text}:{text:string}) {\n  return <h1>{text}</h1>\n}\n",
            [(32, 33), (34, 33), (33, 35)],
        ),
        ("rust", 'fn foo() { let s = "hello\\n"; }\n', [(0, 32), (32, 32), (20, 28)]),
        (
            "html",
            "<script>let n = 1;</script>\n",
            [(8, 18), (8, 17), (17, 18), (0, 28)],
        ),
    ]
    for lang, text, points in extras:
        for a, b in points:
            assert max(a, b) <= len(text.encode())
            labels.append((lang, -1, a, b))
        data += f"{lang}\t{';'.join(f'{a},{b}' for a, b in points)}\t{text}\0".encode()
    return labels, data


def compare(labels, actual, expected):
    for i, (got, want) in enumerate(
        zip(actual.split(b"\0"), expected.split(b"\0"), strict=True)
    ):
        if got == want:
            continue
        idx, cmd = divmod(i, len(ACTIONS))
        raise AssertionError(
            f"{labels[idx]} :tree-sitter-{ACTIONS[cmd]} Helix {want!r}, Goose {got!r}"
        )


def check(labels, data, env, reference_dir, digest_expected):
    cmd = [
        ROOT / "build/test_core_inspect",
        "--allow-files",
        "/",
        "--allow-env",
        "*",
        "--",
    ]
    actual = subprocess.check_output(cmd, input=data, env=env)
    count = len(labels) * len(ACTIONS)
    assert actual.count(b"\0") == count, "Incomplete inspection results"
    if reference_dir:
        from core_reference import INSPECT, native_adapter

        with TemporaryDirectory() as tmp:
            reference = native_adapter(
                reference_dir.resolve(),
                Path(tmp),
                env,
                "inspect",
                INSPECT,
                ["helix_view"],
            )
            expected = subprocess.check_output([reference], input=data, env=env)
        compare(labels, actual, expected)
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == digest_expected, (
        f"Unexpected result {digest}. Check installed grammars or use --reference-dir."
    )
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference-dir",
        type=Path,
        help="Cargo deps containing the built helix_core and helix_view libraries",
    )
    args = parser.parse_args()
    subprocess.run(["make", "build/test_core_inspect"], cwd=ROOT, check=True)
    env = dict(os.environ)
    env.setdefault("GOOSE_HELIX_RUNTIME", str(ROOT / "build/ts_check/runtime"))
    labels, data = cases()
    count = check(labels, data, env, args.reference_dir, EXPECTED)
    print(f"{count} syntax inspection popups matched")


if __name__ == "__main__":
    main()
