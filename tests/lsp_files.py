"""Replay dynamic LSP watchers and file operation filters from both editors."""

import argparse
import hashlib
import json
import random
from pathlib import Path
import subprocess
import tempfile

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
HEADER = r"""
use std::{collections::HashMap, io::{self, BufRead}, path::{Path, PathBuf}};
use globset::{GlobBuilder, GlobSet, GlobSetBuilder};
use helix_lsp_types as lsp;
"""
DRIVER = r"""
fn main() {
    use lsp::FileChangeType as Change;
    for line in io::stdin().lock().lines() {
        let row: serde_json::Value = serde_json::from_str(&line.unwrap()).unwrap();
        let options = serde_json::from_value(row.clone()).unwrap();
        let filter = FileOperationFilter::new(Some(&options));
        let mut registrations = HashMap::new();
        for event in row["events"].as_array().unwrap() {
            let id = event["id"].as_str().unwrap();
            if event.get("watchers").is_none() {
                registrations.remove(id);
            } else if let Ok(options) = serde_json::from_value(event.clone()) {
                match Watchers::new(options) {
                    Ok(watches) => { registrations.insert(id, watches); }
                    Err(_) => { registrations.remove(id); }
                }
            }
        }
        let mut bits = String::new();
        for name in row["paths"].as_array().unwrap() {
            let file = Path::new(name.as_str().unwrap());
            for directory in [false, true] {
                bits.push(if filter.has_interest(file, directory) { '1' } else { '0' });
            }
            for kind in [Change::CREATED, Change::CHANGED, Change::DELETED] {
                let found = registrations.values().any(|w| w.is_match(file, kind));
                bits.push(if found { '1' } else { '0' });
            }
        }
        println!("{bits}");
    }
}
"""


def adapter(helix, deps, work):
    source = helix / "helix-lsp/src"
    operations = (source / "file_operations.rs").read_text()
    events = (source / "file_event.rs").read_text()
    # The matchers are private. Compile their definitions with the same
    # Cargo dependencies as the pinned Helix build.
    filters = operations[operations.index("#[derive"):operations.index("pub(crate) struct FileOperationsInterest")]
    filters = filters[:filters.rindex("#[derive")]
    watches = events[events.index("struct Globs {"):events.index("/// The Handler")]
    return compile_adapter(deps, work, "file_interest", HEADER + filters + watches + DRIVER,
                           ["helix_lsp", "helix_lsp_types", "globset", "log", "serde_json"])


PATHS = [
    "/", "/src", "/src/", "/src.rs", "/src/a.rs", "/src/b.RS", "/src/foo.rs", "/src/π.rs",
    "/src/Π.rs", "/src/Ä.rs", "/src/ä.RS", "/src/ABC.RS", "/src/A.rs", "/src/z.rs", "/src/[.rs",
    "/src/_.rs", "/src/0.rs", "/src/-.rs", "/src/].rs", "/src/^.rs", "/src/hello.rs", "/src/other.lua",
    "/src/.rs", "/src/file.txt", "/src/bin", "/src/bin/abc.rs", "/src/bin/A.RS", "/src/bin/main.rs",
    "/src/bin/src/main.rs", "/src/bin/file.txt", "/src/foo/bar.rs", "/src/foo.rs/main.rs",
    "/src/space file.rs", "/src/📁/π.rs", "/src/π/猫.toml", "/src/bin/Cargo.toml",
    "/src/file\nname.rs", "/other/file.rs", "/other/src/a.rs", "/src2/a.rs",
    "/src//a.rs", "/src/./a.rs", "/./src/a.rs", "//src/a.rs", "/src/../other/file.rs", "/src/a.rs/",
]
PATTERNS = [
    "", "*", "**", "?", "**/", "*.rs", "*.RS", "?.rs", "??.rs", "???.rs", "*.{rs,toml}",
    "**/*.rs", "**/*.RS", "**/?.rs", "**/??.rs", "**/bin/*", "**/bin/**", "**/main.rs",
    "**/*.{rs,RS,txt}", "{**/bin,**/foo}/*.rs", "*.r?", "a.rs", ".", "*/**", "bin/*.rs",
    "**/{a,b}.rs", "**/{,foo}*.rs", r"**/\*.rs", "src/**/a.rs", "src/**/*.rs", "src/*.rs",
    "/src/*.rs", "/src/*/*.rs", "/src/**", "/src/**/foo.rs", "/src/**/?.rs", "/src/π.rs",
    "/SRC/*.RS", "/Src/**/*.Rs", "/src/π/**", "/src/{bin,bar}/*.rs", "/src/[a-z].rs",
    "/src/*[!b].rs", "/src/{b,B}.*", "**/[!a-z].rs", "**/[A-z].rs", "**/[a-Z].rs",
    "**/[A-F0-9].rs", "**/[!B-^].rs", "**/[?-Z].rs", "**/[a-bZ].rs", "**/[\\-a].rs",
    "**/[AB].rs", "**/[^a-b].rs", "**/[A-`].rs", "**/[]-z].rs", "**/[-A].rs",
    "**/Ä.rs", "{a,{b,c}}", "**/*.rs/", "[]", "[broken", "abc\\", "a{b", "foo}bar",
]


