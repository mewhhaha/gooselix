"""Replay helix-stdx path, environment and URL conversions on Linux."""
import argparse
import hashlib
import os
from pathlib import Path
import pwd
import random
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "c7626fcffa95e4fd982e9f55e10cd3c45cc56d5cb703628ff2c72ee0622ecf63"
HOMES = {
    "/home/person": "67e06a541e5e0619bed6e9e16fd73d89f08004cb3630bc1f7527ed71af46d1cd",
    "/home/person//": "67e06a541e5e0619bed6e9e16fd73d89f08004cb3630bc1f7527ed71af46d1cd",
    "/": "d30bf8bb6fb1614be39761b97cdf6d8a90d63d443bfd1bdd5005b0df0d7c3fa7",
    "/usr/lib/a": "94c6e46a66b69c4df65971e64bc3be980774605ced81bf9a4bf273919130d4b6",
    "rel": "af642ac106441266906ee7ddd0664ccf88a99753ca2c93fb789acc49bbd69fcd",
}
ENV = {"HOME": "/home/person", "FOO": "foo", "EMPTY": "", "DATA": "path/to/数据",
       "TEXT": "$FOO", "école": "school", "FOÓ": "accent", "LANG": "C.UTF-8"}
ADAPTER = r"""
use helix_stdx::{env, path, uri::Url};
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;

fn main() {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input).unwrap();
    let mut out = Vec::new();
    for row in input.split_terminator('\0') {
        let (op, text) = row.split_at(1);
        match op {
            "p" => {
                for single in [false, true] {
                    if single { out.push(b'|'); }
                    for span in path::find_paths(text.into(), single) {
                        write!(out, "{},{};", span.start, span.end).unwrap();
                    }
                }
            }
            "e" => out.extend_from_slice(env::expand(text).as_bytes()),
            "t" => out.extend_from_slice(path::expand(text).as_os_str().as_bytes()),
            "u" => if let Ok(url) = Url::parse(text) {
                write!(out, "{}|{}|", url.scheme(), url.path()).unwrap();
                if let Ok(file) = url.to_file_path() {
                    out.extend_from_slice(file.as_os_str().as_bytes());
                }
            }
            "f" | "d" => {
                let item = if op == "f" { Url::from_file_path(text) }
                           else { Url::from_directory_path(text) };
                if let Ok(url) = item { out.extend_from_slice(url.as_str().as_bytes()); }
            }
            "c" => out.extend_from_slice(path::canonicalize(text).as_os_str().as_bytes()),
            "r" => out.extend_from_slice(path::get_relative_path(std::path::Path::new(text)).as_os_str().as_bytes()),
            _ => unreachable!(),
        }
        out.push(0);
    }
    io::stdout().write_all(&out).unwrap();
}
"""


def cases():
    rng = random.Random(331604)
    fragments = ["./", "/", "~", "../", "file://", "file://localhost/", "https://",
                 "\\ ", "{}", '="', "=x", "➜", "hello", "café", "日本語", "á", "→",
                 "/${HOME}/", "${FOO:-docs}", "$FOO", "%2F", "%20", "&h=", ":", "+#", "!",
                 "c#", "(", "]", ">", "!", "?", "é", "🐈", "\\n", " ", "\n", "]", "a_b", "--"]
    for _ in range(5000):
        yield "p" + "".join(rng.choices(fragments, k=rng.randrange(1, 21)))
    for prefix in ("", "bar/", "~", "~/", "~//", "~/./", "X:", "/tmp/"):
        for var in ["FOO", "EMPTY", "ABSENT", "DATA", "école", "FOÓ", "FO\u200d", "TEXT", "F-O", "F=O", "1"]:
            for form in ["$" + var, "${" + var + "}", "${" + var]:
                yield "e" + prefix + form
                yield "t" + prefix + form
            for op in [":-", ":=", "-", "="]:
                for default in ["", "abc", "$DATA", "${TEXT}", "${EMPTY:-x}", "word/file"]:
                    value = "${" + var + op + default + "}"
                    yield "e" + prefix + value + "/$FOO"
                    yield "t" + prefix + value + "/$FOO"
    for _ in range(4000):
        a = rng.choice(["/tmp/", "", "/", "/a b/", "/£/", "///", "relative/path"])
        b = "".join(rng.choices(fragments, k=rng.randrange(1, 15)))
        path = a + b
        yield "f" + path
        yield "d" + path
        for scheme in [rng.choice(["file://", "file://LocalHost", "file://other", "file:"]),
                       rng.choice(["", "a+9:", "1:", "relative", "untitled:", "https://", "csharp:"])]:
            yield "u" + scheme + path + rng.choice(["", "?query=/x", "#a", "?a=b#c"])
    for value in ["/tmp/a b[1].ts", "/weird/100%/qu?ery&x=1", "/!$&'()*+,;=:@/-._~", "/中文"]:
        yield "f" + value
        yield "u" + "file://" + value


