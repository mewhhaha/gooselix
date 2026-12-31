#!/usr/bin/env python3
"""Compare the Goose port of Tree-sitter's queries with the C library.

Scripts of queries, limits and cursors are run by src/test_query.goose for
the grammars and samples in tests/tree_sitter_core. The queries are those of
their queries.txt, the bundled ones and damaged copies of both. By default
the output is compared with what the C library has printed. --sources names
the directory with tree-house-bindings to run tests/tree_sitter_query.c at
once instead, and --record to write the expected output anew.
"""
import argparse
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory

from tree_sitter_core import FIXTURES, ROOT, Random, Reference, first_difference, run

REFERENCE = ROOT / "tests/tree_sitter_query.c"
PIECES = ["(", ")", "[", "]", "@", "@x", ".", "*", "+", "?", "!", "_", "(_)", '"', '"x"', "#", ":", "/", ";", "\\", " ", "é"]


def handpicked(folder):
    text = (folder / "queries.txt").read_text()
    return [query + "\n" for query in text.split("\n\n")]


def damaged(random, query):
    """The query without one token, or with another one in its place."""
    tokens = re.findall(r'\w+|\s+|"[^"\n]*"|[^\w\s]', query)
    for _ in range(random.pick([1, 1, 2])):
        at = random.below(len(tokens))
        tokens[at:at + random.pick([0, 1, 1, 2])] = [random.pick([*PIECES, "", "", random.pick(tokens)])]
    return "".join(tokens)


def limits(random, text):
    """Lines that limit a cursor."""
    lines = []
    for _ in range(random.below(4)):
        start = random.below(len(text) + 2)
        end = random.pick([0, start, start + random.below(40), len(text)])
        row = random.below(text.count(b"\n") + 1)
        points = f"{row} {random.below(20)} {row + random.below(5)} {random.below(20)}"
        lines.append(random.pick([
            f"bytes {start} {end}", f"points {points}", f"within {start} {end}", f"within_points {points}",
            f"limit {1 + random.below(8)}", f"depth {random.below(4)}",
        ]))
    return lines


def make_script(folder, sample, scratch, seed):
    random = Random(seed)
    text = sample.read_bytes()
    bundled = [path.read_text() for path in sorted((ROOT / "runtime/queries" / folder.name).glob("*.scm"))]
    queries = handpicked(folder)
    whole = [*queries, *bundled]
    lines = [f"open {sample}"]
    for number, query in enumerate([*whole, *(damaged(random, random.pick(queries + bundled)) for _ in range(120))]):
        path = scratch / f"{folder.name}-{number}.scm"
        path.write_text(query)
        lines += ["reset", f"query {path}", "matches", "captures 0"]
        if number < len(whole):
            for _ in range(4):
                lines += ["reset", *limits(random, text), "matches", f"captures {random.below(5)}"]
            # A pattern that is never started, a capture that is never told.
            # C fails an assertion if a disabled pattern starts with `_`.
            capture = re.search(r"@([\w.-]+)", query)
            if capture and number < len(queries) and not re.search(r"\b_\b", query):
                lines += ["reset", "disable 0", f"hide {capture[1]}", "matches", "captures 0"]
    script = scratch / f"{folder.name}.script"
    script.write_text("\n".join(lines) + "\n")
    return script


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_query")
    parser.add_argument("--sources", type=Path, help="directory with tree-house-bindings")
    parser.add_argument("--record", action="store_true")
    parser.add_argument("--seed", type=int, default=1)
    args = parser.parse_args()
    failures, compared = [], 0
    with TemporaryDirectory(prefix="tree-sitter-query-") as directory:
        scratch = Path(directory)
        reference = args.sources and Reference(args.sources, scratch, REFERENCE)
        for folder in sorted(path for path in FIXTURES.iterdir() if path.is_dir()):
            sample, = folder.glob("sample.*")
            script = make_script(folder, sample, scratch, args.seed)
            recorded = folder / "queries_expected.txt"
            if reference:
                expected = run(reference.grammar(folder.name, folder / "src"), script)
                if args.record:
                    recorded.write_text("\n".join(expected) + "\n")
            else:
                expected = recorded.read_text().splitlines()
            compared += len(expected)
            actual = run([args.binary, "--allow-files", "/", "--", folder / "src"], script)
            if difference := first_difference(expected, actual):
                failures.append(f"{folder.name}: {difference}")
    for failure in failures:
        print(failure, file=sys.stderr)
    print(f"tree-sitter queries: {compared} results, {len(failures)} differences")
    return bool(failures) or not compared


if __name__ == "__main__":
    sys.exit(main())