def watcher(pattern, base=None, kind=None):
    value = pattern if base is None else dict(baseUri=base, pattern=pattern)
    row = dict(globPattern=value)
    if kind is not None:
        row["kind"] = kind
    return row


def operations():
    for pattern in PATTERNS:
        for ignore in (False, True):
            item = dict(glob=pattern, options=dict(ignoreCase=ignore))
            for matches, scheme in [(None, None), ("file", "file"), ("folder", "file")]:
                yield [dict(pattern=dict(item, matches=matches), scheme=scheme)], []
    for scheme in ("", "untitled", "FILE", "file", None):
        yield [dict(pattern=dict(glob="**"), scheme=scheme)], []
    for low, high in [("A", "z"), ("a", "Z"), ("-", "F"), ("_", "b"), ("Q", "Z"), ("^", "a")]:
        for op in ("", "!", "^"):
            yield [dict(pattern=dict(glob=f"/src/[{op}{low}-{high}].rs", options=dict(ignoreCase=True)))], []


def watching():
    for i, pattern in enumerate(PATTERNS):
        for base in [None, "file:///src", "file:///src/", {"uri": "file://LOCALHOST/src/", "name": "folder"}]:
            yield [], [dict(id="dynamic", watchers=[watcher(pattern, base, 1 + i % 7)])]
    for base in [
        "file:///", "file:///src", "file:///src/.", "file:///./src//", "file:////src/", "file:///src/bin",
        "file:///src/../other", "file:///src/bin/../", "file://localhost/src/#section", "file:///src?query",
        "file:///src/./bin/", "file:///src/%CF%80/", "file:///src%2Fbin/", "file:///src/%2e/bin",
        "file://host/src", "untitled:other", "file:///src%00", "https://example.org/src", "file:///src/📁",
    ]:
        for pattern in ["", "**", "*.rs", "**/*.rs", "bin/*.rs", "a.rs", "{abc,main}.rs", "*", "*/**"]:
            yield [], [dict(id="folder", watchers=[watcher(pattern, base)])]
    first = dict(id="old", watchers=[watcher("**/*.rs", kind=1)])
    for kind in [None, 0, 1, 2, 3, 4, 5, 6, 7, 8, 255, -1, 1.0, "2", True]:
        second = dict(id="old", watchers=[watcher("**/*.txt", kind=kind), watcher("/other/**")])
        yield [], [first, second]
    for item in [{}, dict(globPattern=None), dict(globPattern=3), watcher("**", "not-a-uri"),
                 watcher("**", {"uri": "file:///src"}), watcher("**", {"uri": "file:///src", "name": ""}),
                 dict(globPattern={"baseUri": "file:///src"})]:
        yield [], [first, dict(id="old", watchers=[item, watcher("**/*.txt")])]
    for name in ["", "a\0b", "one\ntwo", "x" * 256, "x" * 257, "λ" * 200, "a" * 4097]:
        second = dict(id=name, watchers=[watcher("/other/**"), watcher("*.rs", "file:///src", 4)])
        third = dict(id=name + "x", watchers=[watcher("**/*.txt", kind=3)])
        for last in [[], [dict(id=name)], [dict(id="old")], [dict(id=name + "x")],
                     [dict(id=name, watchers=[])], [dict(id=name, watchers=[watcher("**/π.rs")])]]:
            yield [], [first, second, third, *last]

    for value in [None, False, 2, {}, [], ["a"], [None], [False], [True], [{}],
                  [["**/*.txt"]], [["**/*.txt", 4]], [["*.rs", 3, 5]],
                  [dict(globPattern=["file:///src", "*.txt"])],
                  [watcher("*.txt", ["file:///src", "name"])],
                  [watcher("*.txt", {"uri": 123, "name": "folder"})],
                  [watcher("*.txt", {"uri": "file:///src", "name": None})],
                  [watcher("*.txt", {"uri": "file:///src", "name": 9})],
                  [watcher("*.txt", "#no-scheme")], [watcher("*.txt", "")],
                  [watcher("*.txt", ""), watcher("*.rs", "file:///src")]]:
        yield [], [first, dict(id="old", watchers=value)]
    rng = random.Random(59004)
    ids = ["first", "a", "", "a\0b", "B" * 280, "final"]
    bases = [None, "file:///src", "file:///src/", "file:///src/bin/.", "file:///other", "file:///",
             "https://example.test/other", {"uri": "file:///src", "name": "shared"}]
    for _ in range(225):
        commands = []
        for _ in range(rng.randrange(2, 14)):
            name = rng.choice(ids)
            if rng.randrange(5) == 0:
                commands.append(dict(id=name))
            else:
                items = [watcher(rng.choice(PATTERNS), rng.choice(bases), rng.randrange(8))
                         for _ in range(rng.randrange(5))]
                commands.append(dict(id=name, watchers=items))
        yield [], commands


