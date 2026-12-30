"""Replay file-backed editor sessions against Helix or a recorded digest."""

import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
EXE = Path(os.environ.get("GOOSELIX_TEST_BIN", ROOT / "build/hx")).absolute()
sys.path.insert(0, str(ROOT / "scripts"))
import differential

REFERENCE = r"""
#![cfg(feature = "integration")]
#![allow(dead_code)]
#[path = "test/helpers.rs"] mod helpers;
use futures_util::StreamExt;
use helix_loader::workspace_trust::WorkspaceTrust;
use helix_term::{args::Args, application::Application};
use helix_view::{input::parse_macro, current_ref, tree::Layout};
use std::io::{BufRead, Write};
use termina::event::{Event, KeyEvent};

#[tokio::test(flavor = "multi_thread",worker_threads = 1)]
async fn buffers() -> anyhow::Result<()> {
    let source = std::fs::File::open(std::env::var("GOOSELIX_INPUT")?)?;
    let mut output = std::fs::File::create(std::env::var("GOOSELIX_OUTPUT")?)?;
    for line in std::io::BufReader::new(source).lines() {
        let spec: serde_json::Value = serde_json::from_str(&line?)?;
        let root = std::path::Path::new(spec["root"].as_str().unwrap());
        helix_stdx::env::set_current_working_dir(root)?;
        let mut args = Args::default();
        for file in spec["files"].as_array().unwrap() {
            args.files.insert(root.join(file.as_str().unwrap()), vec![helix_core::Position::new(0, 0)]);
        }
        args.split = match spec["split"].as_str() {
            Some("vsplit") => Some(Layout::Vertical),
            Some("hsplit") => Some(Layout::Horizontal),
            _ => None,
        };
        let mut app = Application::new(args, helpers::test_config(),Default::default(),
                                        WorkspaceTrust::fully_trusted())?;
        for key in parse_macro(spec["keys"].as_str().unwrap())? {
            app.handle_terminal_event(Ok(Event::Key(KeyEvent::from(key))));
            while let Ok(event) = app.editor.config_events.1.try_recv() {
                app.handle_config_events(event);
            }
            // Model a user waiting for the disk write before their next key.
            app.jobs.finish(&mut app.editor, None).await?;
            while app.editor.write_count > 0 {
                let event = app.editor.save_queue.next().await.unwrap();
                app.editor.write_count -= 1;
                app.handle_document_write(event);
            }
        }
        let (view, doc) = current_ref!(app.editor);
        let sel = doc.selection(view.id);
        let byte = |i| doc.text().char_to_byte(i);
        let ranges: Vec<_> = sel.iter().map(|r| [byte(r.anchor),byte(r.head)]).collect();
        writeln!(output,"{}",serde_json::json!({
            "text": doc.text().to_string(), "selections":ranges, "index":sel.primary_index(),
            "mode":format!("{:?}",app.editor.mode()).to_lowercase(),
            "modified":doc.is_modified(), "views":app.editor.tree.views().count(),
            "buffers":app.editor.documents.len(),
            "buffer_index":app.editor.documents.keys().position(|id| *id == doc.id()).unwrap(),
            "file":doc.path().map(|p| p.to_string_lossy()).unwrap_or_default(),
            "error":app.editor.is_err(),
            "register":app.editor.selected_register.map(|ch| ch as i64).unwrap_or(-1),
            "language":doc.language_name().unwrap_or(helix_view::document::DEFAULT_LANGUAGE_NAME),
            "status":app.editor.status_msg.as_ref().map(|s| s.0.as_ref()).unwrap_or_default()
        }))?;
        tokio::task::yield_now().await;
    }
    Ok(())
}
"""


FIELDS = (*differential.EDITOR_FIELDS, "file")
FILES = {"a.txt": "alpha β\nbaz\nlast\n", "b.txt": "line one\r\n🐻\r\n", "c.txt": "third",
         "nest/d.txt": "four\n"}


def prepare(root):
    root.mkdir()
    (root / "nest").mkdir()
    for name, text in FILES.items():
        path = root / name
        path.write_bytes(text.encode())
        os.utime(path, (1600000000, 1600000000))
    newer = root / "newer.txt"
    newer.write_bytes(b"external\n")
    os.utime(newer, (1600000200, 1600000200))


