"""Exercise the Goose directory walker and EditorConfig ancestor search."""
import os
import subprocess
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]


def main():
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
                [REPO / "build/test_core_walk", "--allow-files", "/", "--allow-env", "*", "--", path, mode],
                env={**os.environ, "HOME": str(home), "XDG_CONFIG_HOME": str(xdg)},
                cwd=REPO, text=True,
            ).splitlines()

        write(home / ".gitconfig", '[core]\nexcludesFile = "~/exclude"\n')
        write(home / "exclude", "*.global\n")
        write(xdg / "helix/ignore", "skip.custom\n")
        write(root / ".git/info/exclude", "*.exclude\n")
        write(root / ".gitignore", "*.log\n!keep.log\n/build/\n**/b?d.rs\nfolder/**/omit\nnested/*/junk\n")
        write(root / ".ignore", "!ok.log\nskip.ignore\n")
        write(root / ".helix/ignore", "*.generated\n!keep.generated\n")
        write(root / "folder/.gitignore", "!keep.log\n!local.log\n")
        write(root / ".editorconfig", "root = true\n[*]\nindent_style=space\nindent_size=2\ntab_width=8\ncharset=latin1\ntrim_trailing_whitespace=true\n[folder/**.rs]\nmax_line_length=110\n")
        write(root / "folder/.editorconfig", "[*.rs]\nindent_size=4\ntab_width=unset\ninsert_final_newline=false\n")
        write(tmp / ".editorconfig", "[*]\nmax_line_length=80\n")
        for file in (
            "file.txt", "a.log", "ok.log", "keep.log", "keep.generated", "skip.generated",
            "skip.custom", "skip.ignore", ".hidden", "hidden.global", "skip.exclude",
            "bad.rs", "build/object", "folder/bid.rs", "folder/readme.md", "folder/build/x",
            "folder/local.log", "folder/other.log", "folder/omit", "folder/sub/omit",
            "folder/sub/src.rs", "nested/sub/junk", "z.tar.gz", "single/a/b/file",
        ):
            write(root / file)
        write(tmp / "other/outside")
        (root / "inside").symlink_to(root / "file.txt")
        (root / "linked").symlink_to(tmp / "other")
        (root / "folder/parent").symlink_to(root)
        result = run()
        assert result == [
            "file.txt", "folder/build/x", "folder/local.log", "folder/readme.md",
            "folder/sub/src.rs", "keep.generated", "keep.log", "linked/outside",
            "ok.log", "single/a/b/file",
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


if __name__ == "__main__":
    main()
