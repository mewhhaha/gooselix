"""Exercise the Goose directory walker and EditorConfig ancestor search."""

import argparse
import hashlib
import json
import os
import subprocess
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]


EXPECTED = "48aa623d4b66ca81923c51b9d656a82b576801fe31d196ef0b3ec214ac783b88"


def setup(tmp):
    root = tmp / "repo"
    xdg = tmp / "home/.config"

    def write(path, content="x\n"):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    write(xdg / "helix/ignore", "*.custom\n*.generated\n/private\nsrc/helix\n")
    write(xdg / "git/ignore", "*.global\nsrc/global\n/root-global\nrepo/direct\n")
    write(tmp / ".gitignore", "*.above\n")
    write(tmp / ".ignore", "*.outside\n")
    write(root / ".git/info/exclude", "*.local\n!nested/unhide.local\n*.changed\n")
    write(
        root / ".gitignore",
        "!override.changed\n*.log\n/build\n!.visible\n!public.dat\n!.z\n*.dat\n",
    )
    write(root / ".ignore", "!ok.log\n*.tmp\n!keep.local\n")
    write(
        root / ".helix/ignore",
        "!keep.custom\n!**/keep.custom\n!*.generated\n!excluded.tmp\n!nested/src/helix\n",
    )
    write(root / "nested/.gitignore", "!nested.log\n*.local\n")
    write(root / "nested/.ignore", "!keep.tmp\n")
    write(root / "nested/.helix/ignore", "!nested.custom\n")
    write(root / "inner/.git/info/exclude", "*.inside\n")
    write(root / "inner/.gitignore", "*.nested\n")
    write(root / "jj/.jj/file", "")
    write(root / "jj/.gitignore", "*.jjonly\n")
    write(tmp / "outside/.gitignore", "*.outer\n")
    write(tmp / "outside/.ignore", "*.out\n")
    write(tmp / "outside/test")
    write(tmp / "outside/data.outer")
    write(tmp / "outside/global.global")
    for base in [
        root,
        root / "inner",
        root / "nested",
        root / "nested/deep",
        root / "jj",
        tmp / "other",
    ]:
        for name in [
            "a.txt",
            ".hidden",
            ".visible",
            "lines.tmp",
            "keep.tmp",
            "excluded.tmp",
            "f.log",
            "ok.log",
            "nested.log",
            "foo.dat",
            "public.dat",
            "out.global",
            "outer.outside",
            "off.local",
            "keep.local",
            "unhide.local",
            "custom.custom",
            "keep.custom",
            "nested.custom",
            "skip.generated",
            "build/file",
            "private",
            "src/helix",
            "src/global",
            "root-global",
            "direct",
            "z.tar.gz",
            "test.rar",
            "a.7z",
            ".gz",
            ".z",
            "α😀.rs",
            "project.nested",
            "q.jjonly",
            "z.above",
            "override.changed",
            "x.changed",
            "x.inside",
        ]:
            write(base / name)
    write(root / ".svn/wc.db")
    write(root / "chain/a/b/c/test")
    write(root / "solo/t/a/b")
    (root / "link-file").symlink_to(root / "a.txt")
    (root / "link-dir").symlink_to(root / "nested")
    (root / "external").symlink_to(tmp / "outside")
    (root / "foreign").symlink_to(tmp / "outside/test")
    (root / "dead").symlink_to(tmp / "missing")
    (root / "loop").symlink_to(root)
    (root / "nested/parent").symlink_to(root)
    (tmp / "outside/inside").symlink_to(root)
    (root / "alias-dir").symlink_to(tmp / "outside/inside/nested")
    (root / "alias-file").symlink_to(tmp / "outside/inside/nested/a.txt")
    (tmp / "alias").symlink_to(root)
    return root, xdg