def cache_changes():
    # Warm the combined matcher before changing an earlier registration.
    # Retain later entries with different kinds, relative bases and ID lengths.
    first = dict(id="initial", watchers=[watcher("**/*.rs"), watcher("**/*.txt", kind=4)])
    second = dict(id="", watchers=[watcher("*.toml", "file:///src/bin/"), watcher("**/*.{lua,rs}", kind=2)])
    third = dict(id="long" * 123, watchers=[watcher("a.rs", "file:///src/./", 4)])
    rows = [first, second, third]
    for old in (first, second, third):
        for replacement in [dict(id=old["id"]), dict(id=old["id"], watchers=[]),
                            dict(id=old["id"], watchers=[watcher("**/*.[t]xt", kind=3)]),
                            dict(id=old["id"], watchers=[watcher("**", kind=8)])]:
            yield [], [*rows, replacement]
    rng = random.Random(3053)
    roots = [None, "file:///", "file:///src/", "file:///src//././bin/.", "file:///./src//",
             "file:///src/../other", "file:///src///π", "file:///.//src/%2e/bin/"]
    parts = ["a", "bin", "foo", "src", "/**/", "**/", "*", "*/", "main", "?", "[a-m]", "[!ab]", "b",
             "{π,ä,📁}", "{,a,bin}", "{{foo,bar},bin}", "{*,**}", ".{rs,txt}", ".rs", "/", "?.rs", "{a,**/b}"]
    for i in range(1200):
        pattern = "".join(rng.choices(parts, k=rng.randrange(2, 7)))
        base = rng.choice(roots)
        reg = dict(id="test", watchers=[watcher(pattern, base, 1 + i % 7)])
        yield [], [first, reg, dict(id=first["id"])]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_services")
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--helix", type=Path, default=ROOT.parent / "helix")
    args = parser.parse_args()
    cases = [dict(filters=f, events=e, paths=PATHS) for f, e in [*operations(), *watching(), *cache_changes()]]
    data = b"".join(json.dumps(row, ensure_ascii=False, separators=(",", ":")).encode() + b"\n" for row in cases)
    got = subprocess.check_output([args.binary, "--allow-files", "/", "--allow-env", "*", "--",
                                   "--file-interest"], input=data, timeout=60)
    assert len(got.splitlines()) == len(cases)
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = adapter(args.helix, args.reference_dir.resolve(), Path(work))
            expected = subprocess.check_output([exe], input=data, timeout=120)
        errors = [(i, a, b) for i, (a, b) in enumerate(zip(expected.splitlines(), got.splitlines(), strict=True))
                  if a != b]
        for i, a, b in errors[:5]:
            print(i, repr((cases[i]["events"] or cases[i]["filters"]))[:180])
            print([(name, a[j:j+5], b[j:j+5]) for j, name in zip(range(0, len(a), 5), PATHS)
                   if a[j:j+5] != b[j:j+5]][:3])
        assert not errors, f"{len(errors)} of {len(cases)} registration groups differ"
    digest = hashlib.sha256(data + got).hexdigest()
    assert digest == "4d570da5ec70d62333f133c58bf0c7e67c433379375f890852a321ce2ef95429", f"Registration digest {digest}. Verify with --reference-dir."
    print(f"{len(cases)} filter and watcher groups matched on {len(PATHS)} paths")


if __name__ == "__main__":
    main()
