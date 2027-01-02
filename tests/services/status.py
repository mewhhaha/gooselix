"""Verify the Changed files provider against the pinned Rust checkout.

Run as part of services/integration.py or add --reference-dir to compare
each fixture with the Rust provider through its public API.
"""

import argparse
import hashlib
import os
from pathlib import Path
import random
import subprocess
import tempfile

from review import Repo

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()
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
            let item = match result {
                Ok(item) => item,
                Err(err) => { eprintln!("{err}"); return true; }
            };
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


def move_cases():
    common = [b"a", b"b", b"left\n", b"a\nb\n", b"\na\nb\n", b"abcdef\n", b"a\nzzzzz", b"\n\n\n",
              b"a\n\n", b"a\r\nb\r\n", b"a\nb\r\n", b"a\n\nb", b"\x00a\nabc\n", b"foo\nbar\n",
              b"c" * 140 + b"\nz\n"]
    for raw in common:
        for new in [raw, raw + b"\n", raw.rstrip() + b"c", b"\n" + raw, b"x\n" + raw, raw.rstrip(),
                    raw.replace(b"\n", b"\r\n"), raw.replace(b"b", b"c")]:
            yield raw, new
    rng = random.Random(53869)
    words = [b"\n", b"x\n", b"a\n", b"b\n", b"a\n", b"\n", b"a\n", b"y\n", b"abcdefghij\n",
             "こんにちは\n".encode(), b"   \r\n", b"b\n", b"c\n", b"abc\x00def\n"]
    for i in range(216):
        options = words if i % 7 == 0 else words[:-1]
        old = rng.choices(options, k=rng.randint(1, 16))
        new = old.copy()
        for _ in range(rng.randrange(1, len(old) + 1)):
            at = rng.randrange(0, len(new))
            new[at:at + rng.randint(0, 2)] = rng.choices(options, k=rng.randint(0, 2))
            if not new:
                new = [b"a\n"]
        if rng.randrange(3) == 0:
            rng.shuffle(new)
        yield b"".join(old), b"".join(new)


def competing_moves():
    rng = random.Random(4792)
    for i in range(165):
        pattern = i % 5

        def names(group):
            count = rng.randint(1, 8)
            if pattern == 3:
                return [f"{group}/dir/{n}" if n % 2 == 0 else f"{group}-{n}" for n in range(count)]
            return [f"{group}{n}" for n in range(count)]

        def text():
            if pattern == 1:
                return "shared\n" + rng.choice(["foo", "bar", "baz"]) + "\n"
            if pattern == 2:
                return "shared\n" + rng.choice(["foo", "bar", "baz", str(rng.randrange(2000))]) + "\n"
            if pattern == 3:
                return rng.choice(["zip\n", "zap\n", ""])
            if pattern == 4:
                return rng.choice(["zip\n", "zap\n", "foo\n", "bar\n", "bar\nx\n", "foo\ny\n"])
            return f"shared\n{rng.randrange(2000)}\n"

        yield {n: text() for n in names("a")}, {n: text() for n in names("b")}


NO_PROVIDER = "no diff provider returns success"
IO_ERROR = "IO error while writing blob or reading file metadata or changing filetype"
OLD = (1600000000000000000,) * 2


def embed(repo, name, files):
    """Record a repository inside of another one, without a declaration."""
    directory = repo.root / name
    directory.mkdir(parents=True)
    child = Repo(directory, None, None)
    child.init(files)
    repo.git("add", "--no-warn-embedded-repo", name)
    return child


def check_orphans(create, compare, root):
    """Issue 1: files in a gitlink that is an ordinary directory now."""
    for name in ("b", "dir/nested repo"):
        for phase in ("added", "committed", "changed"):
            repo = create({"a": "original", ".gitignore": "*.log\n"})
            child = embed(repo, name, {"c": "child"})
            if phase != "added":
                repo.git("commit", "-qm", "link")
            if phase == "changed":
                child.write("c", "next")
                child.git("commit", "-qam", "next")
                repo.git("add", name)
            staged = {"added": f"added\t\t{name}\n", "committed": "", "changed": f"modified\t\t{name}\n"}[phase]
            title = f"orphan {name} {phase}"
            compare(repo, title + " repository", staged)
            child.write("new", "file")
            compare(repo, title + " untracked in repository", staged)
            (child.root / ".git").rename(Path(tempfile.mkdtemp(dir=root)) / "git")
            (child.root / "c").unlink()
            rows = f"\tuntracked\t{name}/new\n"
            compare(repo, title + " directory", rows + staged)
            child.write("new.log", "ignored by the parent")
            child.write(".gitignore", "hidden\n")
            child.write("hidden", "ignored here")
            child.write("deep/:(literal)*", "odd name")
            rows = f"\tuntracked\t{name}/.gitignore\n\tuntracked\t{name}/deep/:(literal)*\n" + rows
            compare(repo, title + " rules", rows + staged)
            repo.write(".gitignore", f"{name}/\n")
            compare(repo, title + " ignored", "\tmodified\t.gitignore\n" + staged)