def matrix(work):
    root, xdg = setup(work)
    env = {**os.environ, "HOME": str(xdg.parent), "XDG_CONFIG_HOME": str(xdg)}
    modes = [
        "files",
        "entries",
        "search",
        "links",
        "nofollow",
        "show",
        "parents",
        "depth",
        "noignore",
        "gitonly",
        "globalonly",
    ]
    for base in [
        root,
        root / "nested",
        root / "inner",
        root / "jj",
        work / "other",
        work / "alias",
        root / "external",
    ]:
        for mode in modes:
            yield f"{base.relative_to(work)}:{mode}", base, mode, env

    # The ignore crate's gitconfig scanner intentionally accepts some
    # nonstandard quoting, but ignores paths containing whitespace.
    (xdg.parent / "custom").write_text("a.txt\n")
    (xdg.parent / "custom file").write_text("α😀.rs\n")
    for i, cfg in enumerate(
        [
            "",
            "[core]\nexcludesfile = ~/custom\n",
            'excludesfile = "~/custom"',
            "CORE.EXCLUDESFILE = ~/custom",
            "excludesFile = ~/custom file",
            'excludesFile = "~/custom file"',
            'excludesFile = "~/custom " ',
            'excludesFile = " ~/custom" ',
            "excludesFile = ~/custom #comment\n",
            "excludesFile = \n",
            "excludesFile =  \nignore=no\n",
            "excludesFile = ~/custom\nexcludesFile=~/custom file",
            ' EXCLUDESFILE=~/custom"',
            'excludesFile= "~/custom',
            "[core]\nexcludesFile = ~/custom\r\n",
        ]
    ):
        (xdg.parent / ".gitconfig").write_text(cfg)
        yield f"gitconfig:{i}", root, "depth", env

    # Worktree pointers and ignore files are line-oriented UTF-8 streams.
    # A bad line in an ignore file preserves only the earlier rules.
    linked = work / "linked"
    linked.mkdir()
    common = work / "metadata"
    private = common / "worktrees/card"
    for folder, rule in [(common, "omit.md"), (private, "private.md")]:
        (folder / "info").mkdir(parents=True)
        (folder / "info/exclude").write_text(rule)
    for name in ["omit.md", "private.md", "first", "last", "kept"]:
        (linked / name).touch()
    pointer = "gitdir: " + str(private)
    for i, (gitdir, shared) in enumerate(
        [
            (pointer, "../.."),
            (pointer, str(common)),
            (pointer + "\r\nignored", "../..\r\nignored"),
            (pointer + "\n\udcff", "../..\n\udcff"),
            (pointer, "metadata"),
            ("gitdir: metadata/worktrees/card", "../.."),
            ("gitdir:" + str(private), "../.."),
            ("gitdir:  " + str(private), "../.."),
            (pointer + " ", "../.."),
            (pointer, "../.. "),
            (pointer, "../..\udcff"),
            (pointer, "../..\0"),
            (pointer, ""),
            (pointer, None),
        ]
    ):
        (linked / ".git").write_bytes(os.fsencode(gitdir))
        commondir = private / "commondir"
        if shared is None:
            commondir.unlink(missing_ok=True)
        else:
            commondir.write_bytes(os.fsencode(shared))
        yield f"worktree:{i}", linked, "files", env
    for name in [".ignore", ".gitignore", ".helix/ignore"]:
        ignore_file = linked / name
        ignore_file.parent.mkdir(exist_ok=True)
        for i, content in enumerate(
            [
                b"\xef\xbb\xbf\xef\xbb\xbffirst\nlast\n",
                b"first\r\nbad\xff\nlast\n",
                b"bad\xff\nfirst\nlast",
                b"first\n\xef\xbb\xbflast\n",
            ]
        ):
            ignore_file.write_bytes(content)
            yield f"{name}:{i}", linked, "files", env
        ignore_file.unlink()
    archives = work / "archives"
    (archives / "folder.gz").mkdir(parents=True)
    (archives / "folder.gz/inner").touch()
    (archives / "folder.zip").symlink_to(linked)
    (archives / "file.gz").symlink_to(linked / "kept")
    for mode in ["entries", "nofollow", "files", "search"]:
        yield f"archives:{mode}", archives, mode, env