def snapshot(root, state):
    view = {k: state[k] for k in FIELDS}
    for key in ("file", "status"):
        view[key] = view[key].replace(str(root), "<work>")
    view["disk"] = {p.relative_to(root).as_posix(): None if p.is_dir() else p.read_bytes().decode()
                    for p in root.rglob("*")}
    return view


def reference(oracle, cases, root):
    requests = []
    for i, case in enumerate(cases):
        work = root / str(i)
        prepare(work)
        requests.append(dict(case, root=str(work)))
    # Each session writes real files. A Rust panic must fail the run without
    # retrying earlier sessions in their already modified directories.
    source = root / "in"
    output = root / "out"
    source.write_bytes(differential.wire(requests))
    env = dict(os.environ, GOOSELIX_INPUT=str(source), GOOSELIX_OUTPUT=str(output),
               HELIX_LOG_LEVEL="off")
    subprocess.run([oracle, "--nocapture"], env=env, cwd=root,
                   check=True, timeout=60, stdout=subprocess.DEVNULL)
    rows = [json.loads(row) for row in output.read_bytes().splitlines()]
    assert len(rows) == len(cases)
    return [snapshot(root / str(i), row) for i, row in enumerate(rows)]


def goose(case, root):
    prepare(root)
    flags = ["--" + case["split"]] if case["split"] else []
    home = str(root.parent / "home")
    proc = subprocess.run(
        [EXE, "--json", "--keys", case["keys"], *flags, *case["files"]],
        cwd=root, env=dict(HOME=home, XDG_CONFIG_HOME=home, XDG_DATA_HOME=home,
                           XDG_CACHE_HOME=home, LANG="C.UTF-8", PATH="/usr/bin:/bin",
                           GOOSELIX_LSP="", GOOSELIX_RUNTIME=str(root.parent / "runtime")),
        stdin=subprocess.DEVNULL, capture_output=True, timeout=20,
    )
    if proc.returncode:
        raise RuntimeError(f"{case}: {proc.stderr!r}")
    return snapshot(root, json.loads(proc.stdout))


def command(text):
    return ":" + text + "<ret>"


def scenarios():
    files = list(FILES)[:3]
    operations = (
        "bn", "bp", "o a.txt", "o b.txt", "o c.txt", "o new.txt", "o nest/d.txt",
        "o a.txt b.txt", "o a.txt:2:2", "n", "vs", "hs", "vs a.txt", "hs b.txt",
        "vs nest/d.txt", "vnew", "hnew", "bc", "bc!", "bc a.txt", "bc b.txt", "bc ./c.txt",
        "bc a.txt b.txt", "bc missing.txt", "bc missing.txt b.txt", "bca", "bca!", "bco", "bco!",
        "bco --skip-visible", "bca -s", "rl", "rla", "r a.txt", "r b.txt", "r missing.txt",
        "w", "w saved.txt", "w newer.txt", "w bad/path.txt", "w! bad/path.txt",
        "mv renamed.txt", "mv! new/path.txt", "wbc", "wbc saved.txt", "wa", "w --no-format",
        "cd nest", "pushd nest", "popd", "pwd", "dirs",
    )
    moves = ["gn", "gp", "2gn", "ga", "<C-o>", "<C-i>", "<C-w>w", "<C-w>h",
             "<C-w>v", "<C-w>s", "g.", "x", "ge", "w", "d", "u", "U"]
    actions = [command(op) for op in operations] + moves
    prefixes = ["", "iX<esc>", "wgnge"]
    for split, prefix, key in itertools.product(["", "vsplit", "hsplit"], prefixes, actions):
        yield dict(files=files, split=split, keys=prefix + key)