def check_declarations(create, compare):
    """Issue 2: invalid syntax is not a missing declaration."""
    broken = ["# hi\n[submodule oops\n!!!!\n", "[submodule \"lib\"]\n\tpath\n=\n", "[submodule \"lib\"\n",
              "[submodule \"lib\"]\n\tpath = \"lib\n", "[submodule \"lib\"]\n\tpath = \\x\n"]
    declaration = "[submodule \"lib\"]\n\tpath = lib\n"
    changed, clean = "\tmodified\tlib\n", ""
    valid = [("missing", None, clean), ("empty", "", clean), ("no section", "path = lib\n", clean), ("comment", "# lib\n; lib\n", clean),
             ("no path", "[submodule \"lib\"]\n\turl = x\n", clean), ("implicit path", "[submodule \"lib\"]\n\tpath\n", clean),
             ("other section", "[module \"lib\"]\n\tpath = lib\n", clean), ("declared", declaration, changed),
             ("same line", "[submodule \"lib\"]path=lib;x", changed), ("dotted", "[submodule.lib]\npath = lib\n", changed),
             ("continued", "[SubModule \"lib\"]\n PATH = l\\\nib # x\n", changed),
             ("quoted", "\ufeff[submodule \"l\\ib\"]\r\n\tpath = \"li\"b\r\n", changed),
             ("empty ignore", declaration + "\tignore =\n", None), ("invalid ignore", declaration + "\tignore = some\n", None),
             ("valid ignore", declaration + "\tignore = all\n", clean)]
    for origin in ("worktree", "index", "HEAD"):
        def declare(text):
            repo = create({"a": "original", "b": "removed"})
            child = embed(repo, "lib", {"c": "child"})
            if text is not None:
                repo.write(".gitmodules", text)
                repo.git("add", ".gitmodules")
            repo.git("commit", "-qm", "link")
            child.write("c", "dirty")
            repo.write("a", "staged")
            repo.git("add", "a")
            (repo.root / "b").unlink()
            rows = ""
            if text is not None and origin == "index":
                (repo.root / ".gitmodules").unlink()
                rows = "\tdeleted\t.gitmodules\n"
            if text is not None and origin == "HEAD":
                repo.git("rm", "-q", ".gitmodules")
                rows = "deleted\t\t.gitmodules\n"
            return repo, rows

        for i, text in enumerate(broken):
            repo, _ = declare(text)
            compare(repo, f"broken declaration {i} in {origin}", "", NO_PROVIDER)
            if origin == "worktree":
                # The rows come back with the next scan of a sound file.
                repo.write(".gitmodules", declaration)
                compare(repo, f"corrected declaration {i}",
                        f"\tmodified\t.gitmodules\n\tdeleted\tb\n{changed}modified\t\ta\n")
                (repo.root / ".gitmodules").unlink()
                compare(repo, f"broken declaration {i} behind a missing file", "", NO_PROVIDER)
                (repo.root / ".gitmodules").symlink_to("a")
                compare(repo, f"broken declaration {i} behind a link", "", NO_PROVIDER)
        for title, text, module in valid:
            repo, rows = declare(text)
            failure = "" if module is not None else "Could not determine status for submodule at 'lib'"
            first, last = (rows, "modified\t\ta\n") if rows.startswith("\t") else ("", rows + "modified\t\ta\n")
            compare(repo, f"{title} in {origin}", first + "\tdeleted\tb\n" + (module or "") + last, failure)

    # The declarations of a submodule matter for that submodule alone.
    repo = create({"a": "original"})
    child = embed(repo, "lib", {"c": "child"})
    embed(child, "nested", {"d": "grandchild"})
    child.write(".gitmodules", broken[0])
    child.git("add", ".gitmodules")
    child.git("commit", "-qm", "broken")
    repo.write(".gitmodules", declaration)
    repo.git("add", "lib", ".gitmodules")
    repo.write("a", "changed")
    compare(repo, "broken nested declaration", "\tmodified\ta\nadded\t\t.gitmodules\nadded\t\tlib\n",
            "Could not determine status for submodule at 'lib'")
    repo.git("config", "submodule.lib.ignore", "all")
    compare(repo, "ignored broken nested declaration", "\tmodified\ta\nadded\t\t.gitmodules\nadded\t\tlib\n")


def check_diff_settings(create, compare, root):
    """Issue 3: settings for the display of a diff do not hide changes."""
    settings = {"diff.renameLimit": "bad", "merge.renameLimit": "bad", "diff.renames": "bad", "status.renameLimit": "bad",
                "status.renames": "bad", "diff.algorithm": "bad", "diff.noprefix": "bad", "color.status": "bad"}

    def states():
        yield "clean", create({"a": "original"}), ""
        repo = create({"a": "original", "b": "removed\n", "old": "one\ntwo\n", "gone": "three\nfour\n"})
        repo.write("a", "staged")
        repo.git("add", "a")
        yield "staged", repo, "modified\t\ta\n"
        repo.write("a", "again")
        (repo.root / "b").unlink()
        repo.write("new", "untracked\n")
        rows = "modified\tmodified\ta\n\tdeleted\tb\n\tuntracked\tnew\n"
        yield "unstaged", repo, rows
        repo.git("mv", "old", "moved")
        yield "staged rename", repo, rows + "renamed\t\told -> moved\n"
        (repo.root / "gone").rename(repo.root / "back")
        yield "worktree rename", repo, ("modified\tmodified\ta\n\tdeleted\tb\n\trenamed\tgone -> back\n"
                                        "\tuntracked\tnew\nrenamed\t\told -> moved\n")
        repo = create({"a": "base"})
        repo.git("checkout", "-qb", "other")
        repo.write("a", "theirs")
        repo.git("commit", "-qam", "theirs")
        repo.git("checkout", "-q", "main")
        repo.write("a", "ours")
        repo.git("commit", "-qam", "ours")
        assert repo.invoke(["git"], ["merge", "other"]).returncode == 1
        yield "conflict", repo, "\tconflict\ta\n"
        repo = Repo(tempfile.mkdtemp(dir=root), None, None)
        repo.git("init", "--initial-branch=main")
        repo.write("a", "first")
        repo.git("add", "a")
        repo.write("b", "untracked")
        yield "unborn", repo, "\tuntracked\tb\nadded\t\ta\n"

    for title, repo, rows in states():
        compare(repo, title, rows)
        config = repo.root / ".git/config"
        saved = config.read_bytes()
        for key, value in settings.items():
            repo.git("config", key, value)
            before = config.read_bytes(), (repo.root / ".git/index").read_bytes(), (repo.root / "a").read_bytes()
            compare(repo, f"{title} with {key}", rows)
            assert before == (config.read_bytes(), (repo.root / ".git/index").read_bytes(), (repo.root / "a").read_bytes())
            config.write_bytes(saved)


def check_links(create, compare, root):
    """Issue 4: a symlink in place of a file, as long as the file was."""
    content = b"twelve bytes"
    for executable in (False, True):
        for staged in (False, True):
            for target in ("missing", "long file", "short file", "directory", "loop"):
                for name in ("a" * len(content), "b" * (len(content) + 1), "c"):
                    repo = create({"file": "original" if staged else content, "z": "independent"})
                    file = repo.write("file", content)
                    if executable:
                        file.chmod(0o755)
                    repo.git("add", "file")
                    if not staged:
                        repo.git("commit", "-qm", "mode", "--allow-empty")
                    repo.write("z", "staged")
                    repo.git("add", "z")
                    file.unlink()
                    file.symlink_to(name)
                    if target == "directory":
                        (repo.root / name).mkdir()
                    elif target == "loop":
                        (repo.root / name).symlink_to("file")
                    elif target != "missing":
                        repo.write(name, "long enough for a comparison" if target == "long file" else "short")
                    broken = executable and len(name) == len(content) and target != "long file"
                    first = "" if target in ("missing", "directory") or name > "file" else f"\tuntracked\t{name}\n"
                    x = "modified" if staged else ""
                    rows = f"{x}\t\tfile\n" if staged and broken else ""
                    if not broken:
                        first += f"{x}\tmodified\tfile\n"
                    compare(repo, f"link {executable} {staged} {target} {len(name)}",
                            first + rows + "modified\t\tz\n", IO_ERROR if broken else "")

    # Helix compares the start of what the link names with the old file. If
    # that is not in the worktree, the editor lists the link as modified
    # without reading its target. This shows only when Git ignores the mode.
    outside = root / "outside"
    outside.write_bytes(content + b" and more")
    for name, rows, reference in ((outside, "\tmodified\tfile\n", False), ("inside", "\tuntracked\tinside\n", True)):
        size = len(str(name))
        text = (content + b" and more" + b"." * size)[:size]
        repo = create({"file": text})
        (repo.root / "file").chmod(0o755)
        repo.git("add", "file")
        repo.git("commit", "-qm", "mode")
        repo.git("config", "core.fileMode", "false")
        (repo.root / "file").unlink()
        (repo.root / "file").symlink_to(name)
        (outside if name is outside else repo.root / name).write_bytes(text + b"tail")
        compare(repo, f"readable target {size}", rows, live=reference)


