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


if __name__ == "__main__":
    main()
