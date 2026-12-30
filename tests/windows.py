#!/usr/bin/env python3
"""Replay Helix's prompt and window results without requiring Rust.

For a new reference revision, run --reference ../helix to compare each case
with the real editor before checking the digest of the complete result set.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import differential as d
from registers import register_cases
from settings import setting_groups
from keymaps import keymaps
from transforms import (
    adjacent_pairs, command_previews, encoding_commands, insert_edges, shell_filters, transforms,
)

EXPECTED = {
    "typed_options": "d384858b5c420a2219fcc92b4f4c2fba8832ca2f927bd8c08220af3dbf56f799",
    "group_options": "131ef2fbffaecde8d92904b032a918c82dbc810fbb035e5b08d0ecf8c24fcd8b",
    "option_edges": "f8cb0bd74a7383b65dbbf970b9fe1c98503b006f0adb53cb1cf38d72590019f7",
    "option_syntax": "a9b5a344e49d1a50f115f4874d80502777ee781b5101bdd5eb0431daea92f9e6",
    "option_numbers": "fba785a630a2aa6713a0ab2dade46261966ea4e33cf96bd31dcc17c4b851a6e6",
    "adjacent_pairs": "75fd93c351e815391308495f88562df33f82a3fa0b3b3ab0ede7f32a68816584",
    "keymaps": "3b5da5ebb81b01278af42470630771f16e6f2d660308f2d864fbe1821b2b0fa3",
    "insert_edges": "d239e6e7ecfa2c958b561535e7438b1ee57caa3c83e59414901aa905eedb0da0",
    "encoding_commands": "548c78ffcda419281b5f10cf752b60fed7a845cdd1b8d20ba52f6028fb9be7de",
    "transforms": "a156c611ba0370a5f75d6a4e636d07bc2462d1be3d0ef929d07e0e11688a76ef",
    "command_previews": "1208709cf561e0a17640c7832d681fd404910110e77424c85dfb9477f36c6f3b",
    "shell_filters": "fe6d92fbb43afcf85e55b1b2b8df68d4099cdd473a664098cf5d80f7aee8cca0",
    "registers": "564528a060fa7f0af98c209eea0530113369bf8119bdf96e765d32ba3b8fa88b",
    "options": "52f987744c1e56b863d8e26b13d453d923cb5f63d31a7f55ea9d7c9f1027d66d",
    "viewport": "b45eeaf7741e99c233090b55d6f4437bce7bb0edfceb66f89be3403b52681b80",
    "windows": "8a08640ad75a36f153d78dbdc79b5181bf1e20db5163bc146417a47588e4fe5b",
}


def viewport_cases():
    # The integration backend has a 120x150 screen. Exercise placements
    # near both file boundaries, paging, counts, splits, and selection mode.
    text = "".join(f"{i:04d} {'A' * (i % 9)}\n" for i in range(411))
    starts = [0, 5, text.index("0200"), text.index("0392") + 2]
    actions = """
        gt gc gb 5gt 5gb zz zb zt zj zk 6zj 12zk <C-d> <C-u> <C-b> <C-f>
        j k 2j 20j 77k 2w gl gg ge 197gg 2<C-d> 3<C-f>
    """.split()

    def case(pos, keys):
        return dict(input=text, primary=0, ranges=[[pos, pos + 1]], keys=keys)

    for pos in starts:
        for prefix in ["", "jj", "200gg", "ge", "zz", "<C-d>", "<C-f>", "v", ":hs<ret>"]:
            for key in actions:
                yield case(pos, prefix + key)
    rng = random.Random(8261)
    for _ in range(1200):
        pos = rng.choice(starts)
        yield case(pos, "".join(rng.choices(actions, k=rng.randint(2, 7))))


def check(work, name, cases, oracle, fields):
    binary = ROOT / "build/test_cases"
    output = subprocess.check_output(
        [binary, "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work, input=d.wire(cases),
    )

    def project(state):
        return [state[field] for field in fields]

    rows = [project(json.loads(line)) for line in output.splitlines()]
    assert len(rows) == len(cases)
    if oracle:
        # Limit the number of global application hooks per Rust process.
        chunks = [cases[i:i + 32] for i in range(0, len(cases), 32)]
        with ThreadPoolExecutor(max_workers=3) as pool:
            groups = pool.map(lambda group: d.reference(oracle, group, work), chunks)
            reference = [row for group in groups for row in group]
        for case, got, ref in zip(cases, rows, reference, strict=True):
            assert "panic" not in ref, (case, ref)
            assert project(ref) == got, (case, ref, got)
    encoded = json.dumps(rows, separators=(",", ":"), ensure_ascii=False).encode()
    digest = hashlib.sha256(encoded).hexdigest()
    if oracle:
        print(f"Reference {name} digest: {digest}", flush=True)
    assert digest == EXPECTED[name], (name, digest, "Use --reference for a direct comparison")
    print(f"{len(rows)} {name} sessions passed", flush=True)
    return rows


def check_boundaries(work):
    # The reference editor hits the grapheme boundary assertion on these
    # inputs. Keep them separate from the Helix result digests and check
    # only editor invariants and basic undo behavior.
    text = "one\r\ntwo\r\nthree\r\n"
    cases = []
    for ranges, keys in [
        ([[17, 17]], "2o<down>u<C-u><C-h>}<home><esc>uuU"),
        ([[17, 17]], "2o<right><C-h><C-u><backspace><C-s><esc>"),
        ([[8, 8]], "wn<C-x><A-;>o<esc>Ci<backspace><esc>,y<esc>"),
        ([[17, 0]], "2ou<S-tab><down>]@<C-h><end><A-backspace><backspace><esc>uU"),
        ([[2, 0], [3, 6]], "2o<A-d><down><C-h><C-j>é<A-del>*<esc>uuU"),
        ([[2, 0], [3, 6]], "2o<A-d>é<down><backspace>X<C-w><esc>u"),
        ([[2, 0], [3, 6]], "2o<A-del><space><C-w><down><backspace><A-d>中<C-w><esc>"),
        ([[17, 0]], '2o<down><backspace><A-d><A-del>"<esc>'),
        ([[17, 17]], "2o<right>u<A-backspace><backspace>u<C-u>,X<C-d><esc>uuU"),
        ([[2, 0], [3, 6]], "2o<end><A-del><right><C-h><right>*<up><esc>uuU"),
        ([[8, 8]], "n<A-C>2wmmi<backspace><esc>y"),
        ([[17, 0]], "2o,<C-w><down>]<A-backspace><S-backspace><esc>u"),
        ([[17, 17]], "2o<down><S-backspace><right><left><C-s><tab><esc>"),
        ([[0, 1], [5, 3]], "<C-a>2w<C-c>gj<A-;>xi<backspace><esc>f<space>"),
        ([[17, 17]], "2o@<S-tab><down><backspace>{<esc>"),
        ([[17, 17]], "2o<down><S-backspace>*<C-u>'u<C-d>*<C-h><esc>"),
    ]:
        cases.append(dict(input=text, ranges=ranges, primary=len(ranges) - 1, keys=keys))
    cases.append(dict(input="one\n👩‍💻", ranges=[[4, 15], [15, 15]], primary=0, keys="i<backspace><esc>"))
    output = subprocess.check_output(
        [ROOT / "build/test_cases", "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work, input=d.wire(cases),
    )
    for case, line in zip(cases, output.splitlines(), strict=True):
        result = json.loads(line)
        assert result["mode"] == "normal" and not result["error"], (case, result)
        assert 0 <= result["index"] < len(result["selections"]), (case, result)
        data = result["text"].encode()
        for pair in result["selections"]:
            for offset in pair:
                assert 0 <= offset <= len(data), (case, result)
                data[:offset].decode()
        if case["keys"].endswith("<esc>u"):
            assert result["text"] == case["input"] and result["selections"] == case["ranges"]
    print(f"{len(cases)} grapheme boundary recovery checks passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--reference", type=Path)
    source.add_argument("--oracle", type=Path)
    parser.add_argument("--settings-only", action="store_true", help="Run the command and configuration checks")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = args.oracle.resolve() if args.oracle else None
        if args.reference:
            oracle = d.build(args.reference.resolve(), work)
        # Match the integration backend without inheriting desktop clipboard
        # providers, user grammars or a caller's workspace configuration.
        os.environ.clear()
        os.environ.update(HOME=tmp, PATH="/usr/bin:/bin", LANG="C.UTF-8")
        commands = list(d.commands())
        options = check(work, "options", commands, oracle, (*d.FIELDS, "status"))
        fields = (*d.FIELDS, "status", "modified", "views", "buffers", "buffer_index")
        names, groups = d.setting_names()
        defaults = {}
        for i, key in enumerate(names + groups):
            assert commands[i]["keys"] == f":get {key}<ret>"
            defaults[key] = json.loads(options[i][-1])
        for group, cases in setting_groups(defaults):
            check(work, group, cases, oracle, fields)
        if args.settings_only:
            return
        check_boundaries(work)
        check(work, "windows", list(d.window_sequences()), oracle, fields)
        check(work, "viewport", list(viewport_cases()), oracle, fields)
        check(work, "registers", list(register_cases()), oracle, fields)
        check(work, "keymaps", list(keymaps()), oracle, fields)
        # Theme previews need the same bundled runtime on both sides.
        os.environ["HELIX_RUNTIME"] = str(ROOT / "runtime")
        for group in [transforms, command_previews, encoding_commands, shell_filters, insert_edges, adjacent_pairs]:
            check(work, group.__name__, list(group()), oracle, fields)


if __name__ == "__main__":
    main()
