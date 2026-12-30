#!/usr/bin/env python3
"""Compare filename, shebang and language ID lookup with Helix's syntax loader."""
import argparse
import hashlib
import json
from pathlib import Path
import random
import re
import subprocess
from tempfile import TemporaryDirectory
import tomllib

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use std::{io::{self, Read, Write}, path::Path};
use helix_core::RopeSlice;

fn main() -> io::Result<()> {
    use helix_loader::{config::default_lang_config, merge_toml_values};
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let (loader, rows) = if let Some(data) = input.strip_prefix('c') {
        let (source, rows) = data.split_once('\0').unwrap();
        let data = merge_toml_values(default_lang_config(), toml::from_str(source).unwrap(), 3);
        (helix_core::syntax::Loader::new(data.try_into().unwrap()).unwrap(), rows)
    } else {
        (helix_core::config::default_lang_loader(), input.as_str())
    };
    let mut out = io::BufWriter::new(io::stdout().lock());
    for row in rows.split_terminator('\0') {
        let (name, text) = row[1..].split_once('\x1f').unwrap();
        let id = match row.as_bytes()[0] {
            b'n' => loader.language_for_name(name),
            b's' => loader.language_for_scope(name),
            _ => loader.language_for_filename(Path::new(name))
                       .or_else(|| loader.language_for_shebang(RopeSlice::from(text))),
        };
        let name = id.map(|id| loader.language(id).config().language_id.as_str());
        writeln!(out,"{}",name.unwrap_or("?"))?;
    }
    Ok(())
}
"""


def expand(pattern, last, nested):
    """Build matching paths for the glob constructs in languages.toml."""
    pattern = re.sub(r"\{([^{}]*)\}", lambda m: m[1].split(",")[-int(last)], pattern)
    pattern = re.sub(r"\[([^\]]*)\]", lambda m: m[1][-int(last)], pattern)
    pattern = pattern.replace("**/", "one/two/" if nested else "")
    return pattern.replace("*", "file" if nested else "x").replace("?", "x")


def filenames(languages):
    rng = random.Random(8022)
    for lang in languages:
        for ft in lang.get("file-types", []):
            if isinstance(ft, str):
                paths = [f"example.{ft}", f".{ft}", f"λ.β.{ft}", f"a.{ft.upper()}", ft]
            else:
                paths = [expand(ft["glob"], last, nested)
                         for last in [False, True] for nested in [False, True]]
            for path in dict.fromkeys(paths):
                yield "f", path, ""
                yield "f", "/" + path.lstrip("/"), ""
                yield "f", "/tmp/dev/" + path, "#!/usr/bin/env " + rng.choice(["python", "sh", "ruby"])
                yield "f", "lib/α/" + path, ""
    for path in ("", ".", "..", ".rs", "a..rs", "...rs", "a.rs.", "/tmp/name.rs/", "a.rs/.",
                 "a.rs/..", "a.rs//", "/tmp/.sh", "/tmp/.emacs", "lib/.git/config", "/app/BUILD",
                 "x/y/bash-completion/completions/dir/test", "bin/test.ts.d.ts", "src/sub/foo.rs.html"):
        yield "f", path, "#!/bin/sh\n"


def shebangs(languages):
    words = sorted({word for lang in languages for word in lang.get("shebangs", [])})
    for word in words + ["", "env", "not-known", "uv run", "1sh", "py.thon"]:
        for prefix in ("", " ", "/bin/", "/usr/bin/env ", "env ", "/usr/local/bin/env -S ",
                       "/bin/env -i -S --debug ", "/bin/env  -  ", "env -S ", "-x ", "C:\\bin\\",
                       "C:\\bin\\env  -S ", "/usr/bin/env /usr/bin/", "/usr/bin/env VAR=1 ",
                       "/usr/bin/env\u00a0", "\t", "\u2007", "\n", "/usr/bin/\n", "\r\n/opt/"):
            for suffix in ("", "\r\nnext", "3.11 -f\n", ".exe", "９", "\u2002more", "_test"):
                yield "f", "/tmp/program", "#!" + prefix + word + suffix
        for line in (" #!/bin/", "#!/usr/bin/other ", "#!", "#!\t/very/long/" + "p" * 2048 + "/"):
            yield "f", "/tmp/code", line + word + "\n"
        yield "f", "/usr/bin/program.rs", "#!" + word + "\n"


def names(languages):
    for lang in languages:
        for name in (lang["name"], lang["name"].upper(), lang["scope"], lang["scope"] + ":extra"):
            yield "n", name, ""
            yield "s", name, ""


def overlays():
    # Keep several patterns that can match the same path, including
    # collisions between literal names, suffixes and unanchored globs.
    rules = [
        ("ordered", ["vl", "vh"], ["variant"], [
            "vlname", "*.vx", "**/src/**/*.{vl,vx}", "*/.conf.d/*.cfg",
            ".hidden", "/abs/**/priority.vl", "tool*pack", "*{nested,{a,b}}.vh",
            "x?path*", "final*", "*prefix.vp", "*/", "trailing-directory/**",
            "*s[xy]s", "test/*/root/**/special.*", "*[xX]tail", "t*",
        ]),
        ("later", ["vl"], ["variant"], [
            "vlnam*", "*.vx", "*/bin/vlname", "src/**/*.vl", "{x,y}path*",
            "/abs/priority.vl", "*.vp", "priority.vl", "*.cfg", "*/test/*/special.*",
            "*.vh", "*prefix.vp", "other*", "toolpack", "*.hidden", "*p",
        ]),
        ("odd", ["", "one\ntwo", "three\n", "\nfour"], ["fake\nsplit", "λscript", "unusual"], [
            "", "special\nname", "multiline*\n**", "x\n", "\nplain",
            r"literal\*.rs", r"bracket\[.v", "**/hello*.vh", "/abs/a?b/space *",
            "typescript/[a-z]/**/file.ts", "λ*?.β", "*λv", "Z*.vp",
        ]),
    ]
    text = ""
    for name, extensions, interpreters, globs in rules:
        patterns = [json.dumps(word, ensure_ascii=False) for word in extensions]
        patterns.extend("{glob=" + json.dumps(pattern, ensure_ascii=False) + "}" for pattern in globs)
        text += (f"[[language]]\nname='{name}'\nscope='source.{name}'\n"
                 f"file-types=[{','.join(patterns)}]\nshebangs={json.dumps(interpreters, ensure_ascii=False)}\n")
    return text


def configured(languages):
    paths = [
        "", ".", "..", ".rs", "a..", "...", ".hidden", "doc.", "doc./.", "doc./..", "doc.//",
        "file.one\ntwo", "file.one", "file.two", "file.three", "file.three\n", "file.\nfour",
        ".\nfour", "z.four", "special\nname", "special", "name", "multiline-whatever\nfile",
        "x\n", "x", "\nplain", "plain", "anything", "plain.a", "test/toolpack", "a/.v",
        "literal*.rs", "literal.rs", "bracket[.v", "abs/a b/space 42", "abs/aβb/space x",
        "typescript/z/test/file.ts", "typescript/a/file.ts", "λβz.β", "λβ.β", "xλv",
        "vlname", "vlnames", "bin/vlname", "sub/file.vl", "file.vx", "src/vlname",
        "src/sub/file.vl", "src/sub/file.vx", "test/vlname/root/special.rs",
        "test/a/b/root/abc/special.h", ".conf.d/a.cfg", ".conf.d/sub/b.cfg",
        "abs/priority.vl", "priority.vl", "tool-other-pack", "a.vh", "hello-world.vh",
        "nested.vh", "x-path", "xpath", "xpath/tp", "x123path-x", "y-path",
        "final", "final/output", "xprefix.vp", "Zprefix.vp", "Z.vp", "a.vp", "z.sys",
        "trailing-directory/", "trailing-directory/my/path", "other", "other/file.",
        "otherp", "zXtail", "zxtail", "short/", "tp", "tmp/sub/f.rs", "script.h",
    ]
    for path in paths:
        for folder in ("", "/", "./", "/tmp/dev/", "/tmp/.conf.d/", "/tmp/dev/src/", "lib/α/"):
            for extra in ("", "/", "/.", "/again"):
                for shebang in ("", "#!/bin/variant\n"):
                    yield "f", folder + path + extra, shebang
    for word in ("variant", "fake", "split", "λscript", "unusual", "python"):
        for prefix in ("", "/usr/bin/", "/usr/bin/env "):
            yield "f", "/usr/bin/run", "#!" + prefix + word + "\n"
    for name in ("ordered", "later", "odd"):
        yield "n", name, ""
        yield "s", "source." + name, ""


SUITES = (
    (configured, "9415a63fc92b53f75b6bf70676577a01ceaf6c854f261e1e15618878b1ff968e"),
    (filenames, "a090b6eb259019d218e3be1a034db260200e9643af64a342e3ce7a000d296137"),
    (shebangs, "37bbb5d007b3acb093d922da9ed2db7fd98f36c1a3269bdd2c3ca9042858ddb9"),
    (names, "abd2dae3cf9276a4615236125524724af9716bf03eba126f8fef67c1a784cc98"),
)


def verify(binary, reference):
    with (ROOT / "languages.toml").open("rb") as f:
        languages = tomllib.load(f)["language"]
    for suite, digest in SUITES:
        cases = list(suite(languages))
        data = b"".join((mode + name + "\x1f" + text + "\0").encode() for mode, name, text in cases)
        if suite is configured:
            data = b"c" + overlays().encode() + b"\0" + data
        expected = subprocess.check_output([reference], input=data) if reference else None
        for loader in ("generated", "runtime"):
            actual = subprocess.check_output([binary, "--", loader], input=data)
            if expected is not None and actual != expected:
                for case, want, got in zip(cases, expected.splitlines(), actual.splitlines(), strict=True):
                    if want != got:
                        raise AssertionError((suite.__name__, loader, case, want, got))
            checksum = hashlib.sha256(data + b"\1" + actual).hexdigest()
            assert checksum == digest, (suite.__name__, loader, checksum)
            expected = actual
        print(f"{len(cases)} {suite.__name__} cases passed with generated and runtime profiles")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_languages")
    parser.add_argument("--reference-dir", type=Path, help="debug/deps from the reference editor")
    args = parser.parse_args()
    with TemporaryDirectory() as work:
        ref = None
        if args.reference_dir:
            ref = compile_adapter(args.reference_dir.resolve(), Path(work),
                                  "language_reference", REFERENCE, ["helix_core", "helix_loader", "toml"])
        verify(args.binary, ref)


if __name__ == "__main__":
    main()