def home_cases():
    """Expand and fold the home directory, which need not be a clean path."""
    for path in [".", "..", "/", "~", "~/", "~//a//b/", "~/./a/../b", "~/../..", "~a/b", "a/~/b", "~/~", "./~",
                 "a//b/./c/", "../../../x", "/usr/lib", "/usr/lib/", "/usr/lib/a/b", "/usr/libx", "/usr/lib/../lib/x",
                 "/usr", "/usr/share//x", "/home/person", "/home/person/", "/home/person/a/b.c", "/home/personal/a",
                 "/root/a", "/rel/a", "rel/a"]:
        yield "c" + path
        # The editor only displays canonical absolute paths.
        if path.startswith("/") and "//" not in path and ".." not in path and (path == "/" or path[-1] != "/"):
            yield "r" + path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="target/debug/deps from the reference editor")
    args = parser.parse_args()
    count = compare(list(cases()), ENV, DIGEST, args)
    for home, digest in HOMES.items():
        env = ENV | {"HOME": home}
        count += compare(list(home_cases()), env, digest, args)
    # Without a usable HOME both editors ask for the account's directory.
    account = pwd.getpwuid(os.getuid()).pw_dir
    for env in [{"LANG": "C.UTF-8"}, {"LANG": "C.UTF-8", "HOME": ""}]:
        assert run(["c~/x", "r" + account + "/y"], env) == f"{account}/x\0~/y\0".encode()
        count += 2
    print(f"{count} path, environment and URI cases passed")


def run(items, env):
    data = ("\0".join(items) + "\0").encode()
    got = subprocess.check_output([ROOT / "build/test_paths", "--allow-files", "/", "--allow-env", "*", "--"],
                                  env=env, input=data, cwd="/usr/lib")
    assert got.count(b"\0") == len(items)
    return got


def compare(items, env, digest, args):
    data = ("\0".join(items) + "\0").encode()
    got = run(items, env)
    if args.reference_dir:
        deps = args.reference_dir.resolve()
        lib = max(deps.glob("libhelix_stdx-*.rlib"), key=lambda p: p.stat().st_mtime)
        with tempfile.TemporaryDirectory() as work:
            exe = Path(work) / "stdx"
            subprocess.run(["rustc", "--edition=2021", "-O", "-", "-L", f"dependency={deps}",
                            "--extern", f"helix_stdx={lib}", "-o", exe], input=ADAPTER.encode(), check=True)
            expected = subprocess.check_output([exe], input=data, env=env, cwd="/usr/lib")
            errors = {}
            for case, want, result in zip(items, expected.split(b"\0")[:-1], got.split(b"\0")[:-1], strict=True):
                if want != result:
                    n = errors.get(case[0], 0)
                    if n < 5:
                        print(repr(case), "expected", want, "got", result)
                    errors[case[0]] = n + 1
            assert not errors, errors
    actual = hashlib.sha256(got).hexdigest()
    assert actual == digest, (env, actual, "Rerun with --reference-dir to compare records")
    return len(items)


if __name__ == "__main__":
    main()
