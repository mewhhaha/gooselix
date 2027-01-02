"""Verify debugger endpoints and pre-launch errors without opening a socket."""

import argparse
import hashlib
from ipaddress import IPv4Address, IPv6Address
import json
import os
from pathlib import Path
import random
import subprocess
import tempfile

from cli import EXE
from interactive_reference import terminal_exit
from workspace_sessions import environment

SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", EXE.parent / "test_services")).absolute()
EXPECTED = "2c8b5d8f0e88bb1f1b1641e68f7b198f00d23f6a4bc65c7ab1e21387b40bb2d7"
REFERENCE = r"""
use std::{io::{self, Read, Write}, net::SocketAddr};
fn main() {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input).unwrap();
    let mut out = io::BufWriter::new(io::stdout().lock());
    for text in input.split('\0').filter(|v| !v.is_empty()) {
        let (port, scope, bytes) = match text.parse::<SocketAddr>() {
            Ok(SocketAddr::V4(v)) => (v.port(), 0, v.ip().octets().to_vec()),
            Ok(SocketAddr::V6(v)) => (v.port(), v.scope_id(), v.ip().octets().to_vec()),
            Err(_) => { writeln!(out,"-").unwrap(); continue; }
        };
        write!(out, "{port}/{scope}").unwrap();
        for b in bytes { write!(out, "/{b}").unwrap(); }
        writeln!(out).unwrap();
    }
}
"""


def addresses():
    hosts = ["127.0.0.1", "localhost", "", "255.255.255.255", "001.1.1.1", "127.1", "::1", "[::1]",
             "[0:0:0:0:0:0:0:0]", "[::ffff:127.0.0.1]", "[::ffff:01.0.0.1]", "[::]", "[0::0]",
             "[1::2::3]", "[]", "[:::]", "[::12345]", "[::fe%2]", "[::1%]", "[::1%name]",
             "[abc::123%4294967295]", "[abc::123%4294967296]", "[::ffff:10.1.2.3%023]",
             "[::1%000000000000000000000000000000003]"]
    for host in hosts:
        for port in ["", "0", "1", "042", "65535", "65536", "999999999", "+1", "-0", " 80", "０",
                     "0" * 100 + "5"]:
            yield f"{host}:{port}"
    rng = random.Random(78741)
    for i in range(4096):
        if i % 4 == 0:
            host = str(IPv4Address(rng.getrandbits(32)))
        else:
            ip = IPv6Address(rng.getrandbits(128 - 16 * (i % 8)))
            label = ip.exploded.upper() if i % 5 == 0 else str(ip)
            scope = f"%{rng.getrandbits(32)}" if i % 3 == 0 else ""
            host = f"[{label}{scope}]"
        item = f"{host}:{rng.randrange(65536)}"
        yield item
        at = rng.randrange(len(item))
        for c in ("", ":", rng.choice("0abcdef[]%.xyz ９")):
            yield item[:at] + c + item[at + 1:]


def endpoints(rustc):
    cases = list(addresses())
    data = "\0".join(cases).encode()
    got = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--", "--debug-addresses"],
                         input=data, capture_output=True, check=True, timeout=30).stdout
    assert len(got.splitlines()) == len(cases)
    if rustc:
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "addresses"
            subprocess.run([rustc, "--edition=2021", "-o", exe, "-"], input=REFERENCE.encode(), check=True)
            want = subprocess.run([exe], input=data, capture_output=True, check=True, timeout=30).stdout
            if got != want:
                diffs = [(case, a, b) for case, a, b in zip(cases, got.splitlines(), want.splitlines())
                         if a != b]
                raise AssertionError((len(diffs), diffs[:10], hashlib.sha256(want).hexdigest()))
    digest = hashlib.sha256(got).hexdigest()
    assert digest == EXPECTED, digest
    print(f"{len(cases)} debugger endpoint comparisons passed")