def raw_paths(work, reference):
    home = work / "opaque"
    repo = home / "repo"
    repo.mkdir(parents=True)
    env = {"HOME": str(home), "XDG_CONFIG_HOME": str(home / "config")}
    names = (b"a", b"a\nb", b"b", b"a\n", b"\na", b"one/two\nthree/four", b"one/two\nthree/five",
             b"\x7f", b"\xfe.txt", b"\xff.txt", b"dir\xff/a", b"dir\xfe/b", b"a\tb", b"a\rb",
             b"multi\xe2\x82/path", b"many\nrows/a\nb/c\nd", b"hide.zip", b"archive\nfile.zip",
             b"single/leaf.txt", b".hidden", b"one/alpha", b"a\nb.zip", b"0", b"z", b"new\nline")
    for name in names:
        file = repo / os.fsdecode(name)
        file.parent.mkdir(exist_ok=True, parents=True)
        file.touch()
    (repo / "linked\noutside").symlink_to(home / "real", target_is_directory=True)
    (home / "real/sub\nfolder").mkdir(parents=True)
    (home / "real/sub\nfolder/payload").touch()
    (repo / "link\nfile").symlink_to(repo / "a\nb")
    digest = hashlib.sha256()
    count = 0
    for mode in ("files", "entries", "incremental", "search", "links", "nofollow", "show", "depth"):
        actual = subprocess.check_output(
            [REPO / "build/test_core_walk", "--allow-files", "/", "--allow-env", "*", "--", repo, mode, "raw"],
            env=env, cwd=work, timeout=10)
        if reference:
            expected = subprocess.check_output([reference, repo, mode, "raw"], env=env, cwd=work, timeout=10)
            assert actual == expected, (mode, actual, expected)
        assert b"a\nb" in actual.split(b"\0") and b"\xff.txt" in actual.split(b"\0"), mode
        count += len(actual.split(b"\0"))
        digest.update(len(actual).to_bytes(8, "little"))
        digest.update(actual)
    assert digest.hexdigest() == "427dcb9ff0c748de9a744a5dd26e6c9f96804becc36d039dd2b6df938b3ad5a9", digest.hexdigest()
    print(f"{count} byte-exact paths matched in 8 directory walks")


