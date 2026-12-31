"""Read Git repositories without the git command and compare the results.

Expected objects, trees and indexes come from the git command and zlib.
With --reference-dir, Helix's own provider supplies the branch and the
baseline of each file in the discovery fixtures. Otherwise the table in
this file does, which was checked against that provider.
"""

import argparse
import hashlib
import os
from pathlib import Path
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
from core_reference import compile_adapter

BINARY = ROOT / "build/test_store"
TIMEOUT = 30
REFERENCE = r"""
use helix_vcs::DiffProviderRegistry;
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;

fn field(out: &mut impl Write, value: Option<&[u8]>) -> io::Result<()> {
    out.write_all(&value.map_or(u32::MAX, |v| v.len() as u32).to_le_bytes())?;
    out.write_all(value.unwrap_or_default())
}

fn main() -> io::Result<()> {
    let registry = DiffProviderRegistry::default();
    let mut names = Vec::new();
    io::stdin().read_to_end(&mut names)?;
    let mut out = io::stdout().lock();
    for name in names.split(|b| *b == 0).filter(|name| !name.is_empty()) {
        let path = std::path::Path::new(std::ffi::OsStr::from_bytes(name));
        for trust in [false, true] {
            let head = registry.get_current_head_name(path, trust).map(|name| name.load().to_string());
            field(&mut out, head.as_ref().map(|name| name.as_bytes()))?;
            field(&mut out, registry.get_diff_base(path, trust).as_deref())?;
        }
    }
    out.flush()
}
"""


class Fixture:
    def __init__(self, root):
        self.root = root
        self.env = dict(
            PATH=os.environ["PATH"], HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "home"),
            GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="Fixture", GIT_AUTHOR_EMAIL="fixture@example.org",
            GIT_COMMITTER_NAME="Fixture", GIT_COMMITTER_EMAIL="fixture@example.org",
            GIT_AUTHOR_DATE="1700000000 +0000", GIT_COMMITTER_DATE="1700000000 +0000",
        )
        (root / "home").mkdir()
        (root / "home/.gitconfig").write_text(
            "[init]\ndefaultBranch = main\n[maintenance]\nauto = false\n[gc]\nauto = 0\n"
            "[protocol \"file\"]\nallow = always\n[advice]\ndetachedHead = false\n"
        )

    def git(self, repo, *args, data=b"", check=True, **env):
        done = subprocess.run(["git", *args], cwd=repo, env={**self.env, **env}, input=data, capture_output=True)
        if check and done.returncode:
            raise AssertionError((args, done.stderr))
        return done.stdout

    def init(self, name, *options):
        repo = self.root / name
        self.git(self.root, "init", "-q", *options, repo)
        return repo

    def commit(self, repo, files, message="commit"):
        for name, data in files.items():
            path = repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-qm", message)
        return self.git(repo, "rev-parse", "HEAD").decode().strip()

    def store(self, *args, data=b"", check=True):
        done = subprocess.run([BINARY, "--allow-files", "/", "--allow-env", "*", "--", *map(str, args)],
                              env=self.env, input=data, capture_output=True, timeout=TIMEOUT)
        if check:
            # A runtime trap would exit with an error.
            assert done.returncode == 0, (args, done.returncode, done.stderr[-500:])
        return done


# --- zlib streams ---------------------------------------------------------

def check_streams(fx, rng):
    """Damaged streams must end like in zlib and never exceed their size."""
    text = (ROOT / "src/git/inflate.goose").read_bytes()
    noise = rng.randbytes(70000)
    file = fx.root / "stream"
    counts = {}
    for _ in range(300):
        size = rng.choice([0, 1, 5, 300, 3000, len(text), 70000])
        source = noise if size == 70000 else text
        at = rng.randrange(len(source) - size + 1)
        plain = source[at:at + size]
        packer = zlib.compressobj(rng.choice([0, 1, 6, 9]), zlib.DEFLATED, 15, rng.choice([1, 8]), rng.randrange(5))
        data = bytearray(packer.compress(plain) + packer.flush())
        damage = rng.randrange(4)
        if damage == 0:
            del data[rng.randrange(len(data) + 1):]
        elif damage == 1:
            for _ in range(rng.randrange(1, 4)):
                data[rng.randrange(len(data))] ^= 1 << rng.randrange(8)
        elif damage == 2:
            data[rng.randrange(min(len(data), 60))] = rng.randrange(256)
        size = max(0, size + rng.choice([0, 0, 0, -1, 1]))
        file.write_bytes(data)
        done = fx.store("inflate", file, size)
        status = done.stderr.split()[1].decode().rpartition(".")[2]
        reader = zlib.decompressobj()
        try:
            expected = reader.decompress(bytes(data), size + 1)
        except zlib.error:
            # The output can be complete before the damaged part.
            assert status in ("Corrupt", "Full", "Truncated"), status
            counts["damaged"] = counts.get("damaged", 0) + 1
            continue
        if reader.eof and len(expected) <= size:
            assert status == "End" and done.stdout == expected, (status, size)
        elif len(expected) > size:
            assert status == "Full" and done.stdout == expected[:size], (status, size)
        else:
            assert status != "End" and expected.startswith(done.stdout[:len(expected)]), status
        counts[status] = counts.get(status, 0) + 1
    print("zlib streams", counts)


