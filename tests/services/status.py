"""Verify the Changed files provider against the pinned Rust checkout.

Run as part of services/integration.py or add --reference-dir to compare
each fixture with the Rust provider through its public API.
"""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from review import Repo

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()
REFERENCE = r"""
use helix_event::TaskController;
use helix_vcs::DiffProviderRegistry;

fn main() {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let mut tasks = TaskController::new();
    let root = std::env::current_dir().unwrap();
    let relative = move |p: &std::path::Path| {
        p.strip_prefix(&root).unwrap().to_string_lossy().to_string()
    };
    rt.block_on(DiffProviderRegistry::default().for_each_changed_file(
        std::env::current_dir().unwrap(), || false, tasks.restart(),
        move |result| {
            let item = result.unwrap();
            let x = item.staged.as_ref().map(|k| k.label()).unwrap_or("");
            let y = item.unstaged.as_ref().map(|k| k.label()).unwrap_or("");
            let paths = item.staged.iter().chain(&item.unstaged)
                .filter_map(|k| k.renamed_from()).chain(std::iter::once(item.path()))
                .map(&relative).collect::<Vec<_>>().join(" -> ");
            println!("{x}\t{y}\t{paths}");
            true
        }
    ));
}
"""


def compile_reference(root, deps):
    path = root / "status.rs"
    path.write_text(REFERENCE)
    cmd = [os.environ.get("RUSTC", "rustc"), "--edition=2021", str(path),
           "-L", f"dependency={deps}", "-o", str(root / "status")]
    for crate in ("helix_vcs", "helix_event", "tokio"):
        # Cargo's host-side Tokio build can have fewer features.
        lib = max(deps.glob(f"lib{crate}-*.rlib"), key=lambda p: p.stat().st_size)
        cmd.extend(["--extern", f"{crate}={lib}"])
    subprocess.run(cmd, check=True)
    return root / "status"


