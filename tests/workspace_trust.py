"""Replay workspace trust grants, changes, exclusions and revocations on Linux."""

import argparse
import hashlib
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use helix_loader::workspace_trust::WorkspaceTrust;
use std::io::{self, Read, Write};
use std::path::Path;

fn main() -> io::Result<()> {
    let action = std::env::args().nth(1).unwrap();
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let mut out = io::BufWriter::new(io::stdout());
    if action == "globs" {
        use helix_loader::workspace_trust::build_trusted_globs;
        let (names, groups) = input.split_once('\x1e').unwrap();
        for group in groups.split('\0') {
            let patterns: Vec<String> = group.split('\x1f').map(str::to_owned).collect();
            let matcher = build_trusted_globs(&patterns);
            for name in names.split('\0') {
                out.write_all(if matcher.is_match(name) { b"1" } else { b"0" })?;
            }
        }
        return out.flush();
    }
    for name in input.split_terminator('\0') {
        let path = Path::new(name);
        let trust = WorkspaceTrust::new(Default::default());
        match action.as_str() {
            "workspace-trust" => trust.trust(path),
            "workspace-untrust" => trust.untrust(path),
            "workspace-exclude" => trust.exclude(path),
            "status" => (),
            _ => panic!(),
        }
        let fresh = WorkspaceTrust::new(Default::default());
        writeln!(out,"{:?}",fresh.status(path))?;
    }
    out.flush()
}
"""


def fixtures(root, large):
    def config(name):
        directory = root / name
        directory.mkdir()
        roots.append(directory)
        return directory / ".helix"

    roots = []
    config("missing")
    config("empty").mkdir()
    directory = config("nested")
    for item in ["a0", "a.txt", "a/y", "a/x", "a-c", "á", "α/b/c", "A/d", "子/文", "a/b/é"]:
        file = directory / item
        file.parent.mkdir(exist_ok=True, parents=True)
        file.write_bytes(item.encode())
    (directory / "config.toml").write_text('editor.line-number = "relative"\n')
    (directory / "languages.toml").write_text('[[language]]\nname = "rust"\n')
    (directory / "a/config.toml").write_text("# nested config\n")
    (directory / "a/languages.toml").write_text("# nested languages\n")
    unusual = config("line separators")
    unusual.mkdir()
    for name in [b"new\nline", b"new", b"line", b"\t control\r", b"bad\xff", b"bad\xfe",
                 b"multi\xe2\x82", b"folder\nname/file\nwith\nlines", b"trail\n", b"\n"]:
        path = unusual / os.fsdecode(name)
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(b"value\0" + name)
    target = root / "outside"
    target.write_bytes(b"first")
    for alias in (False, True):
        base = config("linked" if alias else "links")
        if alias:
            base.symlink_to(root / "actual", target_is_directory=True)
            base = root / "actual"
        base.mkdir()
        (base / "languages.toml").symlink_to(target)
        (base / "more").symlink_to("languages.toml")
        (base / "cycle").symlink_to("cycle")
        (base / "missing").symlink_to("no-target")
        (base / "parent").symlink_to("..", target_is_directory=True)
        os.mkfifo(base / "pipe")
    directory = config("wide")
    directory.mkdir()
    for i in range(400):
        (directory / f"entry {399-i}").write_bytes(str(i).encode())
    for n in [*range(129), 32767, 32768, 32769, 65535, 65536, 65537]:
        directory = config(f"size={n}")
        directory.mkdir()
        (directory / "config.toml").write_bytes((bytes(range(256)) * (n // 256 + 1))[:n])
    if large:
        directory = config("large")
        directory.mkdir()
        for i, size in enumerate((17, 3)):
            with (directory / str(i)).open("wb") as file:
                file.seek(size * 1024 * 1024)
                file.write(b"tail" + bytes([i]))
    return roots


def record(root, excluded):
    lines = [f"path = {root}"]
    if not excluded:
        directory = root / ".helix"
        files = [p for p in directory.rglob("*") if p.is_file()]
        if files:
            digest = hashlib.sha256()
            for item in sorted(files, key=lambda p: tuple(map(os.fsencode, p.relative_to(directory).parts))):
                name = os.fsencode(item.relative_to(directory)).decode("utf-8", "replace").encode()
                for value in (name, item.read_bytes()):
                    digest.update(len(value).to_bytes(8, "little"))
                    digest.update(value)
            lines.append("hash = sha256:" + digest.hexdigest())
    lines.append("excluded = " + str(excluded).lower())
    return ("\n".join(lines) + "\n").encode()


def check_globs(commands, base):
    stems = ("work", "beta", ".hidden", "a", "é", "β", "文", "α", "a/b", "one/two/work",
             "file.rs", "work.txt", "a\nb", "*", "x?", "{work}", "sub/beta", "sub/文", "[]", "a b")
    paths = [root + name for root in ("/", "/test/", "/test/tree/", "/test/tree/sub/", "/else/") for name in stems]
    paths.extend(("/test", "/test/tree", "/test/tree/sub"))
    leaves = ("*", "?", "??", "???", "**", "***", "work", "wo*k", "**/work", "**/wo?k", "*/work",
              "*/**", "*/**/work", "**/*", "**/*.rs", "*.rs", "*.txt", "[ab]*", "[!a]*", "[αβ]*",
              "[a-z]?", "*b", "*/*", r"\*", r"x\?", r"\{work\}", "a?b", "a*b", "a**b", "a/**/b",
              "{work,other}", "{,beta}", "{work,sub/{beta,文}}", "{**,sub}/work", "*/{beta,work}",
              "a[/-z]b", "[", "{", "unclosed{", "}", "[z-a]", "x\\", "a b", "a\nb")
    prefixes = ("/", "*/", "/test/**/", "/test/*/", "~/", "$HOME/", "$DIR/", "~/.//", "**/")
    groups = [(prefix + pattern,) for prefix in prefixes for pattern in leaves]
    groups.extend([("~",), ("$HOME",), ("~/",), ("$DIR",), ("$HOME/.",), ("",), ("**",),
                   ("~/[", "$HOME/work"), ("~/other", "~/β"), ("~/[z-a]", "~/work", "~/sub/*")])
    data = ("\0".join(paths) + "\x1e" + "\0".join("\x1f".join(g) for g in groups)).encode()
    env = dict(HOME="/test/tree", DIR="/test/tree/sub")
    outputs = [subprocess.check_output([*command, "globs"], input=data, cwd=base, env=env, timeout=30)
               for command in commands]
    count = len(paths) * len(groups)
    for result in outputs:
        assert len(result) == count, (len(result), count)
    if len(outputs) == 2 and outputs[0] != outputs[1]:
        differences = [(groups[i // len(paths)], paths[i % len(paths)], chr(actual), chr(expected))
                       for i, (actual, expected) in enumerate(zip(*outputs)) if actual != expected]
        raise AssertionError((hashlib.sha256(outputs[1]).hexdigest(), len(differences), differences[:5]))
    digest = hashlib.sha256(outputs[0]).hexdigest()
    assert digest == "b1d36f0640442a66d331ac1870eb80ffde7328dfdd53fc2bc08cbcb67f6e7cb4", digest
    print(f"{count} trust decisions matched for {len(groups)} sets of path patterns")


def verify(binary, deps, large):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        roots = fixtures(base, large)
        cases = b"".join(os.fsencode(path) + b"\0" for path in roots)
        commands = [[binary, "--allow-files", "/", "--allow-env", "*", "--", base, "trust"]]
        if deps:
            from core_reference import compile_adapter

            rust = compile_adapter(deps.resolve(), base, "trust", REFERENCE, ["helix_core", "helix_loader"])
            commands.append([rust])

        check_globs(commands, base)

        def snapshots(approved):
            env = dict(HOME=str(base), XDG_DATA_HOME=str(base / "home-0"))
            for fields in ("both", "languages"):
                data = subprocess.check_output([*commands[0], fields], input=cases, cwd=base, env=env, timeout=30)
                pos = 0
                for root in roots:
                    for name in ("config.toml", "languages.toml"):
                        file = root / ".helix" / name
                        capture = fields == "both" or name == "languages.toml"
                        want = file.read_bytes() if root in approved and capture and file.is_file() else b""
                        size = int.from_bytes(data[pos:pos + 8], "little")
                        pos += 8
                        assert data[pos:pos + size] == want, (fields, root, name, size, len(want))
                        pos += size
                assert pos == len(data)

        def check(action, expected, stored):
            for i, command in enumerate(commands):
                home = base / f"home-{i}"
                env = dict(HOME=str(base), XDG_DATA_HOME=str(home))
                output = subprocess.check_output([*command, action], input=cases, cwd=base, env=env, timeout=30)
                for root, result in zip(roots, output.decode().splitlines(), strict=True):
                    want = expected[root] if isinstance(expected, dict) else expected
                    if result != want:
                        raise AssertionError((action, root, command[0], want, result))
                    path = home / "helix/workspace_trust" / hashlib.sha256(os.fsencode(root)).hexdigest()
                    actual = path.read_bytes() if path.exists() else None
                    if actual != stored.get(root):
                        raise AssertionError((action, root, command[0], stored.get(root), actual))

        check("status", "Untrusted", {})
        initial = {root: record(root, False) for root in roots}
        check("workspace-trust", "Trusted", initial)
        check("status", "Trusted", initial)
        snapshots(set(roots))
        (base / "outside").write_bytes(b"second")
        (base / "line separators/.helix/new\nline").write_bytes(b"updated")
        (base / "nested/.helix/a/y").unlink()
        (base / "empty/.helix/config.toml").write_bytes(b"")
        changed = {"empty", "nested", "line separators", "links", "linked"}
        check("status", {r: "Stale" if r.name in changed else "Trusted" for r in roots}, initial)
        snapshots({r for r in roots if r.name not in changed})
        excluded = {root: record(root, True) for root in roots}
        check("workspace-exclude", "Excluded", excluded)
        check("status", "Excluded", excluded)
        snapshots(set())
        check("workspace-untrust", "Untrusted", {})
        print(f"{7 * len(roots)} workspace trust checks passed in {len(roots)} directories")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_core_walk")
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps from a Helix checkout")
    parser.add_argument("--large", action="store_true", help="Include a workspace larger than 16 MiB")
    args = parser.parse_args()
    verify(args.binary.resolve(), args.reference_dir, args.large)