# --- objects ----------------------------------------------------------------

def object_store(repo):
    return repo / ".git" if (repo / ".git").exists() else repo


def check_objects(fx, repo, size, label, count=0):
    ids = fx.git(repo, "cat-file", "--batch-all-objects", "--batch-check=%(objectname)")
    missing = b"12" * size
    ids += missing + b"\n"
    expected = fx.git(repo, "cat-file", "--batch", data=ids)
    actual = fx.store("objects", object_store(repo), size, data=ids).stdout
    assert actual == expected, (label, len(actual), len(expected))
    assert ids.count(b"\n") > count
    return ids.count(b"\n")


def history(fx, rng, repo):
    """Objects of all kinds and many versions of the same files."""
    lines = [f"line {i} {rng.random()}\n" for i in range(400)]
    commits = []
    for version in range(60):
        lines[rng.randrange(len(lines))] = f"changed in {version}\n"
        lines.insert(rng.randrange(len(lines)), f"added in {version}\n")
        files = {"deep/er/file.txt": "".join(lines).encode(), f"many/{version}": b"%d\n" % version}
        if version == 0:
            files |= {"empty": b"", "one": b"\n", "noise": rng.randbytes(300_000), "zeros": bytes(5_000_000)}
        commits.append(files)
    for files in commits:
        for name, data in files.items():
            path = repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        fx.git(repo, "add", "-A")
        fx.git(repo, "commit", "-qm", "version")
    fx.git(repo, "tag", "-am", "tag", "v1")
    fx.git(repo, "tag", "-am", "tag of a tag", "v2", "v1")


def check_packs(fx, rng, size):
    form = "sha256" if size == 32 else "sha1"
    repo = fx.init("objects-" + form, "--object-format=" + form)
    history(fx, rng, repo)
    total = check_objects(fx, repo, size, "loose", 200)
    fx.git(repo, "repack", "-adfq", "--depth=200", "--window=60")
    chain = fx.git(repo, "verify-pack", "-v", *(repo / ".git/objects/pack").glob("*.idx"))
    assert re.search(rb"chain length = \d\d", chain), chain[-300:]
    total += check_objects(fx, repo, size, "offset deltas")

    # Shared, nested and quoted alternates. The nested ones use names that
    # gix resolves from the first store.
    borrower = fx.init(f"borrow \"{form}", "--object-format=" + form)
    (borrower / ".git/objects/info/alternates").write_text(
        f"# comment\n\n\"{repo}/.g\\151t/objects\"\n")
    total += check_objects(fx, borrower, size, "alternate")
    second = fx.init("second-" + form, "--object-format=" + form)
    (second / ".git/objects/info/alternates").write_text(f"../../../{borrower.name}/.git/objects")
    fx.commit(second, {"own": b"own object\n"})
    total += check_objects(fx, second, size, "nested alternate")

    pack = next((repo / ".git/objects/pack").glob("*.pack"))
    other = fx.init("indexes-" + form, "--object-format=" + form)
    copy = other / ".git/objects/pack/pack-copy.pack"
    for options in (["--index-version=1"], ["--index-version=2"], ["--index-version=2,0x40"]):
        copy.unlink(missing_ok=True)
        shutil.copyfile(pack, copy)
        index = copy.with_suffix(".idx")
        index.unlink(missing_ok=True)
        fx.git(other, "index-pack", *options, "-o", index, copy)
        total += check_objects(fx, other, size, options)

    fx.git(repo, "-c", "repack.useDeltaBaseOffset=false", "repack", "-adfq", "--depth=50")
    total += check_objects(fx, repo, size, "name deltas")
    for i in range(4):
        fx.commit(repo, {f"more/{i}": b"%d" % i * 1000, "deep/er/file.txt": b"new %d\n" % i})
        fx.git(repo, "repack", "-dq")
    total += check_objects(fx, repo, size, "several packs")
    fx.git(repo, "multi-pack-index", "write")
    fx.commit(repo, {"after": b"after\n"})
    fx.git(repo, "repack", "-dq")
    total += check_objects(fx, repo, size, "multi-pack index")
    (repo / ".git/objects/pack/multi-pack-index").write_bytes(b"MIDX\1\1\4\0" + bytes(1200))
    total += check_objects(fx, repo, size, "damaged multi-pack index")
    (repo / ".git/objects/pack/multi-pack-index").unlink()
    print(f"{total} {form} objects")
    return repo


def entry(kind, size, data, base=b""):
    """One pack entry with a canonical header."""
    head = bytearray([kind << 4 | size & 15])
    size >>= 4
    while size:
        head[-1] |= 128
        head.append(size & 127)
        size >>= 7
    return bytes(head) + base + data


def distance(value):
    out = [value & 127]
    while value := value >> 7:
        value -= 1
        out.append(value & 127 | 128)
    return bytes(reversed(out))


def varint(value):
    out = b""
    while value > 127:
        out += bytes([value & 127 | 128])
        value >>= 7
    return out + bytes([value])