def check(reference_dir=None):
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        root = Path(directory)
        reference = compile_reference(root, reference_dir) if reference_dir else None
        checked = 0

        def create(files):
            repo = Repo(tempfile.mkdtemp(dir=root), None, None)
            repo.init(files)
            return repo

        def compare(repo, title, expected):
            nonlocal checked
            command = [str(SERVICES), "--allow-files", "/", "--allow-env", "*", "--", "--status"]
            result = repo.invoke(command, [str(repo.root)])
            assert result.returncode == 0, (title, result.stderr)
            assert result.stdout == expected.encode(), (title, result.stdout, expected)
            if reference:
                rust = repo.invoke([str(reference)], [])
                assert rust.returncode == 0, (title, rust.stderr)
                assert rust.stdout == result.stdout, (title, rust.stdout, result.stdout)
            checked += 1

        # Compare components, then compare the staged-only paths separately.
        repo = create({"a/dir": "file", "a-z": "file"})
        for path in ["a-z", "a/dir", "b/dir", "b-z"]:
            repo.write(path, "updated")
        repo.git("add", "b", "b-z")
        compare(repo, "path order", "\tmodified\ta/dir\n\tmodified\ta-z\nadded\t\tb/dir\nadded\t\tb-z\n")

        split = "\tdeleted\ta\n\tuntracked\tc\n"
        renamed = "\trenamed\ta -> c\n"
        for name, content in [("a", b"\x00ABC"), ("a\tb", b"tabs"), ("a\nb", b"LF"),
                              ("a\rb", b"CR"), ("a 日本語", b"Unicode")]:
            repo = create({name: content})
            (repo.root / name).rename(repo.root / "c")
            compare(repo, f"exact {name!r}", f"\trenamed\t{name} -> c\n")

        repo = create({"a": ""})
        (repo.root / "a").rename(repo.root / "c")
        compare(repo, "empty worktree move", split)
        repo.git("add", ".")
        compare(repo, "empty staged move", "deleted\t\ta\nadded\t\tc\n")

        repo = create({"a": "original"})
        repo.write("a", "new content")
        repo.git("add", "a")
        (repo.root / "a").rename(repo.root / "c")
        repo.git("add", "-N", "c")
        compare(repo, "intent to add", "modified" + split)

        repo = create({"a": "target", "target": "data"})
        (repo.root / "a").unlink()
        (repo.root / "c").symlink_to("target")
        compare(repo, "blob to symlink", split)
        repo.git("add", ".")
        repo.git("commit", "-m", "symlink")
        (repo.root / "c").rename(repo.root / "d")
        compare(repo, "symlink move", "\trenamed\tc -> d\n")
        (repo.root / "d").unlink()
        repo.write("d", "target")
        compare(repo, "symlink to blob", "\tdeleted\tc\n\tuntracked\td\n")

        # Competing runs of the same line can change which bytes count as shared.
        for before, after, standard, histogram in [
            (b"b\na\na\n\n", b"a\na\nb\nb\n", renamed, split),
            (b"c\n\ny\nc\na\n\nc\n", b"a\nc\n\n\nc\nc\na\ny\n", split, renamed),
        ]:
            repo = create({"a": before})
            (repo.root / "a").unlink()
            repo.write("c", after)
            for algorithm in ("myers", "minimal", "default", "histogram", "HIstoGRAM", "patience"):
                repo.git("config", "diff.algorithm", algorithm)
                expected = standard if algorithm in ("myers", "minimal", "default") else histogram
                compare(repo, f"{algorithm} {before!r}", expected)

        for mode, attr, wanted in [
            ("false", "", split), ("true", "", renamed), ("input", "", renamed),
            ("true", "-text", split), ("false", "text", renamed), ("false", "text eol=lf", renamed),
            ("false", "text=auto", renamed),
        ]:
            repo = create({"a": "one\ntwo\n", ".gitattributes": f"c {attr}\n"})
            repo.git("config", "core.autocrlf", mode)
            (repo.root / "a").unlink()
            repo.write("c", "one\r\ntwo\r\n")
            compare(repo, f"autocrlf={mode} attr={attr!r}", wanted)

        for kind in ("UU", "DU", "UD", "AA"):
            repo = create({"b": "base"} if kind == "AA" else {"a": "base", "b": "base"})
            for branch, side in [("other", 1), ("main", 0)]:
                if side:
                    repo.git("switch", "-c", branch)
                else:
                    repo.git("switch", branch)
                if kind[side] == "D":
                    repo.git("rm", "a")
                else:
                    repo.write("a", branch)
                repo.git("add", ".")
                repo.git("commit", "-m", branch)
            merge = repo.invoke(["git"], ["merge", "other"])
            assert merge.returncode == 1, merge.stderr
            compare(repo, kind, "\tuntracked\ta\n" if kind == "DU" else "\tconflict\ta\n")
            (repo.root / "a").unlink()
            compare(repo, kind + " missing", "\tconflict\ta\n")

        # Local-only clone, with different logical and checkout names.
        repo = create({"a": "parent"})
        source = create({"b": "child"})
        path = "nested/child repo"
        repo.git("-c", "protocol.file.allow=always", "submodule", "add",
                 "--name", "sample", str(source.root), path)
        compare(repo, "new gitlink", f"added\t\t.gitmodules\nadded\t\t{path}\n")
        repo.git("commit", "-m", "child")
        child = Repo(repo.root / path, None, None)
        child.write("untracked", "more")
        for stage in ("untracked", "modified", "ahead", "staged"):
            if stage == "modified":
                child.write("b", "changes")
            if stage == "ahead":
                child.git("add", ".")
                child.git("-c", "user.name=Tests", "-c", "user.email=hx@example.invalid",
                          "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                          "commit", "-m", "updated")
            if stage == "staged":
                repo.git("add", path)
                child.write("b", "further changes")
            for ignore in ("none", "all", "dirty", "untracked"):
                repo.git("config", "submodule.sample.ignore", ignore)
                dirty = ignore == "none" or (ignore == "untracked" and stage != "untracked")
                if stage == "ahead":
                    dirty = ignore != "all"
                x = "modified" if stage == "staged" else ""
                y = "modified" if dirty else ""
                compare(repo, f"submodule {stage} ignore={ignore}", f"{x}\t{y}\t{path}\n" if x or y else "")
        print(f"Git status checks passed ({checked} cases)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path)
    check(parser.parse_args().reference_dir)