def mixed(count, seed, write=False):
    rng = random.Random(seed)
    commands = (
        "bn", "bp", "o a.txt", "o b.txt", "o c.txt", "o new.txt", "o nest/d.txt",
        "o a.txt b.txt", "o a.txt:2:2", "n", "vs", "hs", "vs a.txt", "hs b.txt",
        "vs nest/d.txt", "vnew", "hnew", "bc", "bc!", "bc a.txt", "bc b.txt", "bc ./c.txt",
        "bc a.txt b.txt", "bc missing.txt", "bc missing.txt b.txt", "bca", "bca!", "bco", "bco!",
        "bco --skip-visible", "bca -s", "rl", "rla", "r a.txt", "r b.txt", "r missing.txt",
        "cd nest", "pushd nest", "popd", "pwd", "dirs", "cd -", "cd .", "cd xyz",
    )
    moves = ["gn", "gp", "2gn", "ga", "<C-o>", "<C-i>", "<C-w>w", "<C-w>h",
             "<C-w>v", "<C-w>s", "g.", "x", "ge", "w", "d", "u", "U", "x", "w", "gA"]
    edits = ["iA<esc>", "aB<esc>", "geAX<esc>", "x", "w", "d", "u", "U"]
    actions = [command(op) for op in commands] + moves + edits * 2
    for _ in range(count):
        files = rng.sample(list(FILES), rng.randint(1, len(FILES)))
        split = rng.choice(["", "vsplit", "hsplit"])
        keys = "".join(rng.choice(actions) for _ in range(rng.randint(2, 12)))
        if write:
            keys += rng.choice(edits)
            last = rng.choice(["w", "w! new/path.txt", "w saved.txt", "wbc", "wa", "wa!",
                               "w --no-format", "wbc saved.txt", "mv! new/path.txt"])
            keys += command(last)
            if last in ("wa", "wa!"):
                # The last write notification depends on completion order.
                # Compare the resulting disk and buffer state at the next key.
                keys += "<esc>"
        yield dict(files=files, split=split, keys=keys)


# Each digest covers the complete projected Rust states, including disk contents.
# The mixed digest uses the focused pane for the variable reload/undo case.
EXPECTED = {
    "quick": "84e3f38bf86be41fccae3032861449f6c0a49a4ef9d5b5d4c7cf6e20ae7751dd",
    "focused": "e8a2172e843af9dc4f650beec70d196f0074cd687b211b25c4c5a55a7df6e8f7",
    "mixed": "b4af3017e94ae799366734cb74a8a9ebfe199ebe58044e2f332203d448c87e7d",
    "saving": "0032b17d6623e0eea90841d1d626db84217802adb1c7a698632990e1613c72cf",
}


def variable_reload(oracle, case, actual, work):
    # reload_all chooses its history view from a Rust hash map. Confirm
    # a differing result again with the real editor, on clean copies.
    if ":rla<ret>" not in case["keys"] or "u" not in case["keys"]:
        return False
    with tempfile.TemporaryDirectory(dir=work) as directory:
        rows = reference(oracle, [case] * 24, Path(directory))
    return actual in rows


def verify(group, cases, oracle, work):
    digest = hashlib.sha256()
    for start in range(0, len(cases), 48):
        part = cases[start:start + 48]
        with tempfile.TemporaryDirectory(dir=work) as directory:
            folder = Path(directory)
            if oracle:
                expected = reference(oracle, part, folder)
            for i, case in enumerate(part):
                actual = goose(case, folder / f"goose-{i}")
                if oracle and expected[i] != actual:
                    if variable_reload(oracle, case, actual, work):
                        print(f"{group} case {start + i} matched a second Rust reload outcome")
                    else:
                        diff = {k: (v, actual.get(k)) for k, v in expected[i].items()
                                if actual.get(k) != v}
                        raise AssertionError((group, start + i, case, diff))
                row = json.dumps(actual, sort_keys=True, ensure_ascii=False)
                digest.update(row.encode() + b"\n")
    actual_hash = digest.hexdigest()
    if EXPECTED.get(group) != actual_hash:
        raise AssertionError((group, actual_hash))
    print(f"{len(cases)} {group} file sessions passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--reference", type=Path, help="Build and run the pinned Helix source")
    source.add_argument("--oracle", type=Path, help="Already built file-session test executable")
    parser.add_argument("--quick", action="store_true", help="Run the focused subset only")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        oracle = args.oracle.resolve() if args.oracle else None
        if args.reference:
            oracle = differential.build(args.reference.resolve(), work, REFERENCE, expose=("jobs: Jobs,",))
        cases = list(scenarios())
        if args.quick:
            verify("quick", cases[::7], oracle, work)
        else:
            verify("focused", cases, oracle, work)
            verify("mixed", list(mixed(1800, 42121)), oracle, work)
            verify("saving", list(mixed(450, 56351, True)), oracle, work)


if __name__ == "__main__":
    main()