def write_pack(directory, name, entries):
    """entries maps 20-byte names to encoded pack entries."""
    data = b"PACK" + struct.pack(">II", 2, len(entries))
    offsets = {}
    for oid, raw in entries.items():
        offsets[oid] = len(data)
        data += raw(len(data), offsets) if callable(raw) else raw
    data += hashlib.sha1(data).digest()
    names = sorted(entries)
    index = b"\xfftOc" + struct.pack(">I", 2)
    for first in range(256):
        index += struct.pack(">I", sum(oid[0] <= first for oid in names))
    index += b"".join(names) + bytes(4 * len(names))
    index += b"".join(struct.pack(">I", offsets[oid]) for oid in names)
    index += data[-20:]
    index += hashlib.sha1(index).digest()
    directory.mkdir(parents=True, exist_ok=True)
    (directory / f"{name}.pack").write_bytes(data)
    (directory / f"{name}.idx").write_bytes(index)


def check_hostile(fx):
    """Packs that git would never write must fail quickly."""
    repo = fx.init("hostile")
    a, b, c = (bytes([i]) * 20 for i in (1, 2, 3))
    copy = b"\x03\x03\x90\x03"  # copy three bytes of three
    text = entry(3, 3, zlib.compress(b"abc"))
    big = 1 << 40
    cases = {
        "sound": ({a: text, b: entry(7, len(copy), zlib.compress(copy), a)}, b, b"abc"),
        "self": ({a: entry(7, len(copy), zlib.compress(copy), a)}, a, None),
        "cycle": ({a: entry(7, len(copy), zlib.compress(copy), b), b: entry(7, len(copy), zlib.compress(copy), c),
                   c: entry(7, len(copy), zlib.compress(copy), a)}, a, None),
        "lost base": ({a: entry(7, len(copy), zlib.compress(copy), b)}, a, None),
        "huge": ({a: entry(3, big, zlib.compress(b"abc"))}, a, None),
        "short": ({a: entry(3, 4, zlib.compress(b"abc"))}, a, None),
        "long": ({a: entry(3, 2, zlib.compress(b"abc"))}, a, None),
        "type 5": ({a: entry(5, 3, zlib.compress(b"abc"))}, a, None),
        "wrong base size": ({a: text, b: entry(7, 4, zlib.compress(b"\x04\x03\x90\x03"), a)}, b, None),
        "copy outside": ({a: text, b: entry(7, 5, zlib.compress(b"\x03\x03\x91\x01\x03"), a)}, b, None),
        "reserved": ({a: text, b: entry(7, 3, zlib.compress(b"\x03\x03\x00"), a)}, b, None),
        "cut insert": ({a: text, b: entry(7, 4, zlib.compress(b"\x03\x03\x03x"), a)}, b, None),
        "small result": ({a: text, b: entry(7, 4, zlib.compress(b"\x03\x04\x90\x03"), a)}, b, None),
        "large result": ({a: text, b: entry(7, 4, zlib.compress(b"\x03\x02\x90\x03"), a)}, b, None),
        "vast result": ({a: text, b: entry(7, 9, zlib.compress(b"\x03\xff\xff\xff\xff\xff\x7f\x90\x03"), a)}, b, None),
        "offset": ({a: text, b: lambda at, old: entry(6, len(copy), zlib.compress(copy), distance(at - old[a]))}, b, b"abc"),
        "before the pack": ({a: lambda at, old: entry(6, len(copy), zlib.compress(copy), distance(at + 5))}, a, None),
        "inside the header": ({a: lambda at, old: entry(6, len(copy), zlib.compress(copy), distance(at - 4))}, a, None),
        "zero distance": ({a: entry(6, len(copy), zlib.compress(copy), distance(0))}, a, None),
    }
    # A long chain is legal. Each delta doubles the previous object.
    double = {a: text}
    size = 3
    for i in range(16, 46):
        body = varint(size) + varint(2 * size)
        for _ in range(2):
            for start in range(0, size, 1 << 23):
                body += b"\xff" + struct.pack("<I", start) + struct.pack("<I", min(size - start, 1 << 23))[:3]
        double[bytes([i]) * 20] = entry(7, len(body), zlib.compress(body), bytes([i - 1]) * 20 if i > 16 else a)
        size *= 2
    cases["doubling"] = (double, bytes([45]) * 20, None)
    packs = repo / ".git/objects/pack"
    for name, (entries, oid, expected) in cases.items():
        shutil.rmtree(packs, ignore_errors=True)
        write_pack(packs, "pack-" + name, entries)
        out = fx.store("objects", repo / ".git", 20, data=oid.hex().encode() + b"\n").stdout
        want = b" broken\n" if expected is None else b" blob %d\n%s\n" % (len(expected), expected)
        assert out == oid.hex().encode() + want, (name, out[:200])
    shutil.rmtree(packs)

    loose = repo / ".git/objects/01"
    loose.mkdir(exist_ok=True)
    streams = {
        b"blob 3\0abc": b" blob 3\nabc\n", b"blob 3\0ab": None, b"blob 3\0abcd": None, b"blob 3": None, b"": None,
        b"blob -1\0": None, b"blub 3\0abc": None, b"blob 99999999999\0abc": None, b"blob  3\0abc": None,
        b"tree 0\0": b" tree 0\n\n", b"blob 100\0" + b"x" * 100: b" blob 100\n" + b"x" * 100 + b"\n",
        b"blob 100\0" + b"x" * 99: None,
        # gix ignores what follows a long object.
        b"blob 100\0" + b"x" * 101: b" blob 100\n" + b"x" * 100 + b"\n",
    }
    for plain, want in streams.items():
        (loose / ("01" * 19)).write_bytes(zlib.compress(plain) if plain else b"")
        out = fx.store("objects", repo / ".git", 20, data=a.hex().encode() + b"\n").stdout
        assert out == a.hex().encode() + (want or b" broken\n"), (plain, out)
    print(f"{len(cases) + len(streams)} hostile objects")


