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
from clipboard_commands import clipboard_commands, install as install_clipboard
from command_mix import closed_views, command_mix, remembered_columns
from registers import register_cases
from search_commands import search_commands, search_selections, selection_previews, motion_previews, open_regex_prompts
from settings import setting_groups
from keymaps import chords, insert_commands, keymaps, selection_modes, switch_modes, last_edits, mapped_modes
from transforms import (
    adjacent_pairs, argument_commands, command_previews, encoding_commands, insert_edges,
    language_commands, shell_filters, transforms,
)
from viewport_mix import viewport_mix

EXPECTED = {
    "chords": "6f70601b58d69d235344af09579a1acf4cf52ee535a168154241975a4cec6af0",
    "viewport_mix": "415d86e3b3ce7f94438f4fe4a84182691503f637bdbf7bc6429e2408ab25f8d6",
    "clipboard_commands": "9c4560015c1c71f1776c67b698d36ab7473219de7ccac3ac1e7b84a4dd116dd1",
    "closed_views": "9ff15b807bbc88104bedb87be586fd5d8c38e22dd8caf7cd85077bb3177b839b",
    "command_mix": "02367baa11d6077ce0e2e612ca6c698a0afb520dcb6686e1576f23db23d66a31",
    "remembered_columns": "0606ffbdb8c5111384b734990d2bc9389fe33f5a1de4f28943641afc33781bf2",
    "history_positions": "0f58b98ea713dd35cd60b206a2ee85706ebafda345f03a5261ece2f6a3fb9fe5",
    "mapped_modes": "19fc21e877ddce50b19dafc9dbabd5adf76485defffda85b70dc8a16ce95e885",
    "last_edits": "4ae300e2b8ad133451848adb0b33b3f0fa6754903148b26e8acbb4502ae1dc01",
    "switch_modes": "3822db5a49d92512966c6b16b42f978949f3828e5bc4e300f3674c953746684f",
    "selection_modes": "c0b2b1e37f14eb76059aef2f3a1d548cb62e087e3eee58eba388ecdb73bb3d4d",
    "open_regex_prompts": "29618c2133ffe13ced5a45b0ed00cbbe9f337c330d6d35de8bfdfe5c2c61136f",
    "motion_previews": "ac461611dfe18738ac2246ea2bf73bfde9889f29a28f47c2b141c3cea5ce222e",
    "selection_previews": "f387823e7de07e923e56af7b1adb047ed124183a2049e6ebbaa1768f3df75d13",
    "search_commands": "26179fc8e8754df8cbf9f803b5f9100674450baa8b4c6f7fa87263a44fa2eb09",
    "search_selections": "9c20fcd064f02f1b658f7ad83351ccc57e81a6f373c69dab745198e8aec7d711",
    "argument_commands": "eaf6ba3994f35c06b215cc0b11e224678e2505b4fab3439c23bc706fb5266f4a",
    "language_commands": "28beb0c501c9eaeb3e2a1d902f72d7392ec3aada4208a9c0a66d75cc26f7ef8d",
    "typed_options": "21aea99a96642948d55b906eac2c84c2a404fdf3f554f2de45f7fd5620c1ea08",
    "group_options": "b71997388dab8ac69b1488be3dade9b173e0a9da27f47bfb7f1b955594e71f6a",
    "option_edges": "8b2fb748423ddcac1f6439bef6cb9ee5711beee18ed343d652cfa90c9442d381",
    "option_syntax": "7184edc8e028ebacc15755512563307f3df92b631233f33f56fbd1d3fb2bd8e5",
    "option_numbers": "9f5626ed3a0a7b2db3373ce4a3de265c8155744e8d16db6b24409708ff595280",
    "adjacent_pairs": "6ecabcce7739cf6d07bb4623791916aac5df978615358f0168e342b32e42e0ab",
    "insert_commands": "7c67fa89828dfdc47e91c95f0d2b31cf57c312acff945509b123f1f613ae0bc4",
    "keymaps": "864c2fa1590da2f2bfdd9bfc5e6895af795903aecb4785d1879248de2a34ad89",
    "insert_edges": "d784e76f4ff21b3a7689b64e11c9a6553531d79a5652719d2f56d121c62cca48",
    "encoding_commands": "e48153a2d59c09549183c5d3383f77d6dda8bac96e156415eb626f9369a6dfc3",
    "transforms": "e094da199136fa1d23c08744e911ca92f4ce326b73920d9c1f32aa6a0b73529d",
    "command_previews": "4b8837a9621c76137d3b856041d203e92b1ddb21b9a009042e8971158f64d928",
    "shell_filters": "36eb79452841cac307b0dae8d9c261d6b4e1414db22b5bdd517fcb1f58137e55",
    "registers": "9de855f69163dd762d6ae63ccd23dc450bd7eb4b497e6a20cab316b8b2598906",
    "options": "153b584547a358aedcbd96352785c772803a66f24817d4fbe78e36f30d93da24",
    "viewport": "7f65623265fe04cc0542a8e9a33fd1f295d847adbd11cd3ab756285cf61a16b1",
    "windows": "2cf4884bde4ed4557d331e81f878e4831887c071d898d4aee06973675ecb2042",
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


def check(work, name, cases, oracle, expected=None, fields=d.EDITOR_FIELDS):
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
    assert digest == (expected or EXPECTED[name]), (name, digest, "Use --reference for a direct comparison")
    print(f"{len(rows)} {name} sessions passed", flush=True)
    return rows


def history_positions(seed=863004, count=24576):
    from unicode_editing import state

    rng = random.Random(seed)
    edits = """iX<esc> aβ<esc> I.<esc> A!<esc> i👩‍💻<esc> o<esc> 2O<esc> i()<esc>
        i<left>X<right>Y<esc> aλ<home>ç<esc> iü<esc> iλ<ret>λ<esc> i<backspace><esc>
        i<C-w><esc> i<del><esc> ) ( <A-(> <A-)> <A-;> c日<esc> x C <A-C> <A-s>
        d J yP yp R ~ r. ms( mm <C-a> <C-x> <gt> <lt> <C-c>""".split()
    steps = edits + """h l j k w w e b W E B 2w 2b 3e x X % ; v <esc> ~ gh gl gg ge
        gs gj gk 3G <C-s> <C-o> <C-i> <A-s> u u U <A-u> <A-U> g. g. g. 2g. , <A-,>""".split()
    tails = ["g.", "vg.", "g.uU", "g.<C-o>", "g.<C-i>", "g.g.", "ggg.", "geg.", "g.u", "uUg.",
             "g.<esc>iX<esc>g.", "ug.", "<A-u>g.", "<A-U>g.", "uix<esc>g."]
    initial = list(d.initial_states())
    for i in range(count):
        spec = rng.choice(initial) if i % 2 else state(rng)
        keys = rng.choice(edits) + "".join(rng.choices(steps, k=rng.randint(0, 8))) + rng.choice(tails)
        yield dict(spec, keys=keys)


def check_edit_positions(work, oracle):
    cases = list(last_edits())
    # In each group an Insert binding jumps to a committed edit whose
    # scalar index is now beyond EOF. Helix asserts in graphemes.rs.
    starts = [1089, 1161, 2457, 9297, 10593]
    positions = [start + n for start in starts for n in range(3)]
    recovery = [cases[i] for i in positions]
    if oracle:
        for case, ref in zip(recovery, d.reference(oracle, recovery, work), strict=True):
            assert "graphemes.rs" in ref.get("panic", ""), (case, ref)
    output = subprocess.check_output(
        [ROOT / "build/test_cases", "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work, input=d.wire(recovery),
    )
    reports = [json.loads(line) for line in output.splitlines()]
    assert len(reports) == len(recovery)
    for i, index in enumerate(starts):
        jumped, again, undone = reports[3 * i:3 * i + 3]
        end = len(jumped["text"].encode())
        assert jumped["mode"] == "insert" and jumped["selections"] == [[end, end]], cases[index]
        assert again["mode"] == undone["mode"] == "normal", cases[index]
        assert jumped["text"] == again["text"] == undone["text"], cases[index]
        assert undone["selections"] == jumped["selections"], cases[index]
        for report in (jumped, again, undone):
            assert not report["error"] and report["index"] == 0, (cases[index], report)
            for pair in report["selections"]:
                for at in pair:
                    assert 0 <= at <= end
                    report["text"].encode()[:at].decode()
    print(f"{len(recovery)} last edit recovery checks passed", flush=True)
    check(work, "last_edits", [case for i, case in enumerate(cases) if i not in positions], oracle)


def check_boundaries(work):
    # The reference editor panics on these inputs. Keep them separate
    # from the Helix result digests and verify editor invariants and undo.
    text = "one\r\ntwo\r\nthree\r\n"
    cases = []
    for ranges, keys in [
        ([[0, 0]], "l<A-s>gjCymm;2wi<backspace><esc>("),
        ([[0, 1], [5, 3]], "2w~ygj~Rxi<backspace><esc>"),
        ([[17, 17]], "2o}X<down><tab><S-backspace><home><esc>uU"),
        ([[17, 17]], "2o<down><C-h><A-backspace><esc>"),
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
        ([[2, 0], [3, 6]], "aY<esc>eyXw3e<C-a>i<backspace><esc>i<tab><esc>]<space>l"),
        ([[17, 17]], "2o@<S-tab><down><backspace>{<esc>"),
        ([[17, 17]], "2o<down><S-backspace>*<C-u>'u<C-d>*<C-h><esc>"),
    ]:
        cases.append(dict(input=text, ranges=ranges, primary=len(ranges) - 1, keys=keys))
    # A reversed selection spanning the full CRLF buffer used to reach
    # a grapheme assertion in the reference editor. Check both the
    # reported input and the complete undo/redo cycle independently.
    reverse_crlf = '2o<right><backspace><C-d>"<S-tab>\'<esc>'
    for suffix in ("", "uuU", "uuUu", "uuUuU"):
        cases.append(dict(input=text, ranges=[[17, 0]], primary=0, keys=reverse_crlf + suffix))
    # Repeating this insertion underflows Helix's auto-pair adjustment.
    # Check that the pair and the cursor inside it survive undo/redo.
    repeated_pair = "2i<backspace><C-k><A-del><A-d><left>[<backspace><up>(<esc>uU"
    cases.append(dict(input="äßéÉ αβ👩‍💻\n中。\né\n", ranges=[[0, 2], [8, 6]], primary=1, keys=repeated_pair))
    cases.append(dict(input="one\n👩‍💻", ranges=[[4, 15], [15, 15]], primary=0, keys="i<backspace><esc>"))
    output = subprocess.check_output(
        [ROOT / "build/test_cases", "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work, input=d.wire(cases),
    )
    inserted = None
    for case, line in zip(cases, output.splitlines(), strict=True):
        result = json.loads(line)
        assert result["mode"] == "normal" and not result["error"], (case, result)
        assert 0 <= result["index"] < len(result["selections"]), (case, result)
        data = result["text"].encode()
        for pair in result["selections"]:
            for offset in pair:
                assert 0 <= offset <= len(data), (case, result)
                data[:offset].decode()
        if case["keys"].startswith(reverse_crlf):
            state = result["text"], result["selections"], result["index"]
            suffix = case["keys"][len(reverse_crlf):]
            if not suffix:
                inserted = state
                assert result["text"] != text
            elif suffix == "uuUu":
                assert state == (text, [[17, 0]], 0), state
            else:
                assert state == inserted, (state, inserted)
        if case["keys"] == repeated_pair:
            assert result["text"] == "()\n" and result["selections"] == [[1, 2]], (case, result)
        if case["keys"].endswith("<esc>u"):
            assert result["text"] == case["input"] and result["selections"] == case["ranges"]
    print(f"{len(cases)} editor recovery checks passed", flush=True)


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
        options = check(work, "options", commands, oracle)
        names, groups = d.setting_names()
        defaults = {}
        for i, key in enumerate(names + groups):
            assert commands[i]["keys"] == f":get {key}<ret>"
            defaults[key] = json.loads(options[i][d.EDITOR_FIELDS.index("status")])
        for group, cases in setting_groups(defaults):
            check(work, group, cases, oracle)
        if args.settings_only:
            return
        check_boundaries(work)
        check(work, "windows", list(d.window_sequences()), oracle)
        check(work, "viewport", list(viewport_cases()), oracle)
        check(work, "registers", list(register_cases()), oracle)
        check(work, "keymaps", list(keymaps()), oracle)
        check(work, "selection_modes", list(selection_modes()), oracle)
        check(work, "switch_modes", list(switch_modes()), oracle)
        check_edit_positions(work, oracle)
        check(work, "history_positions", list(history_positions()), oracle)
        check(work, "mapped_modes", list(mapped_modes()), oracle)
        # Theme previews need the same bundled runtime on both sides.
        os.environ["HELIX_RUNTIME"] = str(ROOT / "runtime")
        for group in [chords, closed_views, command_mix, remembered_columns, transforms, command_previews, encoding_commands,
                      shell_filters, insert_edges, adjacent_pairs, language_commands, argument_commands, search_commands, search_selections,
                      selection_previews, motion_previews, open_regex_prompts]:
            check(work, group.__name__, list(group()), oracle)
        for group in [viewport_mix, insert_commands]:
            check(work, group.__name__, list(group()), oracle, fields=(*d.EDITOR_FIELDS, "scroll"))
        os.environ["PATH"] = install_clipboard(work) + ":" + os.environ["PATH"]
        check(work, "clipboard_commands", list(clipboard_commands()), oracle)


if __name__ == "__main__":
    main()
