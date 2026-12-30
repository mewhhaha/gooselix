"""Replay helix-stdx path, environment and URL conversions on Linux."""
import argparse
import hashlib
from pathlib import Path
import random
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "3b83ecaa81fc4cd8dd89f5b335dbd97fb6b743c8b4c2ba9f571d3ee550534d2d"
ENV = {"HOME": "/home/person", "FOO": "foo", "EMPTY": "", "DATA": "path/to/数据",
       "TEXT": "$FOO", "école": "school", "LANG": "C.UTF-8"}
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
        for var in ["FOO", "EMPTY", "ABSENT", "DATA", "école", "TEXT", "F-O", "F=O", "1"]:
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="target/debug/deps from the reference editor")
    args = parser.parse_args()
    items = list(cases())
    data = ("\0".join(items) + "\0").encode()
    got = subprocess.check_output([ROOT / "build/test_paths", "--allow-env", "*", "--"],
                                  env=ENV, input=data)
    assert got.count(b"\0") == len(items)
    if args.reference_dir:
        deps = args.reference_dir.resolve()
        lib = max(deps.glob("libhelix_stdx-*.rlib"), key=lambda p: p.stat().st_mtime)
        with tempfile.TemporaryDirectory() as work:
            exe = Path(work) / "stdx"
            subprocess.run(["rustc", "--edition=2021", "-O", "-", "-L", f"dependency={deps}",
                            "--extern", f"helix_stdx={lib}", "-o", exe], input=ADAPTER.encode(), check=True)
            expected = subprocess.check_output([exe], input=data, env=ENV)
            errors = {}
            for case, want, result in zip(items, expected.split(b"\0")[:-1], got.split(b"\0")[:-1], strict=True):
                if want != result:
                    n = errors.get(case[0], 0)
                    if n < 5:
                        print(repr(case), "expected", want, "got", result)
                    errors[case[0]] = n + 1
            assert not errors, errors
    digest = hashlib.sha256(got).hexdigest()
    assert digest == DIGEST, (digest, "Rerun with --reference-dir to compare records")
    print(f"{len(items)} path, environment and URI cases passed")


if __name__ == "__main__":
    main()