def check_damage(fx, rng, repo):
    """Flip bytes in every file of the object store."""
    ids = fx.git(repo, "cat-file", "--batch-all-objects", "--batch-check=%(objectname)").split()
    fx.git(repo, "repack", "-adq")
    copy = fx.root / "damaged"
    results = {}
    for round_ in range(60):
        shutil.rmtree(copy, ignore_errors=True)
        shutil.copytree(repo / ".git/objects", copy / "objects")
        files = [p for p in (copy / "objects/pack").iterdir() if p.suffix in (".pack", ".idx")]
        file = files[round_ % len(files)]
        file.chmod(0o644)
        data = bytearray(file.read_bytes())
        if round_ % 5 == 4:
            del data[rng.randrange(len(data)):]
        else:
            for _ in range(20):
                data[rng.randrange(len(data))] = rng.randrange(256)
        file.write_bytes(data)
        names = rng.sample(ids, 60)
        out = fx.store("objects", copy, 20, data=b"\n".join(names) + b"\n").stdout
        for word in (b" broken\n", b" missing\n"):
            results[word.strip().decode()] = results.get(word.strip().decode(), 0) + out.count(word)
    print("damaged stores", results)


# --- trees and indexes --------------------------------------------------------

def check_trees(fx, repos):
    for repo in repos:
        expected = fx.git(repo, "ls-tree", "-r", "-t", "-z", "HEAD")
        assert fx.store("tree", repo).stdout == expected, repo
    print(len(repos), "tree walks")


def check_index(fx, repo, label, sparse=False):
    done = fx.store("index", repo)
    expected = fx.git(repo, "ls-files", *(["--sparse"] if sparse else []), "--stage", "--debug", "-z")
    # git prints flags of its own.
    flags = re.compile(rb"\tflags: \w+")
    assert flags.sub(b"", done.stdout) == flags.sub(b"", expected), label
    assert done.stderr.startswith(b"sparse") == sparse, label
    return done.stderr


def check_indexes(fx, rng):
    count = 0
    for form in ("sha1", "sha256"):
        repo = fx.init("index-" + form, "--object-format=" + form)
        names = [f"d{i % 7}/{'x' * (i % 20)}{i}" for i in range(150)] + ["é\n\t\"", "long/" + "/".join(["p" * 200] * 5)]
        fx.commit(repo, {name: name.encode() for name in names})
        tree = fx.git(repo, "write-tree").strip()
        assert b"tree " + tree in check_index(fx, repo, "tree cache")
        for version in "432":
            fx.git(repo, "update-index", "--index-version", version)
            (repo / f"new{version}").write_text("new")
            fx.git(repo, "add", "-N", f"new{version}")
            fx.git(repo, "update-index", "--skip-worktree", "d1/x1")
            fx.git(repo, "update-index", "--assume-unchanged", "d2/xx2")
            assert b"tree" not in check_index(fx, repo, "version " + version)
        fx.git(repo, "commit", "-qam", "more")
        fx.git(repo, "config", "splitIndex.maxPercentChange", "100")
        for version in "42":
            fx.git(repo, "update-index", "--index-version", version)
            fx.git(repo, "update-index", "--split-index")
            check_index(fx, repo, "split")
            for step in range(6):
                for name in rng.sample(names, 5):
                    path = repo / name
                    if path.exists() and rng.randrange(3) == 0:
                        path.unlink()
                    else:
                        path.parent.mkdir(parents=True, exist_ok=True)
                        with path.open("a") as out:
                            out.write("z")
                (repo / f"d3/n{version}{step}").write_text("1")
                fx.git(repo, "add", "-A")
                check_index(fx, repo, "split change")
                count += 1
            fx.git(repo, "update-index", "--no-split-index")
        # Conflicts have up to three entries with the same path.
        fx.git(repo, "commit", "-qam", "base")
        fx.git(repo, "checkout", "-qb", "other")
        fx.commit(repo, {"clash": b"other"})
        fx.git(repo, "checkout", "-q", "-")
        fx.commit(repo, {"clash": b"main"})
        fx.git(repo, "merge", "other", check=False)
        check_index(fx, repo, "conflict")
        fx.git(repo, "reset", "-q", "--hard")
        fx.git(repo, "config", "index.skipHash", "true")
        fx.git(repo, "config", "feature.manyFiles", "true")
        fx.git(repo, "update-index", "--untracked-cache", "--force-write-index")
        fx.git(repo, "status")
        check_index(fx, repo, "zero checksum")
        fx.git(repo, "sparse-checkout", "set", "--cone", "--sparse-index", "d1")
        check_index(fx, repo, "sparse", True)
        count += 8
    # Every damaged byte is found by the checksum. Without it, the parser
    # must still stay within the file.
    index = repo / ".git/index"
    data = index.read_bytes()
    for i in range(100):
        damaged = bytearray(data)
        damaged[rng.randrange(len(data))] ^= 1 << rng.randrange(8)
        if i % 2:
            del damaged[rng.randrange(len(damaged)):]
        index.write_bytes(damaged)
        fx.store("index", repo)
    print(count, "indexes")


