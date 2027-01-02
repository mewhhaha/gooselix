#!/usr/bin/env python3
"""Compare the Goose port of the Tree-sitter parser with the C library.

Scripts of edits are run by src/test_parser_core.goose. By default its output
is compared with what the C library has printed for the grammars and samples
in tests/tree_sitter_core. With --sources, tests/tree_sitter_core.c is built
from the vendored library and runs the same scripts at once, for any grammars
in that directory. --record does this to write the expected output anew.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "tests/tree_sitter_core"
REFERENCE = ROOT / "tests/tree_sitter_core.c"
FRAGMENTS = [
    b'"', b"'", b"{", b"}", b"(", b")", b"<", b">", b"[", b"]", b"\n", b"\r\n", b" ", b"  ", b"\t", b"/*", b"*/", b"//",
    b"#", b"`", b"\\", b";", b":", b"-", b"0", b"a", b"\x00", "€".encode(), "😀".encode(), b"\xc3", b"\xff",
]
SECONDS = 60
# Some scanners read memory before they write to it. Fill it with 0xfe, as the
# port does, instead of what a previous parse has left there.
FILL_MEMORY = {"GLIBC_TUNABLES": "glibc.malloc.tcache_count=0:glibc.malloc.perturb=1"}


class Random:
    """The same numbers in every version of Python."""

    def __init__(self, seed):
        self.state = seed * 2654435761 & 0xffffffff

    def below(self, limit):
        self.state = (self.state * 1103515245 + 12345) & 0xffffffff
        return (self.state >> 8) % limit

    def pick(self, items):
        return items[self.below(len(items))]


def ranges(random, size):
    points = sorted({random.below(size + 1) for _ in range(2 * (1 + random.below(4)))})
    return "ranges " + " ".join(map(str, points[:len(points) // 2 * 2]))


def edit(random, size, words):
    """A random edit and the size of the text after it."""
    start = random.below(size + 1)
    removed = min(size - start, random.pick([0, 0, 1, 1, 2, 3, 5, 80]))
    if random.below(3):
        added = random.pick(FRAGMENTS)
    else:
        added = b"".join(random.pick(words) for _ in range(random.below(6)))
    return f"edit {start} {removed} {added.hex()}", size - removed + len(added)


def make_script(path, seed, rounds):
    random = Random(seed)
    text = path.read_bytes()
    size = len(text)
    words = re.findall(rb"\w+|\s+|[^\w\s]", text[:20000]) or [b"a"]
    lines = [f"open {path}"]
    if random.below(4) == 0:
        lines.append(ranges(random, size))
    lines += ["parse", f"probe {seed} 100"]
    for _ in range(rounds):
        for _ in range(random.pick([1, 1, 1, 2, 3])):
            line, size = edit(random, size, words)
            lines.append(line)
        if random.below(8) == 0:
            lines.append(ranges(random, size))
        lines += ["reparse", f"probe {random.below(1000)} 30"]
        if random.below(6) == 0:
            lines.append("parse")
    return "\n".join(lines) + "\n"


def run(command, script):
    result = subprocess.run([*command, script], stdin=subprocess.DEVNULL, capture_output=True, timeout=SECONDS,
                            env=os.environ | FILL_MEMORY)
    if result.returncode:
        raise RuntimeError(f"{command[0]} {script}: exit {result.returncode}\n{result.stderr.decode()[-500:]}")
    return result.stdout.decode().splitlines()


def goose(binary, grammar, script):
    lines = run([binary, "--allow-files", "/", "--", grammar], script)
    if not lines or lines.pop() != "live 0":
        raise RuntimeError(f"{script}: not all subtrees were released")
    return lines


def first_difference(expected, actual):
    for number, (want, got) in enumerate(zip(expected, actual)):
        if want != got:
            return f"line {number + 1}: {got!r} instead of {want!r}"
    return None if len(expected) == len(actual) else f"{len(actual)} lines instead of {len(expected)}"


class Reference:
    """The C library and the grammars as shared libraries."""

    def __init__(self, sources, build, program=REFERENCE):
        self.sources = sources
        self.build = build
        self.binary = build / "reference"
        library, = sources.glob("tree-house-bindings-*/vendor")
        self.compile("-O2", "-I", library / "include", "-I", library / "src", program, "-ldl", "-o", self.binary)

    def compile(self, *arguments):
        compiler = os.environ.get("CC", "cc")
        subprocess.run([compiler, "-w", *map(str, arguments)], stdin=subprocess.DEVNULL, check=True)

    def grammar(self, name, source):
        """The command that parses with a grammar, whose headers may only be in the sources."""
        files = [source / "parser.c", *source.glob("scanner.c"), *source.glob("scanner.cc")]
        library = self.build / f"{name}.so"
        runtime = ["-lstdc++"] if files[-1].suffix == ".cc" else []
        self.compile("-O1", "-shared", "-fPIC", "-ftrivial-auto-var-init=zero", "-I", source,
                     "-I", self.sources / name / "src", *files, *runtime, "-o", library)
        text = (source / "parser.c").read_text(errors="replace")
        symbol = re.search(r"\*\s*(tree_sitter_\w+)\((?:void)?\)\s*\{", text)[1]
        return [self.binary, library, symbol]


def corpus(source):
    """The inputs of a grammar's own tests, in one text."""
    texts = []
    for path in sorted(source.glob("**/corpus/**/*")):
        if path.is_file():
            pattern = rb"^={3,}[^\n]*\n(?:[^\n]*\n)+?={3,}[^\n]*\n(.*?)\n-{3,}[^\n]*\n"
            texts += re.findall(pattern, path.read_bytes().replace(b"\r\n", b"\n"), re.S | re.M)
    return b"\n".join(texts)


