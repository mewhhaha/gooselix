"""Read damaged and hostile repositories.

Each case must end soon, within little memory and without a trap or a run of
a command that the repository names. Beyond that the expected results follow
from the contents of the repository.
"""

import argparse
import hashlib
import os
from pathlib import Path
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import zlib

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/services"))
import git_store

SECONDS = 20
MEMORY = 400 << 20


class Damage(git_store.Fixture):
    def survey(self, repo, file="a", trusted=False):
        """Return the lines that the editor would show of the repository.

        Of a long list these are only the first and the last ones.
        """
        command = [git_store.BINARY, "--allow-files", "/", "--allow-env", "*", "--",
                   "survey", repo, repo / file, "yes" if trusted else "no"]
        with tempfile.TemporaryFile() as out:
            child = subprocess.Popen(command, env=self.env, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
            timer = threading.Timer(SECONDS, child.kill)
            timer.start()
            _, status, usage = os.wait4(child.pid, 0)
            child.returncode = os.waitstatus_to_exitcode(status)
            timer.cancel()
            size = out.seek(0, os.SEEK_END)
            out.seek(0)
            text = out.read(1 << 16)
            if size > len(text):
                out.seek(max(len(text), size - 1024))
                text += out.read()
        assert child.returncode == 0, (repo, child.returncode, text[-600:])
        assert usage.ru_maxrss << 10 < MEMORY, (repo, usage.ru_maxrss)
        return text.decode("utf-8", "replace").splitlines()

    def small(self, name, files=None):
        repo = self.init(name)
        self.commit(repo, files or {"a": b"one\n"})
        return repo

    def expect(self, repo, *lines):
        found = self.survey(repo)
        assert found == list(lines), (repo.name, found[:9])


def signed(data):
    return data + hashlib.sha1(data).digest()


# --- The index ------------------------------------------------------------

def entry(path, mode=0o100644):
    data = struct.pack(">10I", 0, 0, 0, 0, 0, 0, mode, 0, 0, 0) + b"\1" * 20
    data += struct.pack(">H", min(len(path), 0xFFF)) + path
    return data + b"\0" * (8 - len(data) % 8)


def write_index(repo, entries, extension=b"", version=2):
    head = b"DIRC" + struct.pack(">II", version, len(entries))
    (repo / ".git/index").write_bytes(signed(head + b"".join(entries) + extension))


def check_index(fx):
    repo = fx.small("index", {"a": b"one\n", "sub/b": b"two\n"})
    (fx.root / "outside").write_text("x")
    # The baseline needs the attributes, which can be in the index.
    known = ["no status", "branch main"]

    for entries in ([b"a\0b"], [b"sub/b", b"a"], [b"a" * 4097]):
        write_index(repo, [entry(name) for name in entries])
        fx.expect(repo, *known)

    # An index can name files outside the worktree. They are not looked at.
    for name in (b"../outside", b"sub/../../outside", b"..", b"sub/.."):
        write_index(repo, [entry(name)])
        lines = fx.survey(repo)
        assert lines[0].startswith("status: "), lines
        assert not any("outside" in line for line in lines[1:]), lines

    # In version 4 each short entry repeats a path of a megabyte.
    def packed(strip, rest):
        return entry(b"")[:60] + b"\x0f\xff" + strip + rest + b"\0"
    write_index(repo, [packed(b"\0", b"a" * (1 << 20))] + [packed(b"\0", b"b")] * 5000, version=4)
    fx.expect(repo, *known)

    # A run of four billion bits for an index with two entries.
    fx.git(repo, "read-tree", "HEAD")
    shared = (repo / ".git/index").read_bytes()
    (repo / f".git/sharedindex.{shared[-20:].hex()}").write_bytes(shared)
    bits = 0xFFFFFFC0
    link = shared[-20:] + struct.pack(">IIQI", bits, 1, bits // 64 << 1 | 1, 0) + struct.pack(">III", 0, 0, 0)
    write_index(repo, [], b"link" + struct.pack(">I", len(link)) + link)
    fx.expect(repo, *known)


# --- Packs ----------------------------------------------------------------

def object_head(kind, size):
    data = bytearray([kind << 4 | size & 15])
    size >>= 4
    while size:
        data[-1] |= 128
        data.append(size & 127)
        size >>= 7
    return bytes(data)


def distance(n):
    data = bytearray([n & 127])
    n >>= 7
    while n:
        n -= 1
        data.insert(0, 128 | n & 127)
        n >>= 7
    return bytes(data)


def write_pack(repo, objects, names):
    pack, offsets = b"PACK" + struct.pack(">II", 2, len(objects)), []
    for data in objects:
        offsets.append(len(pack))
        pack += data
    pack = signed(pack)
    order = sorted(range(len(objects)), key=names.__getitem__)
    index = b"\xfftOc" + struct.pack(">I", 2)
    index += struct.pack(">256I", *(sum(name[0] <= byte for name in names) for byte in range(256)))
    index += b"".join(names[i] for i in order) + bytes(4 * len(objects))
    index += b"".join(struct.pack(">I", offsets[i]) for i in order) + pack[-20:]
    directory = repo / ".git/objects/pack"
    directory.mkdir(exist_ok=True)
    (directory / "pack-x.pack").write_bytes(pack)
    (directory / "pack-x.idx").write_bytes(signed(index))


def take_blob(fx, repo):
    """Remove the loose object of the file and return its name."""
    name = fx.git(repo, "rev-parse", "HEAD:a").decode().strip()
    (repo / ".git/objects" / name[:2] / name[2:]).unlink()
    return bytes.fromhex(name)


def check_packs(fx):
    # Two deltas lead into a cycle of three.
    repo = fx.small("cycle")
    blob, empty = take_blob(fx, repo), zlib.compress(b"")
    first = object_head(7, 0) + blob + empty
    second = object_head(6, 0) + distance(len(first)) + empty
    third = object_head(6, 0) + distance(len(second)) + empty
    write_pack(repo, [first, second, third], [b"\1" * 20, b"\2" * 20, blob])
    fx.expect(repo, "status", "branch main")

    # Each delta of a few bytes writes 16 MiB again.
    repo = fx.small("rewrites")
    blob, size = take_blob(fx, repo), (16 << 20) - 1
    length = b"\xff\xff\xff\x07"
    copy = length + length + b"\xf0\xff\xff\xff"
    objects = [object_head(3, size) + zlib.compress(bytes(size))]
    for _ in range(20000):
        objects.append(object_head(6, len(copy)) + distance(len(objects[-1])) + zlib.compress(copy))
    names = [struct.pack(">I", i) + bytes(16) for i in range(len(objects) - 1)]
    write_pack(repo, objects, names + [blob])
    fx.expect(repo, "status", "branch main")

    # Only the index of all packs is left to find the objects with.
    repo = fx.small("multi")
    fx.git(repo, "repack", "-dq")
    fx.commit(repo, {"b": b"two\n"})
    fx.git(repo, "repack", "-dq")
    fx.git(repo, "multi-pack-index", "write")
    for index in (repo / ".git/objects/pack").glob("*.idx"):
        index.unlink()
    fx.expect(repo, "status", "baseline 4", "branch main")

    # An index of no packs at all.
    repo = fx.small("none")
    fx.git(repo, "repack", "-dq")
    table, body, at = b"", bytes(4 + 1024), 12 + 12 * 5
    for name, size in ((b"PNAM", 4), (b"OIDF", 1024), (b"OIDL", 0), (b"OOFF", 0), (bytes(4), 0)):
        table += name + struct.pack(">Q", at)
        at += size
    data = signed(b"MIDX" + bytes([1, 1, 4, 0]) + bytes(4) + table + body)
    (repo / ".git/objects/pack/multi-pack-index").write_bytes(data)
    fx.expect(repo, "status", "baseline 4", "branch main")


def check_trees(fx):
    """Twelve small trees stand for more files than fit in memory."""
    repo = fx.init("trees")
    kind, mode = "blob", "100644"
    name = fx.git(repo, "hash-object", "-w", "--stdin", data=b"x").decode().strip()
    for _ in range(12):
        rows = "".join(f"{mode} {kind} {name}\tf{i}\n" for i in range(10))
        name = fx.git(repo, "mktree", data=rows.encode()).decode().strip()
        kind, mode = "tree", "040000"
    commit = fx.git(repo, "commit-tree", name, "-m", "trees").decode().strip()
    fx.git(repo, "update-ref", "HEAD", commit)
    lines = fx.survey(repo)
    assert (lines[0], lines[-1]) == ("status: The list of changes does not fit in memory", "branch main"), lines[0]


# --- Configuration and special files --------------------------------------

def check_configuration(fx):
    # Fifty includes of the next file at each of nine levels.
    repo = fx.small("includes")
    for i in range(9):
        (repo / f".git/c{i}").write_text("[include]\n" + f"path = c{i + 1}\n" * 50)
    with (repo / ".git/config").open("a") as config:
        config.write("[include]\npath = c0\n")
    fx.expect(repo, "no status")

    # Many includes of the same small file.
    repo = fx.small("repeated")
    (repo / ".git/c").write_text("[a]\n")
    with (repo / ".git/config").open("a") as config:
        config.write("[include]\n" + "path = c\n" * 60000)
    fx.expect(repo, "no status")

    repo = fx.small("sections")
    with (repo / ".git/config").open("a") as config:
        config.write("[a]\n" * 200000)
    fx.expect(repo, "status", "baseline 4", "branch main")

    # Neither the attributes nor the configuration of a repository without
    # trust may run a command.
    repo, proof = fx.small("filter"), fx.root / "proof"
    (repo / ".gitattributes").write_text("* filter=x\n")
    with (repo / ".git/config").open("a") as config:
        config.write("[filter \"x\"]\n" + "".join(
            f"{key} = touch {proof}\n" for key in ("clean", "smudge", "process")) + "required = true\n")
    (repo / "a").write_text("changed\n")
    fx.survey(repo)
    assert not proof.exists()


def check_special_files(fx):
    repo = fx.small("special", {"a": b"one\n", "d/x": b"two\n", ".gitmodules": b""})
    git = repo / ".git"
    names = [repo / "a", repo / ".gitignore", repo / ".gitattributes", repo / ".gitmodules",
             git / "info/exclude", git / "info/attributes", git / "packed-refs", git / "config", git / "index",
             git / "refs/heads/main", git / "HEAD", git / "commondir", git / "objects/info/alternates"]
    for name in names:
        old = name.read_bytes() if name.exists() else None
        name.parent.mkdir(exist_ok=True)
        for replace in (os.mkfifo, os.mkdir, lambda path: path.symlink_to("/dev/zero"),
                        lambda path: path.symlink_to(path.name)):
            name.unlink(missing_ok=True)
            replace(name)
            fx.survey(repo, "a" if name.name != "a" else "d/x")
            if name.is_dir():
                name.rmdir()
        name.unlink(missing_ok=True)
        if old is not None:
            name.write_bytes(old)
    fx.expect(repo, "status", "baseline 4", "branch main")


def check_many_files(fx, rng):
    """Several processes compare the files of a large index."""
    files = {f"d{i % 97}/{i}": b"%d\n" % (i // 7) for i in range(9000)}
    repo = fx.small("many", files)
    for name in files:
        os.utime(repo / name, (1e9, 1e9))
    fx.git(repo, "update-index", "--refresh", "-q")
    expected = []
    for name in sorted(rng.sample(sorted(files), 40)):
        kind = rng.choice(["modified", "deleted", "chmod", "touch", "directory"])
        file = repo / name
        if kind == "modified":
            file.write_bytes(b"other %d\n" % rng.randrange(1000))
        elif kind == "chmod":
            file.chmod(0o755)
        elif kind == "touch":
            file.touch()
        else:
            file.unlink()
        if kind == "directory":
            file.mkdir()
        if kind != "touch":
            expected.append(f"\t{'modified' if kind in ('modified', 'chmod') else 'deleted'}\t{name}")
    for name in ("d5/new", "zzz"):
        (repo / name).write_bytes(b"something else entirely\n")
        expected.append(f"\tuntracked\t{name}")
    found = fx.survey(repo, "d0/0")
    assert found[0] == "status" and sorted(found[1:-2]) == sorted(expected), found[:9]
    assert found[-2:] == ["baseline 2", "branch main"], found[-2:]


# --- Random damage --------------------------------------------------------

PARTS = [b"../", b"/", b"\0", b"\n", b"99999999999999999999", b"ref: HEAD\n", b"[include]\npath=config\n",
         b"[core]\nworktree=/\n", b"\"", b"\\", b"[a-", b"**/", b"\x7f\xff\xff\xff", b"\xff\xff\xff\xff"]


def damage(rng, data):
    data = bytearray(data)
    for _ in range(rng.choice([1, 1, 2, 8])):
        at = rng.randrange(len(data) + 1)
        kind = rng.randrange(5)
        if kind == 0 and at < len(data):
            data[at] ^= 1 << rng.randrange(8)
        elif kind == 1:
            del data[at:]
        elif kind == 2:
            del data[at:at + rng.choice([1, 4, 20])]
        else:
            part = rng.choice(PARTS)
            data[at:at + (len(part) if kind == 3 else 0)] = part
    return bytes(data)


def random_repositories(fx):
    files = {f"d{i % 3}/s{i % 2}/f{i}.txt": b"line %d\n" % i * 40 for i in range(9)}
    files |= {"a": b"one\n", ".gitattributes": b"*.txt text=auto ident\n[attr]mm -text\nf1* mm\n",
              ".gitignore": b"*.o\n!keep.o\nbuild/\n/x[a-z]*\n"}
    repos = []
    for name in ("loose", "packed", "split"):
        repo = fx.small(f"random-{name}", files)
        fx.git(repo, "config", "index.version", "4" if name == "packed" else "2")
        fx.commit(repo, {"d0/s0/f0.txt": files["d0/s0/f0.txt"] + b"more\n"})
        repos.append(repo)
    fx.git(repos[1], "repack", "-adq")
    fx.git(repos[1], "multi-pack-index", "write")
    fx.git(repos[1], "pack-refs", "--all")
    fx.git(repos[2], "update-index", "--split-index")
    fx.commit(repos[2], {"z": b"z\n"})
    return repos


def check_random(fx, seed, cases):
    repos = random_repositories(fx)
    ignored = {"hooks", "logs", "description", "COMMIT_EDITMSG"}
    for case in range(cases):
        rng = random.Random(f"{seed}/{case}")
        repo = fx.root / f"case-{seed}-{case}"
        shutil.copytree(rng.choice(repos), repo)
        names = [path for path in sorted((repo / ".git").rglob("*"))
                 if path.is_file() and not ignored & set(path.relative_to(repo).parts)]
        names += [repo / ".gitattributes", repo / ".gitignore"]
        weights = [1 if len(path.parent.name) == 2 else 6 for path in names]
        path = rng.choices(names, weights)[0]
        data = path.read_bytes()
        path.chmod(0o644)
        if len(path.parent.name) == 2:
            data = zlib.compress(damage(rng, zlib.decompress(data)))
        elif path.name.startswith(("index", "sharedindex")):
            data = signed(damage(rng, data[:-20]))
        else:
            data = damage(rng, data)
        path.write_bytes(data)
        fx.survey(repo, rng.choice(["a", "d0/s0/f0.txt"]))
        shutil.rmtree(repo)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=git_store.BINARY)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--cases", type=int, default=150)
    options = parser.parse_args()
    git_store.BINARY = options.binary.resolve()
    with tempfile.TemporaryDirectory(prefix="goose-helix-damage-") as root:
        fx = Damage(Path(root))
        for check in (check_index, check_packs, check_trees, check_configuration, check_special_files):
            check(fx)
        check_many_files(fx, random.Random(options.seed))
        check_random(fx, options.seed, options.cases)
    print("Damaged repositories: OK")


if __name__ == "__main__":
    main()