# --- discovery, HEAD and baselines ---------------------------------------------

class Lookups:
    """Files with the branch and the baselines that Helix finds for them.

    trusted is the baseline in a trusted workspace if it differs.
    """

    def __init__(self, fx, reference):
        self.fx = fx
        self.reference = reference
        self.count = 0

    def read(self, program, names, env):
        done = subprocess.run(program, input=b"\0".join(names), env={**self.fx.env, **env}, capture_output=True,
                              timeout=TIMEOUT)
        assert done.returncode == 0, done.stderr[-800:]
        data, at, fields = done.stdout, 0, []
        while at < len(data):
            size, = struct.unpack_from("<I", data, at)
            at += 4
            fields.append(None if size == 0xFFFFFFFF else data[at:at + size])
            at += 0 if size == 0xFFFFFFFF else size
        assert len(fields) == 4 * len(names)
        return [tuple(fields[i:i + 4]) for i in range(0, len(fields), 4)]

    def check(self, label, file, head, base, trusted=..., **env):
        self.check_all(label, {file: (head, base, base if trusted is ... else trusted)}, **env)

    def check_all(self, label, cases, **env):
        names = [os.fsencode(file) for file in cases]
        expected = [(head and head.encode(), base, head and head.encode(), trusted)
                    for head, base, trusted in cases.values()]
        if self.reference:
            helix = self.read([self.reference], names, env)
            assert helix == expected, (label, "reference", helix, expected)
        actual = self.read([BINARY, "--allow-files", "/", "--allow-env", "*", "--", "baselines"], names, env)
        assert actual == expected, (label, actual, expected)
        self.count += len(names)