def check_fixtures(args, scratch):
    """Returns the failures and the number of parses."""
    failures, parses = [], 0
    reference = Reference(args.sources, scratch) if args.record else None
    for folder in sorted(path for path in FIXTURES.iterdir() if path.is_dir()):
        sample, = folder.glob("sample.*")
        command = reference and reference.grammar(folder.name, folder / "src")
        recorded = folder / "expected.txt"
        lines = []
        for seed in range(args.scripts):
            script = scratch / f"{folder.name}-{seed}"
            script.write_text(make_script(sample, seed + 1, args.rounds))
            lines.append(run(command, script) if command else goose(args.binary, folder / "src", script))
            if folder.name == "html" and not command:
                # The scanner that its port replaces has to do the same.
                script.write_text("machine\n" + script.read_text())
                if goose(args.binary, folder / "src", script) != lines[-1]:
                    failures.append(f"{folder.name}: script {seed}: the scanner and its port differ")
        lines = [line for output in lines for line in output]
        parses += sum(line.startswith("raw") for line in lines)
        if command:
            recorded.write_text("\n".join(lines) + "\n")
        elif difference := first_difference(recorded.read_text().splitlines(), lines):
            failures.append(f"{folder.name}: {difference}")
    return failures + check_list(args, scratch) + check_storage(args, scratch) + check_damage(args, scratch), parses


# Changes to a grammar that once stopped the program or kept it busy.
DAMAGE = {
    "html": [257, 3040, 24103, 70271, 107715],
    "json": [6, 320, 54767],
    "ungrammar": [1454, 33792, 43601],
    "varlink": [69, 35622, 55119],
}


def check_damage(args, scratch):
    """A damaged grammar is refused or finishes, whatever the result."""
    failures = []
    for name, changes in DAMAGE.items():
        folder = FIXTURES / name
        sample, = folder.glob("sample.*")
        lines = [f"open {sample}", "damage 0 1500", *(f"damage {change} {change + 1}" for change in changes)]
        script = scratch / f"{name}-damage"
        script.write_text("\n".join(lines) + "\n")
        try:
            output = goose(args.binary, folder / "src", script)
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            failures.append(f"damage: {name}: {error}")
            continue
        if sum(line.startswith("valid") for line in output) != len(lines) - 1:
            failures.append(f"damage: {name}: {output}")
    return failures


def check_list(args, scratch):
    """An edit in a long list costs the parser a few nodes, not all of it."""
    script = scratch / "list"
    script.write_text("list 2000\n")
    line, = goose(args.binary, FIXTURES / "json/src", script)
    return [] if line.startswith("list ") and int(line.split()[1]) < 200 else [line]


def check_storage(args, scratch):
    """Neither cancelled parses nor many edits may leave anything behind."""
    folder = FIXTURES / "html"
    sample, = folder.glob("sample.*")
    size = sample.stat().st_size
    edits = []
    for start in range(0, size, 13):
        edits += [f"edit {start} 0 3c62", "reparse", f"edit {start} 2 ", "cancel 0", "reparse"]
    script = scratch / "storage"
    script.write_text("\n".join([f"open {sample}", "parse", *([*edits, "arenas"] * 8)]) + "\n")
    output = goose(args.binary, folder / "src", script)
    arenas = [line for line in output if line.startswith("arenas")]
    failures = [f"storage: {line}" for line in output if line.startswith("cancel") and line != "cancel false 0"]
    if arenas[2] != arenas[-1]:
        failures.append(f"storage: grew from {arenas[2]} to {arenas[-1]}")
    return failures


def compare_grammar(args, reference, name, scratch):
    source = args.sources / name / "src"
    text = corpus(args.sources / name)
    if not (source / "parser.c").exists() or not text:
        return [], 0
    command = reference.grammar(name, source)
    failures, parses = [], 0
    for seed in range(args.scripts):
        sample = scratch / f"{name}-{seed}.txt"
        start = seed * len(text) // args.scripts
        sample.write_bytes(text[start:start + 6000])
        script = scratch / f"{name}-{seed}"
        script.write_text(make_script(sample, seed + 1, args.rounds))
        try:
            expected = run(command, script)
        except (RuntimeError, subprocess.TimeoutExpired) as error:
            print(f"{name}: no expectation, the C library failed: {error}", file=sys.stderr)
            continue
        parses += sum(line.startswith("raw") for line in expected)
        if difference := first_difference(expected, goose(args.binary, source, script)):
            failures.append(f"{name}: script {seed}: {difference}")
    return failures, parses


def compare_sources(args, scratch):
    reference = Reference(args.sources, scratch)
    names = args.languages.split(",") if args.languages else sorted(path.name for path in args.sources.iterdir())

    def compare(name):
        try:
            return compare_grammar(args, reference, name, scratch)
        except (RuntimeError, subprocess.SubprocessError) as error:
            return [f"{name}: {error}"], 0

    with ThreadPoolExecutor(args.jobs) as pool:
        results = list(pool.map(compare, names))
    return [failure for failures, _ in results for failure in failures], sum(parses for _, parses in results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_parser_core")
    parser.add_argument("--sources", type=lambda path: Path(path).resolve(),
                        help="directory with grammar sources and tree-house-bindings")
    parser.add_argument("--languages", help="names in --sources, separated by commas")
    parser.add_argument("--record", action="store_true")
    parser.add_argument("--scripts", type=int, default=6)
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="tree-sitter-core-") as directory:
        check = check_fixtures if args.record or not args.sources else compare_sources
        failures, parses = check(args, Path(directory))
    if not parses:
        failures.append("nothing was parsed")
    for failure in failures:
        print(failure, file=sys.stderr)
    print(f"tree-sitter core: {parses} parses, {len(failures)} differences")
    return bool(failures)


if __name__ == "__main__":
    sys.exit(main())