def check_folded_names(create, compare):
    """With core.ignoreCase the walk finds names in the index without case."""
    repo = create({"File": "a\n", "Dir/one": "b\n", "a/sub/x": "c\n", "A": "d\n", "n/B": "e\n", "n/b/x": "f\n"})
    for name in ("File", "Dir/one", "A", "a/sub/x", "n/B", "n/b/x"):
        (repo.root / name).unlink()
    for name in ("Dir", "a/sub", "a", "n/b"):
        (repo.root / name).rmdir()
    for name in ("file", "dir/ONE", "dir/two", "a", "n/b", "sub/.GIT/x"):
        repo.write(name, "other\n" * 3)
    deleted = ["A", "Dir/one", "File", "a/sub/x", "n/B", "n/b/x"]

    def rows(untracked):
        found = [(name, "deleted") for name in deleted] + [(name, "untracked") for name in untracked]
        return "".join(f"\t{kind}\t{name}\n" for name, kind in sorted(found))

    compare(repo, "names with case", rows(["a", "dir/ONE", "dir/two", "file", "n/b", "sub/.GIT/x"]))
    repo.git("config", "core.ignoreCase", "true")
    compare(repo, "names without case", rows(["dir/two", "n/b"]))


def check_large(create, compare):
    """The rows of a long listing arrive in several packets."""
    repo = create({"old\tname": "content\n"})
    repo.git("mv", "old\tname", "moved\nname")
    names = [f"work/{i} new file.rs" for i in range(5000)]
    for name in names:
        repo.write(name, "")
    compare(repo, "long listing", "".join(f"\tuntracked\t{name}\n" for name in sorted(names)) +
            "renamed\t\told\tname -> moved\nname\n")