def check_lookups(fx, reference):
    look = Lookups(fx, reference)
    root, git, commit = fx.root, fx.git, fx.commit
    outer = fx.init("lookup")
    first = commit(outer, {
        "file": b"one\ntwo\n", "sub/dir/file": b"nested\n", "run": b"#!/bin/sh\n", "odd\n\udcff": b"odd\n",
        "empty": b"", "was-dir/file": b"x\n",
    })
    (outer / "run").chmod(0o755)
    (outer / "link").symlink_to("file")
    (outer / "dirlink").symlink_to("sub/dir")
    git(outer, "add", "-A")
    git(outer, "commit", "-qm", "links")
    (outer / "file").write_text("changed\n")
    git(outer, "add", "file")
    (outer / "file").write_text("changed again\n")
    (outer / "new").write_text("new\n")
    shutil.rmtree(outer / "was-dir")
    (outer / "was-dir").write_text("now a file\n")
    away = root / "away"
    away.symlink_to(outer)
    one = b"one\ntwo\n"
    files = {
        "file": one, "sub/dir/file": b"nested\n", "run": b"#!/bin/sh\n", "odd\n\udcff": b"odd\n", "empty": b"",
        "link": one, "dirlink/file": b"nested\n", "new": None, "was-dir": None, "gone": None,
        ".git/config": None,
    }
    look.check_all("branch", {outer / name: ("main", base, base) for name, base in files.items()})
    look.check_all("no repository", {root / "nothing": (None, None, None), outer / "no/such/dir/file": (None, None, None)})
    look.check("linked directory", away / "file", "main", one)
    outside = root / "outside"
    outside.symlink_to(outer / "sub/dir/file")
    look.check("link into a repository", outside, "main", b"nested\n")
    look.check("ignored variables", outer / "file", "main", one, GIT_DIR=str(root), GIT_CEILING_DIRECTORIES=str(root),
               GIT_WORK_TREE=str(root), GIT_INDEX_FILE="/none", GIT_OBJECT_DIRECTORY="/none", GIT_COMMON_DIR="/none")

    # Names of HEAD.
    second = git(outer, "rev-parse", "HEAD").decode().strip()
    dot = outer / ".git"
    git(outer, "branch", "feature/x")
    git(outer, "update-ref", "refs/remotes/origin/topic", "HEAD")
    git(outer, "update-ref", "refs/notes/n", "HEAD")
    git(outer, "update-ref", "refs/custom/c", first)
    git(outer, "tag", "light")
    git(outer, "tag", "-am", "annotated", "heavy")
    git(outer, "tag", "-am", "nested", "heavier", "heavy")
    git(outer, "symbolic-ref", "refs/heads/alias", "refs/heads/feature/x")
    git(outer, "symbolic-ref", "refs/heads/loop", "refs/heads/loop2")
    git(outer, "symbolic-ref", "refs/heads/loop2", "refs/heads/loop")
    heavier = git(outer, "rev-parse", "heavier").decode().strip()
    blob = git(outer, "rev-parse", "HEAD:file").decode().strip()
    heads = {
        "ref: refs/heads/feature/x\n": ("feature/x", one), "ref:   refs/heads/feature/x": ("feature/x", one),
        "ref: refs/heads/feature/x\r\nmore": ("feature/x", one), "ref: refs/remotes/origin/topic\n": ("origin/topic", one),
        "ref: refs/tags/light\n": ("light", one), "ref: refs/tags/heavier\n": ("heavier", one),
        "ref: refs/notes/n\n": ("notes/n", one), "ref: refs/custom/c\n": ("refs/custom/c", one),
        "ref: refs/heads/alias\n": ("alias", one), "ref: refs/heads/loop\n": (None, None),
        "ref: refs/heads/unborn\n": (None, None), second + "\n": (second[:8], one), first: (first[:8], one),
        first + " tail": (first[:8], one), first.upper(): (first[:8], one), heavier + "\n": (second[:8], one),
        blob + "\n": (None, None), "12" * 20 + "\n": (None, None), first + "0": (None, None), first[:39]: (None, None),
        "": (None, None), "garbage\n": (None, None), "ref: \n": (None, None), "ref: refs/heads/a..b\n": (None, None),
        "ref: refs/heads/x.lock\n": (None, None), "ref: /etc/passwd\n": (None, None), "ref: ../outside\n": (None, None),
        "ref: main\n": (None, None), "ref: heads/main\n": ("main", one),
        "ref: refs/heads/.invalid\n": (None, None),  # a reftable
        "ref: FETCH_HEAD\n": (None, None),
        "ref: refs/heads/sub\n": (None, None),
    }
    (dot / "refs/heads/sub").mkdir()
    (dot / "refs/heads/broken").write_text("nonsense\n")
    heads["ref: refs/heads/broken\n"] = (None, None)
    original = (dot / "HEAD").read_text()
    for packed in (False, True):
        for text, (head, base) in heads.items():
            (dot / "HEAD").write_text(text)
            look.check((packed, text), outer / "file", head, base)
        (dot / "HEAD").write_text(original)
        (dot / "refs/heads/broken").unlink(missing_ok=True)
        heads.pop("ref: refs/heads/broken\n", None)
        for name in ("loop", "loop2"):
            (dot / "refs/heads" / name).unlink(missing_ok=True)
        git(outer, "pack-refs", "--all")
        git(outer, "repack", "-adq")
    # A loose reference wins over a packed one.
    git(outer, "update-ref", "refs/heads/main", first)
    look.check("loose over packed", outer / "run", "main", b"#!/bin/sh\n")
    refs = (dot / "packed-refs").read_text()
    (dot / "refs/heads/main").unlink()
    lines = refs.splitlines(True)
    sound = "".join(lines[1:])
    for label, text, head in [
        ("sorted", refs, "main"), ("no header", sound, "main"), ("reversed", "".join(
            [line for i in range(len(lines) - 1, 0, -1) if not lines[i].startswith("^")
             for line in lines[i:i + 1] + ([lines[i + 1]] if i + 1 < len(lines) and lines[i + 1].startswith("^") else [])]), "main"),
        ("bad line", sound + "bad\n", None), ("bad header", "# other\n" + sound, None), ("cut", sound[:-1], None),
        ("windows", refs.replace("\n", "\r\n"), "main"), ("empty", "", None),
        ("unsorted claim", lines[0].replace(" sorted", "") + "".join(sorted(sound.splitlines(True), reverse=True)), None),
    ]:
        (dot / "packed-refs").write_text(text)
        look.check(label, outer / "file", head, head and one)
    (dot / "packed-refs").write_text(refs)

    # Kinds of worktrees.
    git(outer, "worktree", "add", "-q", "-b", "linked", root / "linked")
    git(outer, "worktree", "add", "-q", "--detach", root / "detached")
    now = git(outer, "rev-parse", "HEAD").decode()[:8]
    look.check("linked worktree", root / "linked/sub/dir/file", "linked", b"nested\n")
    look.check("detached worktree", root / "detached/file", now, one)
    (root / "linked").rename(root / "moved")
    look.check("moved worktree", root / "moved/file", "linked", None)
    (root / "moved").rename(root / "linked")
    (root / "linked/.git").write_text((root / "linked/.git").read_text() + "\n \n")
    look.check("blanks after the path", root / "linked/file", "linked", one)
    # git worktree add --relative-paths. gix does not resolve the ".." of
    # its location, so no file belongs to it.
    git(outer, "worktree", "add", "-q", "-b", "relative", root / "relative")
    (root / "relative/.git").write_text("gitdir: ../lookup/.git/worktrees/relative\n")
    (dot / "worktrees/relative/gitdir").write_text("../../../../relative/.git\n")
    look.check("relative worktree", root / "relative/file", "relative", None)

    inner = outer / "module"
    git(outer, "submodule", "add", "-q", "./.git", "module")
    # Its location comes from core.worktree, which an untrusted repository
    # cannot set.
    look.check("submodule", inner / "file", "main", None, one)
    git(inner, "config", "--unset", "core.worktree")
    (inner / ".git").unlink()
    (dot / "modules/module").rename(inner / ".git")
    look.check("old submodule", inner / "file", "main", one)

    separate = root / "separate"
    git(root, "init", "-q", "--separate-git-dir", root / "elsewhere", separate)
    commit(separate, {"file": b"separate\n"})
    look.check("separate directory", separate / "file", "main", None)
    git(separate, "config", "core.worktree", separate)
    look.check("configured worktree", separate / "file", "main", None, b"separate\n")

    bare = root / "bare.git"
    git(root, "clone", "-q", "--bare", outer, bare)
    look.check("inside a bare repository", bare / "config", None, None)
    git(bare, "worktree", "add", "-q", root / "from-bare", "feature/x")
    look.check("worktree of a bare repository", root / "from-bare/file", "feature/x", one)
    (root / "from-bare/.gitattributes").write_text("* text eol=crlf\n")
    look.check("attributes only in its files", root / "from-bare/file", "feature/x", one)
    commit(root / "from-bare", {"plain": b"a\n"})
    (root / "from-bare/.gitattributes").unlink()
    look.check("attributes in its tree", root / "from-bare/file", "feature/x", b"one\r\ntwo\r\n")

    # Directories that only look like repositories.
    for name, make in {
        "empty": lambda p: p.mkdir(), "file": lambda p: p.write_text("gitdir: ../nowhere\n"),
        "nonsense": lambda p: p.write_text("nonsense"), "no objects": lambda p: (p / "refs").mkdir(parents=True),
        "link": lambda p: p.symlink_to("nowhere"), "long": lambda p: p.write_text("gitdir: " + "x" * 70000),
    }.items():
        directory = outer / ("fake " + name)
        directory.mkdir()
        (directory / "file").write_text("x")
        make(directory / ".git")
        look.check(name, directory / "file", "main", None)
    linked = root / "linked dot git"
    linked.mkdir()
    (linked / ".git").symlink_to(dot)
    (linked / "file").write_text("x")
    look.check("linked .git", linked / "file", "main", one)

    check_formats(fx, look)
    check_conversions(fx, look)
    check_ownership(fx, look)
    print(look.count, "lookups" + (" matched Helix" if reference else ""))


