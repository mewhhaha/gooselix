"""Compare language server roots and marker decisions with helix_lsp."""

import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use helix_core::syntax::config::RootMarkers;
use helix_lsp::find_lsp_workspace;
use std::io::{self, BufRead, Write};
use std::path::PathBuf;
fn main() -> io::Result<()> {
    let mut out = io::BufWriter::new(io::stdout());
    for line in io::stdin().lock().lines() {
        let (cwd, file, markers, roots): (PathBuf, PathBuf, RootMarkers, Vec<PathBuf>) =
            serde_json::from_str(&line?).unwrap();
        let (workspace, is_cwd) = helix_loader::find_workspace_in(cwd);
        let dir = file.parent().unwrap().to_str().unwrap();
        let result = find_lsp_workspace(dir, &markers, &roots, &workspace, is_cwd);
        let path = result.as_ref().unwrap_or(&workspace);
        let matched = path.read_dir()?.flatten().any(|e| markers.is_match(e.file_name()));
        serde_json::to_writer(&mut out,&(path,result.is_some(),matched))?;
        out.write_all(b"\n")?;
    }
    out.flush()
}
"""


def cases(base):
    for region in ("main", "loose"):
        root = base / region
        for directory in ("lib/src", "lib/nested/src", "lib/sub/last", "lib2/src",
                          "common", "empty", "roots/child", "outside"):
            (root / directory).mkdir(parents=True)
        for file in ("top.cfg", "lib/pkg.cfg", "lib/sub/pkg.cfg", "lib/sub/last/go.mod",
                     "lib/src/a\nb", "lib/src/README", "lib/nested/.jj", "lib/nested/src/marker",
                     "lib2/x.toml", "lib2/src/a.json", "common/.hg", "empty/thing", "roots/child/file",
                     "lib/é", "lib/文", "lib/child.txt", "common/README"):
            (root / file).touch()
        (root / "empty/broken").symlink_to("missing")
        (root / "lib/.ignored").mkdir()
        (root / "empty" / os.fsdecode(b"bad-\xff")).touch()
        if region == "main":
            (root / ".git").mkdir()
        (root / "outside/.svn").mkdir()
    markers = ([], ["*.cfg"], ["pkg.cfg", "go.mod"], ["top.cfg"], ["*.toml", "*.json"], ["a*b"],
               ["a?b"], ["a\nb"], ["*b"], ["a"], ["b"], ["**/README"], ["{README,top.cfg}"],
               ["child/file"], ["broken"], ["bad-?"], ["??"], ["[a-z]??"], ["*.txt"], [".ignored"],
               [".git", ".jj", ".svn"], ["."], [".."], ["marker"], ["*"], ["no-such-marker"])
    manual = ([], ["lib"], ["lib/sub"], ["lib", "lib/sub"], ["lib2", "lib/nested"],
              ["./lib/sub/.."], ["common/../roots"], ["."], ["absent"], ["lib/src", "lib"], [""], ["lib/not-created"], ["lib/not-created", "lib"])
    files = ("first", "lib/src/a.rs", "lib/nested/src/n.rs", "lib/sub/last/g.go", "lib2/src/j",
             "roots/child/h", "empty/q", "common/p", "outside/f", "lib/not-created/untitled")
    for region in ("main", "loose"):
        root = base / region
        for file, patterns, dirs in itertools.product(files, markers, manual):
            yield root, root / file, patterns, dirs
        for cwd, file, patterns in itertools.product(("lib/src", "lib/nested", "empty"), files, markers):
            yield root / cwd, root / file, patterns, ["lib"]
        for file, patterns in itertools.product(files, markers):
            yield root, base / ("loose" if region == "main" else "main") / file, patterns, []
        for patterns in markers:
            yield root, root / "lib/sub/last/file", patterns, [str(root / "lib/sub")]
            yield root, root / "lib/src/../sub///last/file", patterns, ["lib/sub"]
            yield root, root / "lib/src/../../lib2/../common/q", patterns, ["lib/src"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_language_config")
    parser.add_argument("--reference-dir", type=Path, help="directory with compiled Helix libraries")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        base = Path(work)
        inputs = list(cases(base))
        data = b"".join((json.dumps(x, default=str) + "\n").encode() for x in inputs)

        def run(command):
            result = subprocess.check_output(command, input=data, timeout=90, cwd=base)
            rows = [json.loads(row) for row in result.splitlines()]
            assert len(rows) == len(inputs)
            return rows

        actual = run([args.binary.absolute(), "--allow-files", "/", "--allow-env", "*", "--", "--workspaces"])
        if args.reference_dir:
            from core_reference import compile_adapter

            rust = compile_adapter(args.reference_dir.resolve(), base, "roots", REFERENCE,
                                   ["helix_core", "helix_loader", "helix_lsp", "serde_json"])
            expected = run([rust])
            if actual != expected:
                differences = [(list(map(str, case)), a, b) for case, a, b in zip(inputs, actual, expected) if a != b]
                raise AssertionError((len(differences), differences[:3]))
        records = [[os.path.relpath(path, base), named, matched] for path, named, matched in actual]
        digest = hashlib.sha256(json.dumps(records, separators=(",", ":")).encode()).hexdigest()
        assert digest == "46176fe9274e45ebaa56dcc2c15b9698004c9a6b004015ad805702d63e420ad2", digest
        print(f"{len(inputs)} language server root paths, URI decisions and marker checks passed")


if __name__ == "__main__":
    main()
