"""Compare configuration, ignore rules, attributes and filters with gix."""

import argparse
from collections import Counter
from hashlib import sha256
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from core_reference import compile_adapter

# Digests of what gix answers for the cases below.
EXPECTED = {
    "wild": "33bffb0becb8ffeef26b044af74d99a9f11a1841fd21ebd346a4444b6604983a",
    "config": "c59af6a562c83a7f0e79d72bc5d033206bb2185d6a060b3fd963308584b63f05",
    "ignore": "f1cfae2c3ce5957b3caa9d02f2a0522c5808e91dac38f441a0912ee5dd92a8b9",
    "attributes": "49286a59e8657a5179e7f4b6a514966de99e6d84aa05f8571d8bf5e27e08d397",
    "filters": "1be7e5e0a6146dc37fcbb053354268a3b9b31ae70cc78c4d3a20e3dec0940ef2",
}
REFERENCE = r"""
use gix::bstr::{BStr, ByteSlice};
use gix::sec::{Trust, trust::DefaultForLevel};
use gix_glob::wildmatch::Mode;
use gix_worktree::stack::state::{attributes, ignore};
use std::error::Error;
use std::io::{self, Read, Write};
use std::path::Path;

type Failure = Box<dyn Error>;

fn open(dir: &str, trust: Trust) -> Result<gix::Repository, gix::open::Error> {
    let options = gix::open::Options::default()
        .permissions(gix::open::Permissions::default_for_level(trust))
        .open_path_as_is(true)
        .with(trust);
    Ok(gix::ThreadSafeRepository::open_opts(dir, options)?.to_thread_local())
}

fn wild(input: &[u8], out: &mut Vec<u8>) {
    let parts: Vec<_> = input.split(|c| *c == 0).collect();
    for test in parts.chunks_exact(3) {
        let flags = test[0][0] - b'0';
        let mut mode = Mode::empty();
        mode.set(Mode::NO_MATCH_SLASH_LITERAL, flags & 1 != 0);
        mode.set(Mode::IGNORE_CASE, flags & 2 != 0);
        out.push(b'0' + u8::from(gix_glob::wildmatch(test[1].into(), test[2].into(), mode)));
    }
}

fn config(dir: &str, trusted: bool, out: &mut Vec<u8>) -> Result<(), Failure> {
    let repo = open(dir, if trusted { Trust::Full } else { Trust::Reduced })?;
    let snapshot = repo.config_snapshot();
    for s in snapshot.plumbing().sections() {
        if matches!(s.meta().source, gix::config::Source::EnvOverride) {
            continue;
        }
        let name = s.header().subsection_name();
        write!(out, "[{}]{}", s.header().name(), if name.is_some() { "+" } else { "-" })?;
        out.extend_from_slice(name.unwrap_or_default());
        out.extend_from_slice(if gix::config::section::is_trusted(s.meta()) { b" trusted\n" } else { b"\n" });
        for key in s.value_names() {
            write!(out, "{key}")?;
            if let Some(Some(value)) = s.value_implicit(&key.to_string()) {
                out.push(b'=');
                out.extend_from_slice(&value);
                out.push(0);
            }
            out.push(b'\n');
        }
    }
    Ok(())
}

fn rules(kind: &str, dir: &str, input: &[u8], out: &mut Vec<u8>) -> Result<(), Failure> {
    let repo = open(&format!("{dir}/.git"), Trust::Full)?;
    let index = repo.index_or_empty()?;
    let mut stack = repo.attributes(
        &index,
        attributes::Source::WorktreeThenIdMapping,
        ignore::Source::WorktreeThenIdMappingIfNotSkipped,
        None,
    )?;
    // Like the filter pipeline, start without any known name.
    let mut found = gix_attributes::search::Outcome::default();
    let names = ["crlf", "ident", "filter", "eol", "text", "working-tree-encoding", "diff"];
    found.initialize_with_selection(&Default::default(), names);
    for file in input.split(|c| *c == 0).filter(|file| !file.is_empty()) {
        if kind == "ignore" {
            let mode = if file[0] == b'd' { gix_index::entry::Mode::DIR } else { gix_index::entry::Mode::FILE };
            let path: &BStr = file[1..].into();
            out.push(b'0' + u8::from(stack.at_entry(path, Some(mode))?.is_excluded()));
            continue;
        }
        let path: &BStr = file.into();
        stack.at_entry(path, None)?.matching_attributes(&mut found);
        for m in found.iter_selected() {
            match m.assignment.state {
                gix_attributes::StateRef::Set => out.push(b'+'),
                gix_attributes::StateRef::Unset => out.push(b'-'),
                gix_attributes::StateRef::Unspecified => out.push(b'!'),
                gix_attributes::StateRef::Value(v) => {
                    out.push(b'=');
                    out.extend_from_slice(v.as_bstr());
                }
            }
        }
        out.push(0);
    }
    Ok(())
}

fn convert(
    pipeline: &mut gix::filter::Pipeline<'_>,
    index: &gix_index::State,
    way: &str,
    name: &str,
    data: &[u8],
) -> Result<Vec<u8>, Failure> {
    let mut made = Vec::new();
    if way == "c" {
        pipeline.convert_to_git(data, Path::new(name), index)?.read_to_end(&mut made)?;
    } else {
        pipeline
            .convert_to_worktree(data, name.into(), gix_filter::driver::apply::Delay::Forbid)?
            .read_to_end(&mut made)?;
    }
    Ok(made)
}

fn filters(dir: &str, input: &str, out: &mut Vec<u8>) -> Result<(), Failure> {
    let repo = open(&format!("{dir}/.git"), Trust::Full)?;
    let (mut pipeline, index) = repo.filter_pipeline(None)?;
    for line in input.lines() {
        let part: Vec<_> = line.split('\t').collect();
        let data: Vec<u8> = (0..part[2].len() / 2)
            .map(|i| u8::from_str_radix(&part[2][2 * i..2 * i + 2], 16).unwrap())
            .collect();
        match convert(&mut pipeline, &index, part[0], part[1], &data) {
            Ok(made) => {
                for c in made {
                    write!(out, "{c:02x}")?;
                }
            }
            Err(e) => {
                write!(out, "error {e}")?;
                // gx review shows the cause as well.
                if let Some(cause) = e.source().filter(|_| e.to_string().starts_with("Input was not")) {
                    write!(out, ": {cause}")?;
                }
            }
        }
        out.push(b'\n');
    }
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut input = Vec::new();
    io::stdin().read_to_end(&mut input).unwrap();
    let mut out = Vec::new();
    let result = match args[1].as_str() {
        "wild" => Ok(wild(&input, &mut out)),
        "config" => config(&args[3], args.len() > 5, &mut out),
        "filters" => filters(&args[2], input.to_str().unwrap(), &mut out),
        kind => rules(kind, &args[2], &input, &mut out),
    };
    if result.is_err() {
        out = b"error\n".to_vec();
    }
    io::stdout().write_all(&out).unwrap();
}
"""

