#!/usr/bin/env python3
"""Compile external scanners with the front end in src/tree_sitter/cc.

features.c and features.cc use the parts of C and C++ that scanners may use.
expected.txt has what they print when a C compiler builds them with
tests/tree_sitter_scanner.c; --record writes it anew. faults.c does what a
scanner must not do. The directories have the scanners that
src/tree_sitter/scanners has a port of, except HTML, which is in
tests/tree_sitter_core. Each has to do the same as its port for random texts,
states and sets of valid tokens. src/test_scanner.goose runs all of them.
"""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "tests/tree_sitter_scanner"
# Has the headers of Tree-sitter for scanners.
HTML = ROOT / "tests/tree_sitter_core/html/src"
# File, number of tests, number of scanners.
FEATURES = [("features.c", 15, 5), ("features.cc", 7, 1)]
FAULTS = 23
# The scanners with a port: name, file, number of tokens.
PORTS = [
    ("html", HTML / "scanner.c", 9),
    ("yaml", FIXTURES / "yaml/scanner.cc", 105),
    ("markdown", FIXTURES / "markdown/scanner.c", 47),
    ("markdown_inline", FIXTURES / "markdown_inline/scanner.c", 15),
]
STEPS = 200000

PRELUDE = '#include "transcript.h"\n'
UNUSED = "static bool run_scan(int test, TSLexer *lexer, const bool *valid_symbols) { return false; }\n"
# Sources with an error, and what the message has to name.
ERRORS = [
    ("missing.c", "static void run_test(int test) { missing(test); }", "2: undeclared function at `missing`"),
    ("undefined.c", "int elsewhere(int); static void run_test(int test) { elsewhere(test); }", "undefined name `elsewhere`"),
    ("syntax.c", "static void run_test(int test) { test = ; }", "2: expected an expression at `;`"),
    ("header.c", '#include "absent.h"\nstatic void run_test(int test) {}', "cannot find header absent.h"),
    ("brace.c", "static void run_test(int test) { if (test) {", "brace.c:3: expected"),
    ("type.c", "static void run_test(int test) { struct { int a; } s; s = test; }", "cannot convert"),
    ("assembly.c", 'static void run_test(int test) { __asm__("nop"); }', "assembly is not supported"),
    ("directive.c", "#error wrong\nstatic void run_test(int test) {}", "directive.c:2: #error wrong"),
    ("macro.c", "#define TWO(a, b) a\nstatic void run_test(int test) { TWO(1); }", "macro"),
    ("overload.cc", "static void f(int, int) {} static void run_test(int test) { f(test); }", "no function takes these arguments"),
]


def goose(binary, *arguments):
    result = subprocess.run([binary, "--allow-files", "/", "--allow-env", "*", "--", *map(str, arguments)],
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    if result.returncode:
        raise RuntimeError(f"{arguments}: exit {result.returncode}\n{result.stderr.decode()[-500:]}")
    return result.stdout.decode()


def reference(scratch):
    """What the compiled scanners print."""
    text = ""
    for name, tests, scanners in FEATURES:
        compiler = os.environ.get("CXX", "c++") if name.endswith("cc") else os.environ.get("CC", "cc")
        include = ["-w", "-I", HTML, "-I", FIXTURES]
        host = scratch / "host.o"
        subprocess.run([os.environ.get("CC", "cc"), *include, "-c", ROOT / "tests/tree_sitter_scanner.c", "-o", host], check=True)
        subprocess.run([compiler, *include, FIXTURES / name, host, "-o", scratch / "reference"], check=True)
        output = subprocess.run([scratch / "reference", str(tests), str(scanners)], capture_output=True, check=True)
        text += f"{name}\n{output.stdout.decode()}"
    return text


def check_features(binary):
    text = "".join(f"{name}\n{goose(binary, 'run', FIXTURES / name, HTML, tests, scanners)}" for name, tests, scanners in FEATURES)
    expected = (FIXTURES / "expected.txt").read_text()
    for number, (want, got) in enumerate(zip(expected.splitlines(), text.splitlines())):
        if want != got:
            return [f"features: line {number + 1}: {got!r} instead of {want!r}"]
    return [] if text == expected else ["features: the output has another length"]


def check_faults(binary):
    lines = goose(binary, "faults", FIXTURES / "faults.c", HTML, FAULTS).splitlines()
    # The end is a scan, whose own line comes before what became of it.
    del lines[FAULTS:-1]
    expected = ["test 0 went on"] + [f"test {test} stopped" for test in range(1, FAULTS)] + ["scan stopped"]
    return [f"faults: {got!r} instead of {want!r}" for want, got in zip(expected, lines) if want != got] + \
        (["faults: missing tests"] if len(lines) != len(expected) else [])


def check_errors(binary, scratch):
    failures = []
    (scratch / "transcript.h").write_bytes((FIXTURES / "transcript.h").read_bytes())
    for name, source, message in ERRORS:
        file = scratch / name
        file.write_text(PRELUDE + source + "\n" + UNUSED)
        output = goose(binary, "compile", file, HTML).strip()
        if message not in output:
            failures.append(f"errors: {name}: {output!r} instead of {message!r}")
    return failures


def check_ports(binary, scratch):
    """Any change to a source makes its port unfit. A scanner only fails where C would read or write out of bounds."""
    failures = []
    for name, file, tokens in PORTS:
        output = goose(binary, "port", file, HTML, name, tokens, STEPS).strip()
        if not re.fullmatch(r"same \d{5,} tokens, \d+ faults", output):
            failures.append(f"ports: {name}: {output}")
    name, file, tokens = PORTS[-1]
    changed = scratch / file.name
    changed.write_bytes(file.read_bytes() + b"\n")
    output = goose(binary, "port", changed, HTML, name, tokens, STEPS).strip()
    return failures + ([] if output.startswith("no port for ") else [f"ports: changed {name}: {output}"])


def check_damage(binary):
    output = goose(binary, "damage", HTML).splitlines()
    return [] if output == ["shorter files accepted: 0", "done"] else [f"damage: {output}"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_scanner")
    parser.add_argument("--record", action="store_true")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="tree-sitter-scanner-") as directory:
        scratch = Path(directory)
        if args.record:
            (FIXTURES / "expected.txt").write_text(reference(scratch))
            return 0
        failures = check_features(args.binary) + check_faults(args.binary) + check_errors(args.binary, scratch) + \
            check_ports(args.binary, scratch) + check_damage(args.binary)
    for failure in failures:
        print(failure, file=sys.stderr)
    print(f"tree-sitter scanners: {len(failures)} failures")
    return bool(failures)


if __name__ == "__main__":
    sys.exit(main())
