#!/usr/bin/env python3
"""Compile external scanners with the front end in src/tree_sitter/cc.

features.c and features.cc use the parts of C and C++ that scanners may use.
expected.txt has what they print when a C compiler builds them with
tests/tree_sitter_scanner.c; --record writes it anew. faults.c does what a
scanner must not do. src/test_scanner.goose runs all of them.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "tests/tree_sitter_scanner"
# Has the headers of Tree-sitter for scanners.
HTML = ROOT / "tests/tree_sitter_core/html/src"
# File, number of tests, number of scanners.
FEATURES = [("features.c", 12, 4), ("features.cc", 7, 1)]
FAULTS = 21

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
    ("nested.c", "static void run_test(int test) { test = " + "(" * 9999 + "1" + ")" * 9999 + "; }", "nested too deeply"),
    ("itself.c", '#include "itself.c"', "includes are nested too deeply"),
    ("laugh.c", "#define A0 1+\n" + "".join(f"#define A{i + 1} {f'A{i} ' * 10}\n" for i in range(12)) + "int a = A12 1;", "macro expansion is too large"),
    ("paste.c", "#define C(a, b) a##b\n#define D(x) C(x, x)\n#define E(x) D(x)\nint " + "E(" * 40 + "a" + ")" * 40 + ";", "too large"),
    ("quote.c", f"#define S(x) {'#x ' * 2000}\n#define T(x) S(x)\nchar *a = T(T(T(a)));", "too large"),
    ("designator.c", "static int a[2] = {[-1] = 1}; static void run_test(int test) {}", "array index out of range"),
    ("inner.c", "static int a[2][2] = {[1][2] = 1}; static void run_test(int test) {}", "array index out of range"),
    ("template.cc", "template<int N> struct F { F<N + 1> x; }; F<0> f; static void run_test(int test) {}", "too many template instances"),
    ("base.cc", "struct A : A {}; static void run_test(int test) {}", "expected a complete class"),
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
    expected = ["test 0 went on"] + [f"test {test} stopped" for test in range(1, FAULTS)]
    return [f"faults: {got!r} instead of {want!r}" for want, got in zip(expected, lines) if want != got] + \
        (["faults: missing tests"] if len(lines) != FAULTS else [])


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


def write_grammar(directory, scanner):
    """The HTML grammar with another scanner."""
    source = directory / "src"
    shutil.copytree(HTML, source)
    (source / "scanner.c").write_text(scanner)
    return source


def check_includes(binary, scratch):
    """A scanner includes files of its grammar, and each of them only so often."""
    failures = []
    (scratch / "secret.h").write_text("int secret;\n")
    grammar = scratch / "includes"
    source = write_grammar(grammar, '#include "../common/shared.h"')
    (grammar / "common").mkdir()
    (grammar / "common/shared.h").write_text('#include "local.h"')
    local = grammar / "common/local.h"
    os.mkfifo(source / "pipe.h")
    (source / "zero.h").symlink_to("/dev/zero")
    (source / "folder.h").mkdir()
    for i in range(7):
        (source / f"many{i}.h").write_text(f'#include "many{i + 1}.h"\n' * 50)
    (source / "many7.h").write_text("")
    (source / "big.h").write_text("int a;" * 100000)
    for text, message in [
        ("", "does not define"), ('#include "../../secret.h"', "cannot find header ../../secret.h"),
        (f'#include "{scratch}/secret.h"', "cannot find header"), ('#include "/etc/passwd"', "cannot find header"),
        ('#include "../src/pipe.h"', "cannot find header"), ('#include "../src/zero.h"', "cannot find header"),
        ('#include "../src/folder.h"', "cannot find header"), ('#include "../src/many0.h"', "too many includes"),
        ('#include "../src/big.h"\n' * 60, "too large"),
    ]:
        local.write_text(text)
        output = goose(binary, "grammar", source).strip()
        if message not in output:
            failures.append(f"includes: {text[:40]}: {output!r} instead of {message!r}")
    return failures


def check_parsers(binary, scratch):
    """Damaged forms of parser.c, which has to be a regular file."""
    failures = []
    source = write_grammar(scratch / "parsers", "")
    parser = source / "parser.c"
    original = parser.read_text()
    for old, new, message in [
        (".symbol_count = SYMBOL_COUNT", ".symbol_count = 99999999999", "count out of range"),
        ("#define SYMBOL_COUNT ", "#define SYMBOL_COUNT 9999999", "SYMBOL_COUNT"),
        ("[ts_builtin_sym_end] = ", "[1099511627776] = ", "out of range"),
        ("= {", "= {{{{", "parser.c:"), ("ts_symbol_names[] = {", "ts_symbol_names[] = {\"", "parser.c:"),
        ("REDUCE(", "REDUCE(99999999, ", "parser.c:"), ("static", "/*", "unsupported language version"),
    ]:
        if old not in original:
            failures.append(f"parsers: the parser lacks {old}")
        parser.write_text(original.replace(old, new, 1))
        output = goose(binary, "grammar", source).strip()
        if message not in output:
            failures.append(f"parsers: {new}: {output!r} instead of {message!r}")
    parser.unlink()
    os.mkfifo(parser)
    output = goose(binary, "grammar", source).strip()
    if "cannot read" not in output:
        failures.append(f"parsers: a pipe: {output!r}")
    return failures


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
            check_includes(args.binary, scratch) + check_parsers(args.binary, scratch) + check_damage(args.binary)
    for failure in failures:
        print(failure, file=sys.stderr)
    print(f"tree-sitter scanners: {len(failures)} failures")
    return bool(failures)


if __name__ == "__main__":
    sys.exit(main())