def check_formats(fx, look):
    """Settings that decide how to read the repository."""
    repo = fx.init("format")
    head = fx.commit(repo, {"file": b"base\n", "other": b"other\n"})
    file, config = repo / "file", repo / ".git/config"
    text = config.read_text()

    def setting(label, extra, head, base, trusted=...):
        config.write_text(text + extra)
        look.check(label, file, head, base, trusted)
        config.write_text(text)

    base = b"base\n"
    setting("version 1", "[core]\nrepositoryformatversion = 1\n", "main", base)
    setting("version 2", "[core]\nrepositoryformatversion = 2\n", None, None)
    setting("format in version 0", "[extensions]\nobjectFormat = sha1\n", None, None)
    setting("format in version 1", "[core]\nrepositoryformatversion = 1\n[extensions]\nobjectFormat = sha1\n", "main", base)
    setting("unknown format", "[core]\nrepositoryformatversion = 1\n[extensions]\nobjectFormat = md5\n", None, None)
    setting("unknown extension", "[core]\nrepositoryformatversion = 1\n[extensions]\nother = 1\n", "main", base)
    setting("damaged", "[core\n", None, None)
    setting("bare", "[core]\nbare = true\n", "main", None)
    setting("other worktree", f"[core]\nworktree = {fx.root}/other\n", "main", base, None)
    setting("relative worktree", "[core]\nworktree = ../../format\n", "main", base)
    config.write_text(text.replace("\tbare = false\n", ""))
    look.check("no core.bare", file, "main", base)
    config.write_text(text)
    config.rename(repo / "saved")
    look.check("no configuration", file, "main", base)
    (repo / "saved").rename(config)

    # gix 0.85 applies replacements only where they are switched off.
    blob = fx.git(repo, "rev-parse", "HEAD:file").decode().strip()
    fx.git(repo, "replace", blob, fx.git(repo, "rev-parse", "HEAD:other").decode().strip())
    look.check("replacement", file, "main", base)
    setting("no replacements", "[core]\nuseReplaceRefs = false\n", "main", base, b"other\n")
    look.check("variable", file, "main", base, GIT_NO_REPLACE_OBJECTS="1")
    look.check("variable off", file, "main", b"other\n", GIT_NO_REPLACE_OBJECTS="0")
    fx.git(repo, "pack-refs", "--all")
    setting("packed replacement", "[core]\nuseReplaceRefs = false\n", "main", base, b"other\n")

    space = repo / ".git/refs/namespaces/a/refs/namespaces/b"
    (space / "refs/heads").mkdir(parents=True)
    (space / "HEAD").write_text("ref: refs/namespaces/a/refs/namespaces/b/refs/heads/spaced\n")
    (space / "refs/heads/spaced").write_text(head + "\n")
    look.check("namespace", file, "spaced", base, GIT_NAMESPACE="a/b")
    look.check("missing namespace", file, None, None, GIT_NAMESPACE="c")

    # A clone without all of its objects.
    fx.git(fx.root, "clone", "-q", "--depth=1", f"file://{repo}", "shallow")
    look.check("shallow", fx.root / "shallow/file", "main", base)
    fx.git(repo, "config", "uploadpack.allowFilter", "true")
    fx.git(fx.root, "clone", "-q", "--filter=blob:none", "--no-checkout", f"file://{repo}", "partial")
    (fx.root / "partial/file").write_text("x")
    look.check("missing blob", fx.root / "partial/file", "main", None)
    fx.git(fx.root, "clone", "-q", "--shared", repo, "shared")
    look.check("shared", fx.root / "shared/file", "main", base)
    alternates = fx.root / "shared/.git/objects/info/alternates"
    alternates.write_text(f"{fx.root}/shared/.git/objects\n" + alternates.read_text())
    look.check("cycle of alternates", fx.root / "shared/file", None, None)
    index = repo / ".git/index"
    data = index.read_bytes()
    index.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
    look.check("damaged index", file, "main", None)
    index.unlink()
    look.check("no index", file, "main", base)
    index.write_bytes(data)
    loose = repo / ".git/objects" / blob[:2] / blob[2:]
    loose.chmod(0o644)
    loose.write_bytes(loose.read_bytes()[:-6])
    look.check("damaged blob", file, "main", None)
    loose.unlink()
    look.check("lost blob", file, "main", None)


