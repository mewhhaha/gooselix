#!/usr/bin/env python3
"""Replay source integration tests. Only pass inputs to the Goose process."""
import argparse
import collections
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CASES = ROOT / "tests" / "helix"


def inputs(selector, runtime=None):
    """Cases with a "grammar" also record in "plain" what Helix does without it."""
    for fixture in sorted(CASES.rglob("*.jsonl")):
        path = str(fixture.relative_to(CASES).with_suffix(""))
        for number, line in enumerate(fixture.read_text().splitlines(), 1):
            case = json.loads(line)
            label = f"{path}:{number} {case['name']}"
            if selector and not any(part in label for part in selector):
                continue
            keys = ("input", "keys", "file", "ranges", "primary", "bindings", "pairs")
            before = {k: case[k] for k in keys if k in case}
            keys = ("text", "selections", "index", "status", "error")
            expected = {k: case[k] for k in keys if k in case}
            assert expected
            if "grammar" in case and not (runtime and (runtime / "grammars" / f"{case['grammar']}.tsg").exists()):
                expected |= case["plain"]
            yield label, before, expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("select", nargs="*", help="case path, number (e.g. movement:35) or test name")
    parser.add_argument("-v", "--verbose", action="store_true", help="show input and actual editor state")
    parser.add_argument("--binary", type=Path, default=ROOT / "build" / "test_cases")
    parser.add_argument("--timeout", type=int, default=120)
    args = parser.parse_args()
    env = os.environ.copy()
    runtime = None
    if "GOOSE_HELIX_RUNTIME" in env:
        runtime = Path(env["GOOSE_HELIX_RUNTIME"]).resolve()
        env["GOOSE_HELIX_RUNTIME"] = str(runtime)
    cases = list(inputs(args.select, runtime))
    if not cases:
        parser.error("no matching tests")
    data = b"".join((json.dumps(item, ensure_ascii=False) + "\n").encode() for _, item, _ in cases)
    with tempfile.TemporaryDirectory() as work:
        result = subprocess.run([args.binary.resolve(), "--allow-files", "/", "--allow-env", "*", "--"],
                                input=data, capture_output=True, timeout=args.timeout, env=env, cwd=work)
    output = result.stdout.splitlines()
    if result.stderr:
        sys.stderr.buffer.write(result.stderr)
    failures = collections.Counter()
    if len(output) != len(cases) or result.returncode:
        print(f"Runner exited {result.returncode} after {len(output)}/{len(cases)} cases", file=sys.stderr)
        if len(output) < len(cases):
            print("Next test", cases[len(output)][0], file=sys.stderr)
        return 2
    for (label, before, expected), line in zip(cases, output, strict=True):
        actual = json.loads(line)
        if any(actual.get(key) != value for key, value in expected.items()):
            failures[label.split(":", 1)[0]] += 1
            print("FAIL", label, repr(before["keys"]))
            if args.verbose:
                print("    input", before)
                print("   actual", actual)
                print(" expected", expected)
            else:
                for key, value in expected.items():
                    if actual.get(key) != value:
                        print(" ", key, repr(actual.get(key)), "!=", repr(value))
    print(f"{len(cases) - failures.total()}/{len(cases)} Helix integration cases passed")
    if failures:
        print("Failures by file", dict(failures))
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