# A long-running filter. Its argument selects how it departs from Git's
# protocol.
SERVER = r"""
import sys

mode = sys.argv[1]
src, dst = sys.stdin.buffer, sys.stdout.buffer


def packet():
    head = src.read(4)
    if len(head) < 4:
        sys.exit()
    return src.read(int(head, 16) - 4) if head != b"0000" else None


def packets():
    return list(iter(packet, None))


def send(*lines):
    for line in lines:
        dst.write(b"%04x" % (len(line) + 4) + line)


def flush():
    dst.write(b"0000")
    dst.flush()


packets()
send(b"git-filter-server\n", b"version=3\n" if mode == "version" else b"version=2\n")
flush()
packets()
if mode != "noclean":
    send(b"capability=clean\n")
send(b"capability=smudge\n")
flush()
count = 0
while True:
    packets()
    data = b"".join(packets()).swapcase()
    count += 1
    if mode == "kill" and count == 3:
        sys.exit()
    if mode in ("abort", "error", "weird") and count % 3 == 0:
        send(b"status=" + mode.encode())
        flush()
        continue
    send(b"status=success\n")
    flush()
    data *= 30000 if mode == "big" else 1
    for i in range(0, len(data), 65516):
        send(data[i:i + 65516])
    flush()
    if mode == "late" and count % 2:
        send(b"status=error")
    flush()
"""