def check(reference_dir=None, moves=False):
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        root = Path(directory)
        reference = compile_reference(root, reference_dir) if reference_dir else None
        checked = 0

        def create(files):
            repo = Repo(tempfile.mkdtemp(dir=root), None, None)
            repo.init(files)
            return repo

        def compare(repo, title, expected, diagnostic="", live=True):
            nonlocal checked
            command = [str(SERVICES), "--allow-files", "/", "--allow-env", "*", "--", "--status"]
            result = repo.invoke(command, [str(repo.root)])
            assert result.returncode == 0, (title, result.stderr)
            failure = (diagnostic + "\n").encode() if diagnostic else b""
            assert result.stderr == failure, (title, result.stderr, failure)
            if expected is not None:
                assert result.stdout == expected.encode(), (title, result.stdout, expected)
            if reference and live:
                rust = repo.invoke([str(reference)], [])
                assert rust.returncode == 0, (title, rust.stderr)
                assert rust.stderr == failure, (title, rust.stderr, failure)
                assert rust.stdout == result.stdout, (title, rust.stdout, result.stdout)
            checked += 1
            return result.stdout

        check_orphans(create, compare, root)
        check_declarations(create, compare)
        check_diff_settings(create, compare, root)
        check_links(create, compare, root)
        check_folded_names(create, compare)
        check_large(create, compare)

        # Compare components, then compare the staged-only paths separately.
        repo = create({"a/dir": "file", "a-z": "file"})
        for path in ["a-z", "a/dir", "b/dir", "b-z"]:
            repo.write(path, "updated")
        repo.git("add", "b", "b-z")
        compare(repo, "path order", "\tmodified\ta/dir\n\tmodified\ta-z\nadded\t\tb/dir\nadded\t\tb-z\n")

        split = "\tdeleted\ta\n\tuntracked\tc\n"
        renamed = "\trenamed\ta -> c\n"
        removed_added = "deleted\t\ta\nadded\t\tc\n"
        staged_move = "renamed\t\ta -> c\n"
        for name, content in [("a", b"\x00ABC"), ("a\tb", b"tabs"), ("a\nb", b"LF"),
                              ("a\rb", b"CR"), ("a 日本語", b"Unicode")]:
            repo = create({name: content})
            (repo.root / name).rename(repo.root / "c")
            compare(repo, f"exact {name!r}", f"\trenamed\t{name} -> c\n")

        repo = create({"a": ""})
        (repo.root / "a").rename(repo.root / "c")
        compare(repo, "empty worktree move", split)
        repo.git("add", ".")
        compare(repo, "empty staged move", removed_added)

        for before, after, expected in [
            (b"left\n", b"left\r\n", removed_added),
            (b"a\r\nb\r\n", b"a\r\nbc", staged_move),
            (b"a\r\nb\r\n", b"a\r\nc\r\n", staged_move),
            (b"one\x00two\nthree\n", b"one\x00two\nfour\n", removed_added),
        ]:
            repo = create({"a": before})
            (repo.root / "a").unlink()
            repo.write("c", after)
            repo.git("add", "-A")
            compare(repo, f"staged {before!r} to {after!r}", expected)

        # Both candidates exceed the threshold. Compare object IDs before paths.
        repo = create({"a": "same\nfoo\n", "b": "same\nbar\n"})
        (repo.root / "a").unlink()
        (repo.root / "b").unlink()
        repo.write("c", "same\nbaz\n")
        compare(repo, "two uncommitted sources", "\tdeleted\ta\n\trenamed\tb -> c\n")
        repo.git("add", "-A")
        compare(repo, "two sources", "deleted\t\ta\nrenamed\t\tb -> c\n")
        repo.write("d", "same\nz\n")
        repo.git("add", "d")
        compare(repo, "two pairs", staged_move + "renamed\t\tb -> d\n")
        (repo.root / "c").rename(repo.root / "z")
        (repo.root / "d").rename(repo.root / "y")
        compare(repo, "two chained moves", "renamed\trenamed\tb -> d -> y\nrenamed\trenamed\ta -> c -> z\n")

        repo = create({"a": "same\nfoo\n"})
        (repo.root / "a").unlink()
        repo.write("c", "same\nbaz\n")
        repo.write("d", "same\nz\n")
        compare(repo, "two untracked targets", "\tuntracked\tc\n\trenamed\ta -> d\n")
        repo.git("add", "-A")
        compare(repo, "two targets", "added\t\tc\nrenamed\t\ta -> d\n")

        repo = create({"a": "same", "b": "same", "f": "same"})
        for old, new in zip("abf", "ced"):
            (repo.root / old).rename(repo.root / new)
        repo.git("add", "-A")
        compare(repo, "duplicate blobs", staged_move + "renamed\t\tb -> d\nrenamed\t\tf -> e\n")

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
            repo.git("add", "-A")
            for algorithm in ("myers", "minimal", "default", "histogram", "HIstoGRAM", "patience"):
                repo.git("config", "diff.algorithm", algorithm)
                expected = standard if algorithm in ("myers", "minimal", "default") else histogram
                compare(repo, f"staged {algorithm} {before!r}", staged_move if expected == renamed else removed_added)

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

        for old, new, attrs, wanted in [
            ("$Id$\n", b"$Id: a b $\n", "ident", renamed),
            ("$Id$", b"$Id:x\n$", "ident", split),
            ("$Id$\n", b"$Id: test $\n", "-ident", split),
            ("$Id$\n", "$Id: abc $\r\n".encode("utf-16-le"), "ident text working-tree-encoding=UTF-16LE", renamed),
            ("$Id$\n", "\ufeff$Id: abc $\r\n".encode("utf-16-be"), "ident text working-tree-encoding=UTF-16BE", renamed),
            ("中文\n", "中文\r\n".encode("shift_jis"), "text working-tree-encoding=Shift_JIS", renamed),
            ("café\n", b"caf\xe9\n", "working-tree-encoding=windows-1252", renamed),
        ]:
            repo = create({"a": old, ".gitattributes": f"c {attrs}\n"})
            (repo.root / "a").unlink()
            repo.write("c", new)
            compare(repo, f"check-in {attrs} {new!r}", wanted)

        boolean = "Encodings must be names, like UTF-16, and cannot be booleans."
        for attr, data, check, error in [
            ("working-tree-encoding=BAD", b"hello", None, "The encoding named 'BAD' isn't available"),
            ("working-tree-encoding=", b"", None, "The encoding named '' isn't available"),
            ("working-tree-encoding", b"hello", None, boolean),
            ("-working-tree-encoding", b"hello", None, boolean),
            ("working-tree-encoding=UTF-16LE", b"h", None,
             "The input was malformed and could not be decoded as 'UTF-16LE'"),
            ("working-tree-encoding=utf-16", b"h\x00", "UTF-16LE",
             "Encoding from 'UTF-16LE' to 'UTF-8' and back is not the same"),
            ("working-tree-encoding=shift_jis", b"\x87\x90", None,
             "Encoding from 'Shift_JIS' to 'UTF-8' and back is not the same"),
            ("working-tree-encoding=sjis", b"\xff", None,
             "The input was malformed and could not be decoded as 'Shift_JIS'"),
        ]:
            for deleted in (True, False):
                repo = create({"a": "hello", "s": "base", "work": "old", ".gitattributes": f"c {attr}\n"})
                repo.write("s", "staged")
                repo.git("add", "s")
                repo.write("work", "unstaged")
                if deleted:
                    (repo.root / "a").unlink()
                if check:
                    repo.git("config", "core.checkRoundtripEncoding", check)
                repo.write("c", data)
                compare(repo, f"{attr} deleted={deleted}", "modified\t\ts\n", error)

        repo = create({"a": "hello", ".gitattributes": "c working-tree-encoding=bad\n"})
        (repo.root / "c").symlink_to("hello")
        compare(repo, "symlink bypasses check-in", "\tuntracked\tc\n")
        repo.git("config", "core.checkRoundtripEncoding", "shift_jis,UNKNOWN")
        compare(repo, "invalid check-in configuration", "", "Could not create diff-cache for similarity checks")
        (repo.root / "c").unlink()
        repo.write("a", "modified")
        compare(repo, "invalid configuration without renames", "", "Could not create diff-cache for similarity checks")
        repo.git("config", "core.checkRoundtripEncoding", "shift_jis,\tutf-16,  windows-1252")
        compare(repo, "space and comma separated encodings", "\tmodified\ta\n")

        # Porcelain may omit an entry or report it modified on conversion
        # failure. gix compares it with the index using its own decoder.
        io_error = "IO error while writing blob or reading file metadata or changing filetype"
        staged = "modified\t\ts\n"
        for name in ("c.enc", "a\tb.enc", "one\nline.enc", "d/one' 'two.enc", "q'.enc", "β.enc"):
            for label, base, data, error, changed in [
                ("UTF-16LE", b"abcde", b"XXXXX", io_error, False),
                ("BAD", b"old", b"new", io_error, False),
                ("Shift_JIS", b"xx", b"\x87\x90", io_error, False),
                ("UTF-16LE", "€€".encode(), b"\xff\xfe" + b"\xac\x20" * 2, "", False),
                ("UTF-16", b"hello!", b"h\x00i\x00z\x00", "", True),
            ]:
                repo = create({"s": "base", name: base})
                repo.write("s", "staged")
                repo.git("add", "s")
                repo.write(".git/info/attributes", f"*.enc working-tree-encoding={label}\n")
                repo.write(name, data)
                os.utime(repo.root / name, ns=(1600000000000000000,) * 2)
                working = f"\tmodified\t{name}\n" if changed else ""
                compare(repo, f"tracked {name!r} {label} {data!r}", working + staged, error)

        for name in ("c.enc", "zz.enc"):
            for action, expected in [
                ("modified", "\tmodified\tsub/j\n"),
                ("deleted", "\tdeleted\tsub/j\n"),
                ("renamed", "\trenamed\tsub/j -> new\n"),
                ("untracked", "\tuntracked\tnew\n"),
            ]:
                repo = create({"s": "base", name: b"a", "sub/j": b"old"})
                repo.write("s", "staged")
                repo.git("add", "s")
                repo.write(".git/info/attributes", "*.enc working-tree-encoding=UTF-16LE\n")
                other = repo.root / "sub/j"
                if action == "deleted":
                    other.unlink()
                elif action == "renamed":
                    other.rename(repo.root / "new")
                elif action == "untracked":
                    repo.write("new", b"new")
                else:
                    repo.write("sub/j", b"new data")
                if name < "sub/j":
                    expected = "\tuntracked\tnew\n" if action in ("renamed", "untracked") else ""
                repo.write(name, b"\xff")
                os.utime(repo.root / name, ns=(1600000000000000000,) * 2)
                compare(repo, f"partial status {name} {action}", expected + staged, io_error)

        # Executable-bit changes short-circuit Git's content check.
        # The Rust provider still reads files of equal index stat size.
        for name in ("--debug.enc", "a\tb\nc.enc", ":(exclude)*.enc"):
            for executable in (False, True):
                for label, base, data, ignore, error, changed in [
                    ("UTF-16LE", b"xyz", b"odd", False, io_error, False),
                    ("UTF-16LE", b"abcd", b"odd", False, "", True),
                    ("Shift_JIS", b"ab", b"\x87\x90", False, io_error, False),
                    ("UTF-16LE", "€€".encode(), b"\xff\xfe" + b"\xac\x20" * 2, False, "", True),
                    ("UTF-16LE", "€€".encode(), b"\xff\xfe" + b"\xac\x20" * 2, True, "", False),
                ]:
                    repo = create({name: base})
                    path = repo.root / name
                    path.chmod(0o755 if executable else 0o644)
                    os.utime(path, ns=(1600000000000000000,) * 2)
                    repo.git("--literal-pathspecs", "add", "--", name)
                    if executable:
                        repo.git("commit", "-m", "executable")
                    if ignore:
                        repo.git("config", "core.filemode", "false")
                    repo.write(".git/info/attributes", f"*.enc working-tree-encoding={label}\n")
                    path.chmod(0o644 if executable else 0o755)
                    path.write_bytes(data)
                    working = f"\tmodified\t{name}\n" if changed else ""
                    compare(repo, f"{name!r} {label} {base!r} x={executable} ignore={ignore}", working, error)

        # Git uses the platform's conversion library. Some recognized
        # labels and byte sequences are rejected by the fork's decoder.
        for rule, data in [
            ("working-tree-encoding=UTF-32BE", b"\x00\x00\x00x"),
            ("working-tree-encoding=CP437", b"new!"),
            ("working-tree-encoding=EUC-CN", b"abc"),
            ("working-tree-encoding=BIG5", b"\x80"),
            ("-working-tree-encoding", b"new"),
        ]:
            for same_size in (True, False):
                base = b"o" * (len(data) if same_size else len(data) + 1)
                repo = create({"file.enc": base, "s": "base"})
                os.utime(repo.root / "file.enc", ns=(1600000000000000000,) * 2)
                repo.write("s", "staged")
                repo.git("add", "file.enc", "s")
                repo.write(".git/info/attributes", f"*.enc {rule}\n")
                repo.write("file.enc", data)
                expected = "" if same_size else "\tmodified\tfile.enc\n"
                compare(repo, f"{rule} same_size={same_size}", expected + staged, io_error if same_size else "")

        # A regular modification, an encoded one, an untracked rename
        # target and a warning must retain their own attribute records.
        repo = create({"a": "original", "b": "unchanged", "d": "€€", "s": "base", "z": "base"})
        repo.write("s", "staged")
        repo.git("add", "s")
        repo.write(".git/info/attributes",
                   "c working-tree-encoding=UTF-16LE\nd working-tree-encoding=UTF-16LE\n"
                   "z working-tree-encoding=UTF-16LE\n")
        (repo.root / "a").unlink()
        repo.write("b", "changed!!")
        repo.write("c", "original".encode("utf-16le"))
        repo.write("d", b"\xff\xfe" + b"\xac\x20" * 2)
        repo.write("z", "zz".encode("utf-16le"))
        compare(repo, "mixed encoding checks", "\tmodified\tb\n\trenamed\ta -> c\n\tmodified\tz\n" + staged)

        # A true-valued encoding attribute makes Git abort before
        # printing porcelain. Keep staged rows and the prefix of worktree
        # changes yielded by the independent ls-files iterator.
        for enc in ("0.enc", "zz.enc"):
            for action in ("modify", "delete", "rename", "untracked"):
                name = "sub/with\tquotes' and\nlines"
                repo = create({enc: b"old", "s": "base", name: "original"})
                repo.write("s", "staged")
                repo.git("add", "s")
                repo.write(".git/info/attributes", "*.enc working-tree-encoding\n")
                repo.write(enc, b"err")
                os.utime(repo.root / enc, ns=(1600000000000000000,) * 2)
                if action == "modify":
                    repo.write(name, "new")
                    working = f"\tmodified\t{name}\n" if name < enc else ""
                elif action == "delete":
                    (repo.root / name).unlink()
                    working = f"\tdeleted\t{name}\n" if name < enc else ""
                elif action == "rename":
                    (repo.root / name).rename(repo.root / "new")
                    working = f"\trenamed\t{name} -> new\n" if name < enc else "\tuntracked\tnew\n"
                else:
                    repo.write("new", "contents")
                    working = "\tuntracked\tnew\n"
                compare(repo, f"aborted status {enc} {action}", working + staged, io_error)

        for action in ("add", "rename", "remove", "modify", "type"):
            repo = create({"z.enc": "old", "old": "original"})
            if action == "add":
                repo.write("new", "new")
                repo.git("add", "new")
                expected = "added\t\tnew\n"
            elif action == "rename":
                repo.git("mv", "old", "new")
                repo.write("new", "edited after rename")
                expected = "renamed\tmodified\told -> new\n"
            elif action == "remove":
                repo.git("rm", "old")
                expected = "deleted\t\told\n"
            elif action == "modify":
                repo.write("old", "staged")
                repo.git("add", "old")
                (repo.root / "old").unlink()
                expected = "modified\tdeleted\told\n"
            else:
                (repo.root / "old").unlink()
                (repo.root / "old").symlink_to("destination")
                repo.git("add", "old")
                expected = "modified\t\told\n"
            repo.write(".git/info/attributes", "*.enc working-tree-encoding\n")
            repo.write("z.enc", b"err")
            os.utime(repo.root / "z.enc", ns=(1600000000000000000,) * 2)
            compare(repo, f"aborted status, staged {action}", expected, io_error)

        for driver in ("clean", "process"):
            repo = create({"a": "original", ".gitattributes": "a filter=example\n"})
            repo.git("config", "filter.example." + driver, "touch .git/ran-driver\ncat")
            repo.git("config", "filter.example.required", "true")
            repo.write("a", "modified")
            compare(repo, f"disabled {driver} driver", "\tmodified\ta\n")
            assert not (repo.root / ".git/ran-driver").exists()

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
            for state in ("present", "missing"):
                if state == "missing":
                    (repo.root / "a").unlink()
                left = kind == "DU" and state == "present"
                expected = "\tuntracked\ta\n" if left else "\tconflict\ta\n"
                compare(repo, f"{kind} {state}", expected)
                repo.git("config", "diff.ignoreSubmodules", "invalid")
                compare(repo, f"raw {kind} {state}", expected)
                repo.git("config", "--unset", "diff.ignoreSubmodules")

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

        # Reuse the logical name and the relative path at both levels.
        # The outer ignore setting applies to the immediate checkout.
        # Its nested gitlink can itself have an independent policy.
        def add_module(parent, source):
            parent.git("-c", "protocol.file.allow=always", "submodule", "add",
                       "--name", "sample", str(source.root), path)
            parent.git("commit", "-m", "add nested checkout")
            checkout = Repo(parent.root / path, None, None)
            for name, value in (("user.name", "Tests"), ("user.email", "test@example.invalid"),
                                ("maintenance.auto", "false"), ("core.hooksPath", "/dev/null")):
                checkout.git("config", name, value)
            return checkout

        repo = create({"a": "parent"})
        child = add_module(repo, create({"b": "child"}))
        leaf = add_module(child, create({"c": "leaf"}))
        repo.git("add", path)
        repo.git("commit", "-m", "record child commit")
        policies = ("none", "all", "dirty", "untracked")
        for stage in ("clean", "untracked", "modified", "index", "ahead", "staged", "missing"):
            if stage == "untracked":
                leaf.write("new", "untracked")
            if stage == "modified":
                leaf.write("c", "modified")
            if stage == "index":
                leaf.git("add", ".")
            if stage == "ahead":
                leaf.git("commit", "-m", "updated")
            if stage == "staged":
                child.git("add", path)
                leaf.write("c", "more")
            if stage == "missing":
                child.git("reset", "-q", "HEAD", "--", path)
                leaf.root.rename(root / "removed")
            for outer in policies:
                repo.git("config", "submodule.sample.ignore", outer)
                for inner in policies:
                    child.git("config", "submodule.sample.ignore", inner)
                    dirty = stage in ("staged", "missing") or (
                        (stage == "untracked" and inner == "none") or
                        (stage in ("modified", "index") and inner in ("none", "untracked")) or
                        (stage == "ahead" and inner != "all")
                    )
                    show = dirty and outer in ("none", "untracked")
                    compare(repo, f"nested {stage} {outer} {inner}", f"\tmodified\t{path}\n" if show else "")

        # The second branch must still be inspected when the first is
        # dirty. Siblings can reuse a child's name and relative path.
        repo.git("config", "submodule.sample.ignore", "none")
        repo.git("-c", "protocol.file.allow=always", "submodule", "add",
                 "--name", "second", str(create({"b": "top"}).root), "other")
        other = Repo(repo.root / "other", None, None)
        other.git("config", "user.name", "Tests")
        other.git("config", "user.email", "test@example.invalid")
        other.git("config", "maintenance.auto", "false")
        other_leaf = add_module(other, create({"d": "file", ".gitattributes": "d filter=local\n"}))
        deep = add_module(other_leaf, create({"e": "leaf"}))
        other.git("commit", "-am", "record leaf")
        repo.git("commit", "-am", "second branch")
        first = f"\tmodified\t{path}\n"
        both = first + "\tmodified\tother\n"
        compare(repo, "clean second branch", first)
        deep.write("new", "untracked")
        compare(repo, "two dirty branches", both)
        other_leaf.git("config", "submodule.sample.ignore", "untracked")
        compare(repo, "ignore deepest change", first)
        deep.write("e", "more")
        compare(repo, "dirty third level", both)
        other_leaf.write("d", "dirty")
        other_leaf.git("config", "filter.local.clean", "touch ran-driver && cat")
        # A child repository can have its own external filter. Check the
        # editor directly here, since the Rust library runs that filter.
        command = [str(SERVICES), "--allow-files", "/", "--allow-env", "*", "--", "--status"]
        result = repo.invoke(command, [str(repo.root)])
        assert result.returncode == 0 and result.stdout == both.encode(), result
        for directory in (repo.root, other.root, other_leaf.root):
            assert not (directory / "ran-driver").exists()

        # Replacing a regular file or symlink by an embedded repository
        # removes that file from the worktree. A file in place of a
        # gitlink appears as untracked. A staged change survives either.
        for original in ("file", "executable", "link", "repository"):
            for phase in ("added", "normal", "modified"):
                repo = create({"a": "baseline"})
                name = "embedded repo"
                entry = repo.root / name
                if original == "repository":
                    entry.mkdir()
                    sub = Repo(entry, None, None)
                    sub.init({"b": "before"})
                elif original == "link":
                    entry.symlink_to("before")
                else:
                    repo.write(name, "before")
                    if original == "executable":
                        entry.chmod(0o755)
                repo.git("add", name)
                if phase != "added":
                    repo.git("commit", "-m", "record")
                if phase == "modified":
                    if original == "repository":
                        sub.write("b", "after")
                        sub.git("commit", "-am", "change")
                    elif original == "link":
                        entry.unlink()
                        entry.symlink_to("after")
                    else:
                        repo.write(name, "after")
                    repo.git("add", name)
                x = "" if phase == "normal" else phase
                if original == "repository":
                    entry.rename(root / ("saved-" + phase))
                    for kind in ("file", "executable", "link", "linked directory"):
                        if kind.startswith("link"):
                            entry.symlink_to("target" if kind == "link" else ".")
                        else:
                            repo.write(name, "now a file")
                            if kind == "executable":
                                entry.chmod(0o755)
                        compare(repo, f"{phase} gitlink to {kind}", f"{x}\tuntracked\t{name}\n")
                        entry.unlink()
                else:
                    entry.unlink()
                    entry.mkdir()
                    Repo(entry, None, None).init({"b": "child"})
                    compare(repo, f"{phase} {original} to gitlink", f"{x}\tdeleted\t{name}\n")
                    if phase == "normal":
                        repo.git("rm", "-f", "--cached", name)
                        compare(repo, f"untracked repository over {original}", f"deleted\tuntracked\t{name}\n")

        # A repository-wide policy overrides even a conflicting or
        # malformed setting for a single submodule. Exercise both orders.
        repo = create({"a": "original"})
        module = add_module(repo, create({"b": "before"}))
        for stage in ("clean", "untracked", "modified", "ahead", "staged", "missing", "file"):
            if stage == "untracked":
                module.write("new", "untracked")
            if stage == "modified":
                module.write("b", "after")
            if stage == "ahead":
                module.git("commit", "-am", "change")
            if stage == "staged":
                repo.git("add", path)
                module.write("b", "again")
            if stage == "missing":
                module.root.rename(root / "removed-other")
            if stage == "file":
                repo.write(path, "replacement")
            for outer in policies:
                if outer in ("all", "untracked"):
                    repo.invoke(["git"], ["config", "--unset", "submodule.sample.ignore"])
                repo.git("config", "diff.ignoreSubmodules", outer)
                for local in (*policies, "bad"):
                    repo.git("config", "submodule.sample.ignore", local)
                    x = "modified" if stage in ("staged", "missing", "file") else ""
                    y = ""
                    if stage == "missing":
                        y = "deleted"
                    elif stage == "file":
                        y = "untracked"
                    elif ((stage == "untracked" and outer == "none") or
                          (stage == "ahead" and outer != "all") or
                          (stage in ("modified", "staged") and outer in ("none", "untracked"))):
                        y = "modified"
                    compare(repo, f"global policy {stage} {outer} {local}", f"{x}\t{y}\t{path}\n" if x or y else "")
                repo.git("config", "--unset", "submodule.sample.ignore")
                repo.git("config", "--unset", "diff.ignoreSubmodules")
                repo.git("config", "submodule.sample.ignore", "none")

        # An invalid module policy is reported against the checkout
        # while independent staged and untracked paths stay available.
        repo = create({"a": "original"})
        module = add_module(repo, create({"b": "before"}))
        message = f"Could not determine status for submodule at '{path}'"
        repo.write("a", "new")
        repo.write("extra", "untracked")
        for stage in ("clean", "dirty", "ahead", "staged"):
            if stage == "dirty":
                module.write("b", "changed")
            if stage == "ahead":
                module.git("commit", "-am", "change")
            if stage == "staged":
                repo.git("add", path)
            expected = "\tmodified\ta\n\tuntracked\textra\n"
            if stage == "staged":
                expected += f"modified\t\t{path}\n"
            for value in ("invalid", "ALL", "Dirty", "true", ""):
                repo.git("config", "submodule.sample.ignore", value)
                compare(repo, f"invalid policy {stage} {value}", expected, message)
        repo.git("config", "submodule.sample.ignore", "none")
        compare(repo, "corrected policy", expected)

        # The lookup order for .gitmodules is worktree, index, then HEAD.
        # An empty file is authoritative. A symlink does not get followed.
        for origin, change in (
            ("removed", "\tdeleted"), ("staged", "deleted\t"), ("link", "\tmodified"),
            ("empty", "\tmodified"), ("empty index", "modified\tdeleted"),
            ("wrong path", "modified\t"), ("undeclared", ""),
        ):
            repo = create({"a": "original"})
            module = add_module(repo, create({"b": "before"}))
            config = repo.root / ".gitmodules"
            if origin in ("removed", "link"):
                config.unlink()
                if origin == "link":
                    config.symlink_to("a")
            elif origin in ("staged", "undeclared"):
                repo.git("rm", ".gitmodules")
                if origin == "undeclared":
                    repo.git("commit", "-m", "remove declarations")
            elif origin in ("empty", "empty index"):
                config.write_bytes(b"")
                if origin == "empty index":
                    repo.git("add", ".gitmodules")
                    config.unlink()
            elif origin == "wrong path":
                repo.git("config", "--file", ".gitmodules", "submodule.sample.path", "other")
                repo.git("add", ".gitmodules")
            for stage in ("clean", "untracked", "dirty", "ahead", "staged", "missing", "file"):
                if stage == "untracked":
                    module.write("data", "untracked")
                if stage == "dirty":
                    module.write("b", "changed")
                if stage == "ahead":
                    module.git("commit", "-am", "change")
                if stage == "staged":
                    repo.git("add", path)
                    module.write("b", "again")
                if stage == "missing":
                    module.root.rename(root / ("saved " + origin))
                if stage == "file":
                    repo.write(path, "plain")
                for ignore in policies:
                    repo.git("config", "submodule.sample.ignore", ignore)
                    x = "modified" if stage in ("staged", "missing", "file") else ""
                    y = ""
                    if stage == "missing":
                        y = "deleted"
                    elif stage == "file":
                        y = "untracked"
                    elif origin in ("removed", "staged", "link"):
                        if ((stage == "untracked" and ignore == "none") or
                                (stage == "ahead" and ignore != "all") or
                                (stage in ("dirty", "staged") and ignore in ("none", "untracked"))):
                            y = "modified"
                    declaration = f"{change}\t.gitmodules\n" if change else ""
                    module_row = f"{x}\t{y}\t{path}\n" if x or y else ""
                    if change.endswith("\t") and y:
                        declaration, module_row = module_row, declaration
                    compare(repo, f"{origin} {stage} {ignore}", declaration + module_row)

        # A bad display setting can stop porcelain before any output.
        # Compare the fallback with the regular result on the same files.
        def compare_raw(repo, case):
            expected = compare(repo, case, None).decode()
            for key in ("diff.ignoreSubmodules", "diff.algorithm", "diff.renames", "status.renames",
                        "status.showUntrackedFiles", "diff.context", "diff.mnemonicPrefix"):
                repo.git("config", key, "invalid")
                compare(repo, f"{case} with {key}", expected)
                repo.git("config", "--unset", key)

        repo = Repo(tempfile.mkdtemp(dir=root), None, None)
        repo.git("init", "--initial-branch=main")
        repo.write("a", "new")
        repo.git("add", "a")
        repo.write("b", "untracked")
        compare_raw(repo, "unborn branch")
        repo.write("a", "updated")
        repo.write("intent", "later")
        repo.git("add", "-N", "intent")
        compare_raw(repo, "unborn with intent and edit")
        repo = create({"a": "original", "b": "second", "c": "third", "d": "fourth"})
        compare_raw(repo, "clean index")
        os.utime(repo.root / "a", ns=(1600000000000000000,) * 2)
        compare_raw(repo, "only timestamp changed")
        repo.write("b", "change")
        repo.git("add", "b")
        repo.write("b", "again!")
        (repo.root / "c").chmod(0o755)
        (repo.root / "d").unlink()
        compare_raw(repo, "staged, modified, mode and missing")
        repo.write("new", "fourth")
        compare_raw(repo, "unstaged rename")
        repo.git("mv", "a", "renamed\tpath")
        compare_raw(repo, "staged rename")
        (repo.root / "renamed\tpath").rename(repo.root / "moved\nagain")
        compare_raw(repo, "rename chain")
        repo = create({"a": "superproject"})
        module = add_module(repo, create({"b": "child"}))
        module.write("b", "dirty")
        compare_raw(repo, "dirty checkout")
        module.git("commit", "-am", "change")
        compare_raw(repo, "checkout HEAD changed")

        # A plain directory left at a gitlink is part of the containing
        # worktree. Respect its ignore files without following child links.
        repo = create({"a": "original", ".gitignore": "*.bak\n"})
        child = add_module(repo, create({"b": "child", ".gitignore": "*.bak\n"}))
        leaf = add_module(child, create({"c": "leaf"}))
        repo.git("commit", "-am", "second level")
        orphan_error = f"Could not determine status for submodule at '{path}'"
        for level, checkout in (("leaf", leaf), ("child", child)):
            if level == "child":
                (child.root / "nested").rename(root / "removed-grandchild")
                (child.root / ".gitignore").unlink()
                (child.root / ".gitmodules").unlink()
            (checkout.root / ".git").unlink()
            (checkout.root / ("c" if level == "leaf" else "b")).unlink()
            names = []
            for state in ("empty", "ordinary", "ignored", "hidden", "link", "newline", "repository",
                          "symlink git", "bad git", "missing target", "empty git"):
                if state == "ordinary":
                    checkout.write("file", "new")
                    names.append("file")
                if state == "ignored":
                    (checkout.root / "file").unlink()
                    names.clear()
                    checkout.write("file.bak", "ignored")
                if state == "hidden":
                    checkout.write(".gitignore", "excluded\n")
                    checkout.write("excluded", "ignored")
                    for name in (".hidden", "dir/child"):
                        checkout.write(name, "new")
                    names.extend([".gitignore", ".hidden", "dir/child"])
                if state == "link":
                    (checkout.root / "link").symlink_to("..")
                    names.append("link")
                if state == "newline":
                    checkout.write("file\tname\nnew", "odd")
                    names.append("file\tname\nnew")
                if state == "repository":
                    nested = checkout.root / "repo"
                    nested.mkdir()
                    Repo(nested, None, None).init({"a": "new"})
                    names.append("repo")
                gitfile = checkout.root / ".git"
                if state == "symlink git":
                    gitfile.symlink_to("..")
                if state == "bad git":
                    gitfile.unlink()
                    gitfile.write_bytes(b"malformed")
                if state == "missing target":
                    gitfile.write_bytes(b"gitdir: ../missing\n")
                if state == "empty git":
                    gitfile.unlink()
                    gitfile.mkdir()
                for outer in policies:
                    repo.git("config", "submodule.sample.ignore", outer)
                    for inner in (policies if level == "leaf" else ("none",)):
                        if level == "leaf":
                            child.git("config", "submodule.sample.ignore", inner)
                        error = ""
                        broken = state in ("bad git", "missing target")
                        if level == "leaf":
                            if broken and outer in ("none", "untracked") and inner != "all":
                                error = orphan_error
                            expected = f"\tmodified\t{path}\n" if names and outer == "none" and not error else ""
                        else:
                            if broken and outer != "all":
                                error = orphan_error
                            expected = "".join(f"\tuntracked\t{path}/{name}\n" for name in sorted(names))
                        compare(repo, f"{level} {state} {outer} {inner}", expected, error)

        # Exact pairs are removed before estimating 1,000 possible comparisons.
        # Empty blobs and unmatched links remain part of that estimate.
        for count, extra, expected in [(50, None, 20), (51, None, 0), (50, "exact", 21),
                                       (50, "empty", 0), (50, "link", 0), (50, "empty_old", 0)]:
            old = {f"a{i:02d}": f"shared\nx{i:02d}\n" for i in range(20)}
            new = {f"b{i:02d}": f"shared\ny{i:02d}\n" for i in range(count)}
            if extra == "exact":
                old["f"] = new["g"] = "unique"
            if extra == "empty_old":
                old["f"] = ""
            if extra == "empty":
                new["g"] = ""
            repo = create(old)
            for name in old:
                (repo.root / name).unlink()
            for name, value in new.items():
                repo.write(name, value)
            if extra == "link":
                (repo.root / "l").symlink_to("dangling")
            for phase in ("worktree", "staged"):
                if phase == "staged":
                    repo.git("add", "-A")
                output = compare(repo, f"{phase} limit {count} {extra}", None)
                assert output.count(b"renamed") == expected, (phase, count, extra, output)
                total = len(old) + len(new) + int(extra == "link") - expected
                assert len(output.splitlines()) == total

        if moves:
            repo = create({"tracked": "baseline"})
            outputs = []
            for i, (before, after) in enumerate(move_cases()):
                (repo.root / "c").unlink(missing_ok=True)
                repo.write("a", before)
                repo.git("add", "-A")
                repo.git("commit", "-qm", "start", "--allow-empty")
                (repo.root / "a").unlink()
                repo.write("c", after)
                outputs.append(compare(repo, f"worktree {i}", None))
                repo.git("add", "-A")
                outputs.append(compare(repo, f"staged {i}", None))
            expected = "c6bea23b5b13f2fc873359a6138effb1f1434f40cf63977d265d7a8081144f22"
            assert hashlib.sha256(b"\0".join(outputs)).hexdigest() == expected

            outputs = []
            for i, (old, new) in enumerate(competing_moves()):
                repo = create(old)
                for name in old:
                    (repo.root / name).unlink()
                for name, value in new.items():
                    repo.write(name, value)
                outputs.append(compare(repo, f"competing worktree {i}", None))
                repo.git("add", "-A")
                outputs.append(compare(repo, f"competing staged {i}", None))
            expected = "34616788d69ddb3369c553dddf6ed5b6129d1e1b14e5ad8c70041aeacb0aba1e"
            assert hashlib.sha256(b"\0".join(outputs)).hexdigest() == expected
        print(f"Git status checks passed ({checked} cases)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--moves", action="store_true", help="compare another 1,002 staged and worktree changes")
    args = parser.parse_args()
    check(args.reference_dir, args.moves)