def check_conversions(fx, look):
    """Filters run for the settings of the user, or for trusted ones."""
    repo = fx.init("convert")
    fx.commit(repo, {
        ".gitattributes": b"*.crlf text eol=crlf\n*.id ident\n*.mine filter=mine\n*.theirs filter=theirs\n",
        "a.crlf": b"a\nb\n", "a.id": b"$Id$\n", "a.mine": b"abc\n", "a.theirs": b"abc\n",
    })
    blob = fx.git(repo, "hash-object", "--stdin", data=b"$Id$\n").strip()
    home = fx.root / "home/.gitconfig"
    text = home.read_text()
    home.write_text(text + "[filter \"mine\"]\nsmudge = tr a-c A-C\n")
    fx.git(repo, "config", "filter.theirs.smudge", "tr a-c x")
    expected = {
        repo / "a.crlf": ("main", b"a\r\nb\r\n", b"a\r\nb\r\n"),
        repo / "a.id": ("main", b"$Id: " + blob + b"$\n", b"$Id: " + blob + b"$\n"),
        repo / "a.mine": ("main", b"ABC\n", b"ABC\n"), repo / "a.theirs": ("main", b"abc\n", b"xxx\n"),
    }
    look.check_all("worktree attributes", expected)
    (repo / ".gitattributes").unlink()
    look.check_all("index attributes", expected)
    fx.git(repo, "rm", "-q", "--cached", ".gitattributes")
    look.check_all("no attributes", {file: ("main", data, data) for file, data in {
        repo / "a.crlf": b"a\nb\n", repo / "a.id": b"$Id$\n", repo / "a.mine": b"abc\n"}.items()})
    home.write_text(text)


def check_ownership(fx, look):
    """Objects in a repository of somebody else are limited in size."""
    if os.geteuid():
        return
    repo = fx.init("foreign")
    fx.commit(repo, {".gitattributes": b"* filter=f\n", "file": b"abc\n", "large": bytes(17 << 20)})
    fx.git(repo, "config", "filter.f.smudge", "tr a-c x")
    small, large, data = repo / "file", repo / "large", bytes(17 << 20)

    def both(label, base, trusted, big, trusted_big, **env):
        look.check_all(label, {small: ("main", base, trusted), large: ("main", big, trusted_big)}, **env)

    both("own", b"abc\n", b"xxx\n", None, data)
    # The owner decides about the size of objects. The filters depend only
    # on the trust in the workspace.
    os.chown(repo, 12345, 12345)
    both("foreign", b"abc\n", b"xxx\n", None, None)
    both("sudo", b"abc\n", b"xxx\n", None, data, SUDO_UID="12345")
    home = fx.root / "home/.gitconfig"
    text = home.read_text()
    for value, safe in {str(repo): True, "*": True, str(repo.parent) + "/*": True, str(repo) + "x": False}.items():
        home.write_text(text + f"[safe]\ndirectory = {value}\n")
        both("safe.directory " + value, b"xxx\n" if safe else b"abc\n", b"xxx\n", *[data if safe else None] * 2)
    home.write_text(text)


def main():
    global BINARY
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=BINARY)
    parser.add_argument("--reference-dir", type=Path, help="directory with Helix's compiled dependencies")
    parser.add_argument("--seed", type=int, default=1)
    args = parser.parse_args()
    BINARY = args.binary.resolve()
    rng = random.Random(args.seed)
    with tempfile.TemporaryDirectory() as tmp:
        fx = Fixture(Path(tmp))
        check_streams(fx, rng)
        packed = check_packs(fx, rng, 20)
        large = check_packs(fx, rng, 32)
        check_hostile(fx)
        check_damage(fx, rng, packed)
        check_trees(fx, [packed, large])
        check_indexes(fx, rng)
        reference = None
        if args.reference_dir:
            (fx.root / "rust").mkdir()
            reference = compile_adapter(args.reference_dir.resolve(), fx.root / "rust", "lookups", REFERENCE,
                                        ["helix_vcs", "arc_swap"])
        check_lookups(fx, reference)


if __name__ == "__main__":
    main()
