#!/usr/bin/env python3
"""Compare highlight dumps on a deterministic sample of real source files."""

import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
import difflib
import hashlib
import os
from pathlib import Path
import random
import tempfile
import tomllib

from grammar_corpus import ROOT, run, verify_grammars
from reference_spans import cases as known_cases

# Resolve extensions shared by several languages to one consistent grammar.
EXTENSIONS = {
    "rust": "rs", "python": "py", "toml": "toml", "c": "c h", "cpp": "hpp cpp",
    "javascript": "js", "typescript": "ts", "html": "html", "markdown": "md",
    "bash": "sh bash", "go": "go", "lua": "lua", "ruby": "rb", "css": "css",
    "yaml": "yaml yml", "json": "json", "query": "scm", "tsx": "tsx",
    "java": "java", "kotlin": "kt", "zig": "zig", "ocaml": "ml", "haskell": "hs",
    "elixir": "ex exs", "nix": "nix", "scala": "scala", "swift": "swift", "sql": "sql",
    "php": "php", "c-sharp": "cs", "vue": "vue", "diff": "patch", "dockerfile": "dockerfile",
    "r": "r R", "latex": "tex", "vim": "vim", "perl": "pl", "clojure": "clj",
    "dart": "dart", "erlang": "erl", "hcl": "tf", "julia": "jl", "lean": "lean",
    "ron": "ron", "typst": "typ", "xml": "xml",
}


def samples(roots, seed):
    languages = tomllib.loads((ROOT / "languages.toml").read_text())["language"]
    names = {language["name"] for language in languages}
    by_suffix = {ext: name for name, exts in EXTENSIONS.items() if name in names for ext in exts.split()}
    files = defaultdict(list)
    for root in roots:
        if not root.is_dir():
            raise SystemExit(f"Missing source directory {root}")
        for parent, directories, filenames in os.walk(root):
            directories[:] = sorted(set(directories) - {".git", "target", "node_modules", ".github"})
            for name in sorted(filenames):
                lang = by_suffix.get(name.rsplit(".", 1)[-1])
                if lang:
                    path = Path(parent) / name
                    if not path.is_symlink() and path.is_file() and 320 <= path.stat().st_size <= 19000:
                        files[lang].append(path)

    for language, paths in sorted(files.items()):
        random.Random(seed).shuffle(paths)
        limit = 62 if language in {"rust", "c", "python", "markdown", "javascript", "typescript"} else 23
        seen = set()
        for path in paths:
            data = path.read_bytes()
            if b"\0" in data or len(data.splitlines()) < 4:
                continue
            try:
                data.decode()
            except UnicodeDecodeError:
                continue
            key = hashlib.sha256(data).digest()
            if key not in seen:
                yield language, path
                seen.add(key)
            if len(seen) == limit:
                break


def compare(case, goose, rust, env):
    language, path = case

    def dump(tool, file):
        return run([*tool, "highlight-check", "--dump", language, file], env)

    expected = dump(rust, path)
    actual = dump(goose, path)
    if actual == expected:
        return expected.count(b"\n"), "exact"

    delta = list(difflib.unified_diff(expected.decode().splitlines(), actual.decode().splitlines(),
                                      "Helix", "goose-helix", lineterm="", n=1))
    # A predicate in the pinned Tree-house bindings can give a different
    # result when a token straddles a Ropey chunk. Report this separately
    # only if Goose is unchanged and Rust reproduces it with added blank lines.
    # tests/reference_spans.py examines the known cases.
    with tempfile.TemporaryDirectory() as work:
        candidate = Path(work) / path.name
        source = path.read_bytes()
        for count in (31, 193, 337, 5, 67, 521, 709):
            candidate.write_bytes(b"\n" * count + source)
            if dump(goose, candidate) == actual and dump(rust, candidate) == actual:
                scopes = {line[1:].split("\t")[0] for line in delta[2:] if line.startswith("+")}
                known = any(case.language == language and case.scope in scopes for case in known_cases() if case.size > 0)
                print(f"{'Known' if known else 'New'} position-sensitive case in {language} {path} (+{count} lines)",
                      *([] if known else delta[2:]), sep="\n", flush=True)
                return expected.count(b"\n"), "known" if known else "position-sensitive"
    print(f"Difference in {language} {path}\n" + "\n".join(delta)[:1200], flush=True)
    return expected.count(b"\n"), "different"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helix", type=Path, default=ROOT.parent / "helix")
    parser.add_argument("--reference", type=Path, required=True, help="xtask from the pinned Rust checkout")
    parser.add_argument("--goose", type=Path, default=ROOT / "build/xtask")
    parser.add_argument("--runtime", type=Path, default=ROOT / "build/ts_all/runtime")
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--seed", type=int, default=92065302)
    parser.add_argument("--strict", action="store_true", help="fail on position-sensitive results too")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    runtime = args.runtime.resolve()
    verify_grammars(runtime)
    cases = list(samples([args.helix.resolve(), runtime / "grammars/sources"], args.seed))
    if not cases:
        raise SystemExit("No usable source files")
    print(f"Checking {len(cases)} sources in {len(set(lang for lang, _ in cases))} languages", flush=True)
    goose = [args.goose.resolve(), "--allow-files", "/", "--allow-env", "*", "--"]
    rust = [args.reference.resolve()]
    counts = defaultdict(int)
    spans = 0
    with tempfile.TemporaryDirectory() as temp:
        (Path(temp) / "grammars").symlink_to(runtime / "grammars", target_is_directory=True)
        (Path(temp) / "queries").symlink_to(ROOT / "runtime/queries", target_is_directory=True)
        env = dict(PATH=os.environ["PATH"], HOME=temp, HELIX_RUNTIME=temp, GOOSE_HELIX_RUNTIME=temp)
        with ThreadPoolExecutor(args.jobs) as pool:
            for i, (n, status) in enumerate(pool.map(lambda case: compare(case, goose, rust, env), cases), 1):
                spans += n
                counts[status] += 1
                if i % 100 == 0:
                    print(f"{i}/{len(cases)} sources compared", flush=True)
    print(f"{spans} spans in {len(cases)} sources, {counts['exact']} exact, "
          f"{counts['known']} known and {counts['position-sensitive']} new position-sensitive, "
          f"{counts['different']} other differences")
    if counts["different"] or (args.strict and counts["exact"] < len(cases)):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