def git(repo, *args, data=b""):
    return subprocess.run(["git", "-C", repo, *args], input=data, stdout=subprocess.PIPE, check=True).stdout


class Checker:
    """Run the same cases through both programs and collect the answers."""

    def __init__(self, root, binary, reference):
        self.root = root
        self.home = root / "home"
        self.binary = [binary, "--allow-files", "/", "--allow-env", "*", "--"]
        self.reference = reference
        self.env = dict(PATH=os.environ["PATH"], HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1", GIT_ATTR_NOSYSTEM="1")
        self.digests = {name: sha256() for name in EXPECTED}
        self.count = Counter()
        (self.home / ".config/git").mkdir(parents=True)

    def run(self, kind, args, data=b"", count=1, explain="", **env):
        cmd = [kind, *map(str, args)]
        env = self.env | env

        def output(program):
            done = subprocess.run([*program, *cmd], input=data, cwd=self.root, env=env, capture_output=True, timeout=30)
            return done.stdout, done.stderr.decode(errors="replace")

        actual, stderr = output(self.binary)
        assert not stderr, (cmd, stderr)
        if self.reference:
            expected, _ = output([self.reference])
            assert actual == expected, f"{cmd} {explain}\nexpected {expected!r}\ngot      {actual!r}"
        # The fixture has another path every time.
        self.digests[kind].update(actual.replace(os.fsencode(self.root), b"ROOT") + b"\0\0")
        self.count[kind] += count
        return actual


def check_wild(c):
    r = random.Random(1)
    patterns = [b"a", b"b", b"A", b"/", b"*", b"**", b"?", b"[", b"]", b"\\", b"-", b"!", b"^", b":", b".", b"Z", b" ",
                b"[:alpha:]", b"[:space:]", b"[:upper:]", b"[:x:]"]
    values = [b"a", b"b", b"A", b"/", b".", b"Z", b" ", b"[", b"\\", b"-", b"c", b":", b"]", b"*"]
    count = 100_000
    data = b"".join(b"%d\0%s\0%s\0" % (r.randrange(4), b"".join(r.choices(patterns, k=r.randrange(9))),
                                      b"".join(r.choices(values, k=r.randrange(8)))) for _ in range(count))
    assert c.run("wild", [], data, count).count(b"1") > 1000


SECTIONS = [
    "[core]", '[a "b"]', "[A.b]", '[remote "o"]', "[include]", '[includeIf "gitdir:ROOT/"]', '[includeIf "gitdir:repo/"]',
    '[includeIf "gitdir/i:REPO/.git"]', '[includeIf "onbranch:feat/"]', '[includeIf "onbranch:f*"]',
    '[includeIf "hasconfig:remote.*.url:http*/**"]', '[includeIf "gitdir:./"]', '[includeIf "gitdir:~/x"]', "[safe]",
    "[extensions]", '[x "a\\"b\\\\c"]', '[ "q"]', "[c.]", "[x-y.z.w]",
]
PATHS = ["url = http:/a/b", "path = inc1", "path=inc2", "path = ~/inc3", "path = ROOT/none", 'path = "inc4"']
VALUES = [
    "k = v ; c", "k", "k  ", 'k = "a ; b" c  # x', "k = a \\\n  b", 'k = \\t\\n\\b"x"', 'k = ""', 'k="\\"q\\""',
    "k = a\\\n", "k = a\\\n\n", "j k l = 3", "bare = false", "\t \n", "# comment", "; c", "", "worktree = ..", "k = a\r",
    "k = a\\\r\n b", "directory = *", "directory = ", "directory = ROOT/repo", "K-1 = 0", "k = a\\b\\b\\bz",
    'k = ""a""', 'k = "a" "b"', "repositoryformatversion = 1", "worktreeConfig = true", "[a]b=c", "[a]b", "[a] b c",
]
# Each of these makes the whole file unreadable.
BROKEN = ['k = "a', "k = \\x", "=", "9 = 1", 'a = "x\\', '[a "b"', "[a", "repositoryformatversion = 1k"]


def config_text(c, r, size):
    lines = []
    for _ in range(r.randrange(size + 1)):
        kind = r.choices([SECTIONS, PATHS, VALUES, BROKEN], [114, 36, 66, 1])[0]
        lines.append(r.choice(kind))
    text = "\n".join(lines) + r.choice(["\n", "\n", "\n", ""])
    return (r.choice(["", "", "", "", "\ufeff"]) + text.replace("ROOT", str(c.root))).encode()


def check_config(c):
    repo = c.root / "repo"
    git(c.root, "init", "-q", "-b", "feat/x", repo)
    dir, home = repo / ".git", c.home
    files = {
        home / ".gitconfig": 8, home / ".config/git/config": 4, dir / "inc1": 6, dir / "inc2": 6, home / "inc1": 4,
        home / "inc3": 6, home / "inc4": 4, dir / "config.worktree": 3,
    }
    for case in range(300):
        r = random.Random(case)
        (dir / "config").write_bytes(b"[core]\n" + config_text(c, r, 10))
        for file, size in files.items():
            file.unlink(missing_ok=True)
            if r.random() < 0.85:
                file.write_bytes(config_text(c, r, size))
        env = {}
        if r.random() < 0.3:
            env["GIT_CONFIG_COUNT"] = str(r.randrange(4))
            for i in range(int(env["GIT_CONFIG_COUNT"])):
                env[f"GIT_CONFIG_KEY_{i}"] = r.choice(["a.b.c", "a.k", "core.x", "include.path", "a.b.k", "x.y.z.w", "a"])
                env[f"GIT_CONFIG_VALUE_{i}"] = r.choice(["", "v", ' "q" ', str(home / "inc3"), "x"])
        if r.random() < 0.1:
            env["GIT_CONFIG_GLOBAL"] = str(home / "inc3")
        c.run("config", [dir, dir, "refs/heads/feat/x", *r.choice([[], ["trusted"]])], explain=case, **env)
    for file in files:
        file.unlink(missing_ok=True)
    shutil.rmtree(repo)


PATTERNS = [
    "a", "b", "*", "*.txt", "foo", "foo.txt", "a/b", "a/*", "**/b", "a/**", "/b", "/a", "b/", "a/b/", "?", "[ab]", "[!a]*",
    "**", "a/**/c", "*/b", "x\\ y", "x y", "\\#h", "\\!n", "fo*", "*o", "f*.txt", "/*", "*/", "c/", "A", "FOO", "**/", "/",
    "a//b", "b  ", "b\\ ", "b \\", "é", "[[:upper:]]",
]
ATTRIBUTES = [
    "text", "text=auto", "eol=lf", "eol=crlf", "binary", "m1", "m2", "filter=f", "filter", "crlf", "crlf=input", "ident",
    "diff", "diff=x", "other", "other=v", "working-tree-encoding=UTF-16", "diff=", "m1=x", "b@d",
]


def pattern(r):
    if r.random() < 0.5:
        return r.choice(PATTERNS)
    atoms = ["a", "b", "c", "*", "?", "**", ".txt", "o"]
    return "/".join("".join(r.choices(atoms, k=r.randint(1, 3))) for _ in range(r.randint(1, 3))) + r.choice(["", "", "/"])


def ignore_text(r):
    lines = []
    for _ in range(r.randrange(5)):
        odd = ["#x", "$a", "\\$a", "!$a", " a", "\t", "", "\\", "a\\"]
        lines.append(r.choice(odd) if r.random() < 0.05 else r.choice(["", "", "!"]) + pattern(r))
    end = r.choice(["\n", "\n", "\n", "\r\n"])
    return r.choice(["", "", "", "\ufeff"]) + end.join(lines) + r.choice(["", end])


def attribute_text(r):
    lines = []
    for _ in range(r.randrange(6)):
        if r.random() < 0.05:
            lines.append(r.choice(["#x", "", " ", '"', "\xa0a text", "a\u2003text", '"a\\q" text']))
            continue
        name = pattern(r).replace("x y", '"x y"')
        if r.random() < 0.1:
            name = '"' + name.replace('"', "") + r.choice(['"', '\\101"', '\\n"', ""])
        if r.random() < 0.05:
            name = "!" + name
        if r.random() < 0.15:
            name = "[attr]" + r.choice(["binary", "m1", "m2", "text", "-x", "x y", "m=3"])
        states = [r.choice(["", "", "", "-", "!"]) + r.choice(ATTRIBUTES) for _ in range(r.randrange(5))]
        lines.append(r.choice(["", "", "", " ", "\t"]) + name + r.choice([" ", "\t", "  "]) + r.choice([" ", "\t", " \r"]).join(states))
    return r.choice(["", "", "", "\ufeff"]) + "\n".join(lines) + r.choice(["", "\n"])


def check_rules(c, kind, name, text):
    repo = c.root / "repo"
    git(c.root, "init", "-q", repo)
    dirs = ["", "a", "b", "a/b", "a/b/c", "B", "a/x y"]
    names = ["a", "b", "c", "B", "foo", "foo.txt", "x y", ".gitignore", "#h", "!n", "b.txt", "é"]
    shared = [repo / ".git/info" / ("exclude" if kind == "ignore" else kind), c.home / ".config/git" / kind]
    for file in [repo / d / name for d in dirs] + shared:
        file.parent.mkdir(parents=True, exist_ok=True)
    for case in range(200):
        r = random.Random(case)
        for file in [repo / d / name for d in dirs] + shared:
            file.unlink(missing_ok=True)
            if r.random() < 0.45:
                file.write_bytes(text(r).encode())
        (repo / ".git/config").write_text("[core]\n" + r.choice(["", "", "ignorecase=true\n"])
                                          + r.choice(["", "", "", "[gitoxide]\nparsePrecious=true\n"]))
        paths = sorted("/".join(filter(None, [r.choice([*dirs, "a/b/zz"]), r.choice(names)])) for _ in range(60))
        if kind == "ignore":
            paths = [r.choice("df") + path for path in paths]
        c.run(kind, [repo], "\0".join(paths).encode(), len(paths), case)
    for file in shared:
        file.unlink(missing_ok=True)
    shutil.rmtree(repo)


CONVERSIONS = [
    "text", "-text", "text=auto", "text=input", "text=x", "!text", "crlf", "-crlf", "crlf=input", "crlf=auto", "eol=lf",
    "eol=crlf", "eol=x", "eol", "ident", "-ident", "ident=x", "working-tree-encoding", "-working-tree-encoding", "binary",
]
ENCODINGS = [
    "UTF-16", "UTF-16LE", "utf-16be", "UTF-8", "utf8", "shift_jis", "Shift_JIS", "iso-8859-1", "windows-1252", "gbk",
    "euc-kr", "bogus", "latin1", "iso-2022-jp", "big5", "koi8-r", "utf-16le", "UTF-32", "replacement",
]
# All of them read their input, because it depends on timing how others fail.
COMMANDS = [
    "tr a-y b-z", "cat", "sed s/a/%f/", "cat >/dev/null; echo %f", "cat >/dev/null", "cat; false", "missing",
    "cat >/dev/null; echo ${GIT_DIR#$GIT_WORK_TREE} $GIT_NO_REPLACE_OBJECTS", "head -c 3; cat >/dev/null", "/bin/cat",
]
MODES = ["ok", "noclean", "abort", "weird", "error", "late", "kill", "version", "big"]


def filter_data(r):
    if r.random() < 0.15:
        return r.randbytes(r.randrange(60))
    atoms = [b"a", b"\r\n", b"\n", b"\r", b"$Id$", b"$Id: x$", b"$Id:", b"$", b"\0", b"\x01", b"\t", b"text ", b"\x1b", b"\x7f",
             "é".encode(), "日本".encode(), "日".encode("shift_jis"), "€".encode(), b"\xff\xfe", b"\xfe\xff", b"\xe9", "😀".encode()]
    data = b"".join(r.choices(r.sample(atoms, r.randrange(1, 6)), k=r.randrange(1, 14)))
    if r.random() < 0.15:
        try:
            return data.decode().encode(r.choice(["utf-16", "utf-16le", "utf-16be", "shift_jis", "gbk", "big5"]))
        except UnicodeError:
            pass
    return data


def filter_config(c, r):
    options = {
        "autocrlf": ["true", "false", "input", "bad", "1"],
        "eol": ["lf", "crlf", "native", "LF", "crlf"],
        "safecrlf": ["true", "false", "warn", "bad", "WARN"],
        "checkRoundtripEncoding": ["utf-16,shift_jis", "gbk, latin1", "", "nope", "UTF-16 big5", "utf-8", "UTF-16LE UTF-16BE"],
        "useReplaceRefs": ["true", "false"],
    }
    text = "[core]\n" + "".join(f"{key} = {r.choice(values)}\n" for key, values in options.items() if r.random() < 0.5)
    for name in "abcdef":
        if r.random() < 0.8:
            text += f"[filter {name!r}]\n".replace("'", '"')
            text += "".join(f'{key} = "{r.choice(COMMANDS)}"\n' for key in ["clean", "smudge"] if r.random() < 0.8)
            if r.random() < 0.3:
                text += f'process = "{c.root}/python -IS {c.root}/server.py {r.choice(MODES)}"\n'
            if r.random() < 0.4:
                text += f"required = {r.choice(['true', 'false', 'true', 'false', 'x'])}\n"
    return text


def check_filters(c):
    (c.root / "server.py").write_text(SERVER)
    # A name of the same form on every machine. Messages and choices contain it.
    (c.root / "python").symlink_to(sys.executable)
    repo = c.root / "repo"
    files = [f"f{i}" for i in range(5)] + ["it's!"]
    for case in range(120):
        r = random.Random(case)
        git(c.root, "init", "-q", repo)

        def attributes():
            choices = [*CONVERSIONS, *(f"filter={name}" for name in "abcdefg" * 2), *("working-tree-encoding=" + r.choice(ENCODINGS) for _ in range(3))]
            return " ".join(r.choices(choices, k=r.randrange(4)))

        everywhere = f"* {attributes()}\n" if r.random() < 0.4 else ""
        (repo / ".gitattributes").write_text(everywhere + "".join(f"{file} {attributes()}\n" for file in files))
        git(repo, "read-tree", "--empty")
        for file in files:
            if r.random() < 0.7:
                id = git(repo, "hash-object", "-w", "--no-filters", "--stdin", data=filter_data(r)).decode().strip()
                git(repo, "update-index", "--add", "--cacheinfo", f"100644,{id},{file}")
        text = filter_config(c, r)
        with (repo / ".git/config").open("a") as config:
            config.write(text)
        requests = [f"{r.choice('cs')}\t{r.choice(files)}\t{filter_data(r).hex()}\n" for _ in range(30)]
        c.run("filters", [repo], "".join(requests).encode(), len(requests), f"{case}\n{text}")
        shutil.rmtree(repo)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_git")
    parser.add_argument("--reference-dir", type=Path, help="directory with Helix's compiled dependencies")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        reference = None
        if args.reference_dir:
            libraries = ["gix", "gix_attributes", "gix_filter", "gix_glob", "gix_index", "gix_worktree"]
            reference = compile_adapter(args.reference_dir.resolve(), root, "library", REFERENCE, libraries)
        os.environ.update(HOME=str(root / "home"), GIT_CONFIG_NOSYSTEM="1")
        c = Checker(root, args.binary.resolve(), reference)
        check_wild(c)
        check_config(c)
        check_rules(c, "ignore", ".gitignore", ignore_text)
        check_rules(c, "attributes", ".gitattributes", attribute_text)
        check_filters(c)
        digests = {name: digest.hexdigest() for name, digest in c.digests.items()}
        assert digests == EXPECTED, digests
        print(", ".join(f"{count} {name}" for name, count in c.count.items()), "cases answered like gix")


if __name__ == "__main__":
    main()