def commands():
    denied = "Workspace is not trusted. Run `:workspace-trust` to enable the debug adapter."
    unavailable = "No debug adapter available for language"
    missing = "No debug config with given name"
    invalid = "invalid socket address syntax"
    for trusted in (False, True):
        for addr in ["bad", "''", "localhost:12345", "[::1]", "[::::1]:2", "127.0.00.1:0",
                     "[::1]:65536", "127.0.0.1:-1", "127.0.0.1:+1", "'[::1%word]:7'"]:
            yield "txt", trusted, "dbg-tcp " + addr, invalid
        for address in ["127.0.0.1:0", "[::1]:12", "'[fe80::1%12]:039'", "127.0.0.1:65535"]:
            yield "txt", trusted, "debug-remote " + address + " missing", unavailable if trusted else denied
        yield "txt", trusted, "debug-remote", unavailable if trusted else denied
        yield "txt", trusted, "dbg", unavailable if trusted else denied
    for cmd in ["dbg ''", "debug-start unknown", "dbg-tcp [::1]:0 missing", "dbg-tcp 127.0.0.1:5 ''",
                "debug-remote 127.0.0.1:1 '{}'", "debug-start '{}'"]:
        yield "adapter", True, cmd, missing
    yield "empty", True, "debug-start", missing
    yield "empty", True, "debug-remote 127.0.0.1:0", missing
    yield "noport", True, "debug-start", "TCP debug adapter requires a port-arg"
    yield "port", True, "debug-start", missing


def command_errors(reference):
    count = 0
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / ".helix").mkdir(parents=True)
        conf = base / "config/helix"
        conf.mkdir(parents=True)
        env = environment(tmp)
        # These adapters have no matching template, so the launch path
        # must stop before starting a program or trying to connect.
        (conf / "languages.toml").write_text("""
[[language]]
name = "adapter"
scope = "source.adapter"
file-types = ["adapter"]
[language.debugger]
name = "test"
command = "unused"
transport = "stdio"
templates = [{name="demo", request="launch", args={}}]

[[language]]
name = "empty"
scope = "source.empty"
file-types = ["empty"]
[language.debugger]
name = "test"
command = "unused"
transport = "stdio"
templates = []

[[language]]
name = "port"
scope = "source.port"
file-types = ["port"]
language-servers = []
[language.debugger]
name = "test"
command = "unused"
transport = "tcp"
templates = []
port-arg = ""

[[language]]
name = "noport"
scope = "source.noport"
file-types = ["noport"]
language-servers = []
[language.debugger]
name = "test"
command = "unused"
transport = "tcp"
templates = []
""")
        for ext, trusted, command, error in commands():
            start = root / f"test.{ext}"
            start.write_text("demo\n")
            level = "servers" if trusted else "none"
            (conf / "config.toml").write_text(
                f'[editor.workspace-trust]\nlevel = "{level}"\nprompt = false\n'
            )
            name = "debug-start" if command.split()[0] in ("dbg", "debug-start") else "debug-remote"
            expected = f"'{name}': {error}"
            proc = subprocess.run([EXE, "--json", "--keys", ":" + command + "<ret>", start.name],
                                  cwd=root, env=env, input=b"", check=True, capture_output=True, timeout=10)
            state = json.loads(proc.stdout)
            assert state["error"] and state["status"] == expected, (trusted, command, expected, state["status"])
            if reference:
                for exe in (reference, EXE):
                    steps = [(b":" + command.encode() + b"\r", 5, expected.encode()), (b":qa!\r", 5, None)]
                    try:
                        result = terminal_exit(exe, start, env, steps, status_row=True)
                    except RuntimeError as err:
                        raise AssertionError((exe, trusted, command, expected)) from err
                    assert result == 0, (trusted, command, exe)
            count += 1
    print(f"{count} debugger command error cases passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rustc", nargs="?", const="rustc", help="compare endpoints with Rust SocketAddr")
    parser.add_argument("--reference", type=Path, help="compare both editors in a pseudo-terminal")
    args = parser.parse_args()
    endpoints(args.rustc)
    command_errors(args.reference.absolute() if args.reference else None)


if __name__ == "__main__":
    main()
