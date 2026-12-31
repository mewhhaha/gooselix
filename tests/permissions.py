"""Compare file commands on paths that an unprivileged user may not access.

A root user passes every permission check. The sessions then run as nobody.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

import buffers

NOBODY = 65534
EXPECTED = "c3a8777962c9ba7fcd30d492764b80634fe4ec0d4c885f98b1ba34690c34c7c2"
FILES = {
    "a.txt": 0o644, "ro.txt": 0o444, "noread.txt": 0o200, "none.txt": 0,
    "rodir/f.txt": 0o644, "rodir/r.txt": 0o444, "nox/f.txt": 0o644, "nox/r.txt": 0o444,
    "wx/f.txt": 0o644, "wx/r.txt": 0o444, "nil/f.txt": 0o644, "nil/r.txt": 0o444,
}
FOLDERS = {"rodir": 0o555, "nox": 0o666, "wx": 0o333, "nil": 0}
TARGETS = [
    "ro.txt", "noread.txt", "none.txt", "rodir/f.txt", "rodir/new", "rodir/r.txt", "rodir/sub/new",
    "nox/f.txt", "nox/new", "wx/f.txt", "wx/new", "nil/f.txt", "nil/new", "nil/sub/new", "link",
    "hard", "rodir", "nil",
]
SYSTEM = ["/etc/shadow", "/root/x", "/etc/new"]


def sessions():
    commands = ["o", "vs", "r", "w", "w!", "wbc!", "mv", "mv!", "cd", "bc"]
    for name in commands:
        for target in TARGETS + SYSTEM:
            yield buffers.command(name + " " + target)
    for name in ["w", "w!", "mv", "mv!"]:
        yield buffers.command(name + " /etc/passwd")
    opened = [
        "iX<esc>:w<ret>", "iX<esc>:w!<ret>", ":reload<ret>", ":rm<ret>", ":mv q<ret>",
        ":set atomic-save false<ret>iX<esc>:w<ret>",
    ]
    for target in TARGETS[:-2]:
        for keys in opened:
            yield buffers.command("o " + target) + keys.replace(" ", "<space>")
    # The first line of a.txt names an unreadable file.
    yield from ["gf", "<C-w>f", "<C-w>F"]
    for name in ["none.txt", "nil/f.txt", "/dev/null"]:
        yield f"cS{name}<esc>gf"
        yield f"ggxc{name}<ret><esc>kxgf"
    for change in ["chmod 0 a.txt", "rm a.txt", "chmod 444 a.txt"]:
        for name in ["reload", "rla", "w", "w!"]:
            yield buffers.command("o rodir/f.txt a.txt") + "iX<esc>" + \
                buffers.command("set-register z %sh{" + change + "}") + buffers.command(name)


def prepare(root):
    root.mkdir()
    for name in FOLDERS:
        (root / name).mkdir()
    for name, mode in FILES.items():
        path = root / name
        path.write_text("none.txt\n" if name == "a.txt" else name + "\n")
        path.chmod(mode)
        os.utime(path, (1600000000, 1600000000))
    (root / "link").symlink_to("rodir/f.txt")
    os.link(root / "rodir/f.txt", root / "hard")
    for name, mode in FOLDERS.items():
        (root / name).chmod(mode)
    if os.geteuid() == 0:
        for path in [root, *root.rglob("*")]:
            os.chown(path, NOBODY, NOBODY, follow_symlinks=False)


def run(command, **options):
    if os.geteuid() == 0:
        options.update(user=NOBODY, group=NOBODY, extra_groups=[])
    return subprocess.run(command, umask=0o022, timeout=60, **options)


def environment(home):
    return dict(HOME=home, XDG_CONFIG_HOME=home, XDG_DATA_HOME=home, XDG_CACHE_HOME=home,
                LANG="C.UTF-8", PATH="/usr/bin:/bin", GOOSELIX_LSP="", HELIX_LOG_LEVEL="off",
                GOOSELIX_RUNTIME=home + "/runtime", HELIX_RUNTIME=str(buffers.ROOT / "runtime"))


def snapshot(root, state):
    # Restore access for the comparison and for the cleanup.
    modes = {}
    for folder in [root, *sorted(p for p in root.iterdir() if p.is_dir() and not p.is_symlink())]:
        modes[folder.name if folder != root else "."] = oct(folder.stat().st_mode)
        folder.chmod(0o755)
    for path in root.rglob("*"):
        if path.is_file() and not path.is_symlink():
            info = path.stat()
            modes[path.relative_to(root).as_posix()] = [oct(info.st_mode), info.st_nlink]
            path.chmod(0o644)
    return dict(buffers.snapshot(root, state), modes=modes)


def reference(oracle, cases, work, home):
    requests = []
    for i, keys in enumerate(cases):
        prepare(work / f"rust-{i}")
        requests.append(dict(files=["a.txt"], split="", keys=keys, root=str(work / f"rust-{i}")))
    source, output = home / "in", home / "out"
    source.write_bytes(buffers.differential.wire(requests))
    env = dict(environment(str(home)), GOOSELIX_INPUT=str(source), GOOSELIX_OUTPUT=str(output))
    run([oracle, "--nocapture"], env=env, cwd=home, check=True, stdout=subprocess.DEVNULL)
    rows = [json.loads(row) for row in output.read_bytes().splitlines()]
    return [snapshot(work / f"rust-{i}", row) for i, row in enumerate(rows)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--oracle", type=Path, help="File-session executable built by buffers.py")
    args = parser.parse_args()
    cases = list(sessions())
    digest = hashlib.sha256()
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        work.chmod(0o755)
        home = work / "home"
        home.mkdir()
        home.chmod(0o777)
        # The checkout may be in a private directory. The launcher runs the
        # binary next to it.
        for name in (buffers.EXE.name, "gooselix.elf"):
            shutil.copy2(buffers.EXE.with_name(name), work / name)
        for start in range(0, len(cases), 32):
            part = cases[start:start + 32]
            batch = work / str(start)
            batch.mkdir()
            expected = reference(args.oracle.resolve(), part, batch, home) if args.oracle else None
            for i, keys in enumerate(part):
                root = batch / str(i)
                prepare(root)
                proc = run([work / buffers.EXE.name, "--json", "--keys", keys, "a.txt"], cwd=root,
                           env=environment(str(home)), stdin=subprocess.DEVNULL, capture_output=True)
                if proc.returncode:
                    raise RuntimeError((keys, proc.stderr))
                actual = snapshot(root, json.loads(proc.stdout))
                if expected and expected[i] != actual:
                    raise AssertionError((keys, {k: (v, actual[k]) for k, v in expected[i].items()
                                                 if actual[k] != v}))
                digest.update(json.dumps(actual, sort_keys=True).encode() + b"\n")
    if digest.hexdigest() != EXPECTED:
        raise AssertionError(digest.hexdigest())
    print(f"{len(cases)} restricted file sessions passed")


if __name__ == "__main__":
    main()