def compare(reference_dir):
    with tempfile.TemporaryDirectory() as folder:
        work = Path(folder)
        reference = None
        if reference_dir:
            from core_reference import WALK, compile_adapter

            reference = compile_adapter(
                reference_dir.resolve(), work, "walk", WALK, ["ignore"]
            )
        raw_paths(work, reference)
        records = []
        for key, base, mode, env in matrix(work):

            def output(args, base=base, mode=mode, env=env):
                return subprocess.check_output(
                    [*args, base, mode],
                    cwd=work,
                    env=env,
                    text=True,
                    timeout=10,
                ).splitlines()

            actual = output(
                [
                    REPO / "build/test_core_walk",
                    "--allow-files",
                    "/",
                    "--allow-env",
                    "*",
                    "--",
                ]
            )
            if reference:
                expected = output([reference])
                assert actual == expected, (
                    f"{key} missing {sorted(set(expected) - set(actual))} "
                    f"extra {sorted(set(actual) - set(expected))}. Check ordering if both are empty"
                )
            records.append([key, actual])
        digest = hashlib.sha256(
            json.dumps(records, separators=(",", ":")).encode()
        ).hexdigest()
        assert digest == EXPECTED, (
            f"Walk results changed to {digest}. Run with --reference-dir to compare."
        )
        print(f"{len(records)} reference directory walks passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--reference-dir",
        type=Path,
        help="Cargo deps directory of a built Helix checkout",
    )
    args = parser.parse_args()
    subprocess.run(["make", "build/test_core_walk"], cwd=REPO, check=True)
    with tempfile.TemporaryDirectory() as folder:
        tmp = Path(folder)
        root = tmp / "project"
        home = tmp / "home"
        xdg = home / ".config"

        def write(file, text="x\n"):
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text)

        def run(mode="files", path=root):
            return subprocess.check_output(
                [
                    REPO / "build/test_core_walk",
                    "--allow-files",
                    "/",
                    "--allow-env",
                    "*",
                    "--",
                    path,
                    mode,
                ],
                env={**os.environ, "HOME": str(home), "XDG_CONFIG_HOME": str(xdg)},
                cwd=REPO,
                text=True,
            ).splitlines()

        write(home / ".gitconfig", '[core]\nexcludesFile = "~/exclude"\n')
        write(home / "exclude", "*.global\n")
        write(xdg / "helix/ignore", "skip.custom\n")
        write(root / ".git/info/exclude", "*.exclude\n")
        write(
            root / ".gitignore",
            "*.log\n!keep.log\n/build/\n**/b?d.rs\nfolder/**/omit\nnested/*/junk\n",
        )
        write(root / ".ignore", "!ok.log\nskip.ignore\n")
        write(root / ".helix/ignore", "*.generated\n!keep.generated\n")
        write(root / "folder/.gitignore", "!keep.log\n!local.log\n")
        write(
            root / ".editorconfig",
            "root = true\n[*]\nindent_style=space\nindent_size=2\ntab_width=8\ncharset=latin1\ntrim_trailing_whitespace=true\n[folder/**.rs]\nmax_line_length=110\n",
        )
        write(
            root / "folder/.editorconfig",
            "[*.rs]\nindent_size=4\ntab_width=unset\ninsert_final_newline=false\n",
        )
        write(tmp / ".editorconfig", "[*]\nmax_line_length=80\n")
        for file in (
            "file.txt",
            "a.log",
            "ok.log",
            "keep.log",
            "keep.generated",
            "skip.generated",
            "skip.custom",
            "skip.ignore",
            ".hidden",
            "hidden.global",
            "skip.exclude",
            "bad.rs",
            "build/object",
            "folder/bid.rs",
            "folder/readme.md",
            "folder/build/x",
            "folder/local.log",
            "folder/other.log",
            "folder/omit",
            "folder/sub/omit",
            "folder/sub/src.rs",
            "nested/sub/junk",
            "z.tar.gz",
            "single/a/b/file",
        ):
            write(root / file)
        write(tmp / "other/outside")
        (root / "inside").symlink_to(root / "file.txt")
        (root / "linked").symlink_to(tmp / "other")
        (root / "folder/parent").symlink_to(root)
        result = run()
        assert result == [
            "file.txt",
            "folder/build/x",
            "folder/local.log",
            "folder/readme.md",
            "folder/sub/src.rs",
            "keep.generated",
            "keep.log",
            "linked/outside",
            "ok.log",
            "single/a/b/file",
        ], result
        assert run("incremental") == result
        assert run("depth") == ["file.txt", "keep.generated", "keep.log", "ok.log"]
        assert run("config", root / "folder/sub/src.rs") == ["4|4|110|1|0|windows-1252"]
        assert run("config", root / "file.txt") == ["2|8|0|1|-1|windows-1252"]
        assert "inside" in run("links")
        assert "linked/outside" not in run("nofollow")
        assert "other.log" not in run("files", root / "folder")
        assert "other.log" in run("parents", root / "folder")
        noignore = run("noignore")
        assert "build/object" in noignore and ".hidden" in noignore
        assert "skip.generated" not in noignore and ".git/info/exclude" not in noignore
        entries = run("entries")
        assert "z.tar.gz" not in entries and "z.tar.gz" in run("complete")
        assert entries[0] == "../" and "single/a/b/" in entries and ".hidden" in entries
        assert entries.index("folder/") < entries.index("file.txt")
        print("directory walker and EditorConfig tests passed")
    compare(args.reference_dir)


if __name__ == "__main__":
    main()
