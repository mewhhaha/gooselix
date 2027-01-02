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
EXE = Path(os.environ.get("GOOSE_HELIX_TEST_BIN", ROOT / "build/gx")).absolute()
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
    helix_loader::initialize_config_file(None);
    helix_loader::initialize_log_file(None);
    let source = std::fs::File::open(std::env::var("GOOSE_HELIX_INPUT")?)?;
    let mut output = std::fs::File::create(std::env::var("GOOSE_HELIX_OUTPUT")?)?;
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
        // Fixture paths start as plain text. Reuse the fork's built-in
        // language profiles for :lang, :open and path changes after startup.
        use std::sync::{Arc, OnceLock};
        static LOADER: OnceLock<Arc<helix_core::syntax::Loader>> = OnceLock::new();
        let loader = LOADER.get_or_init(|| Arc::new(helix_core::config::default_lang_loader()));
        app.editor.syn_loader.store(loader.clone());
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
        if spec["wait"] == true {
            // No language server is running. The navigation job reports
            // an error asynchronously. Startup callbacks can arrive first.
            tokio::time::timeout(std::time::Duration::from_secs(5), async {
                while !app.editor.is_err() {
                    let callback = app.jobs.callbacks.recv().await.expect("callback channel closed");
                    app.jobs.handle_callback_batch(
                        &mut app.editor, &mut app.compositor, Ok(Some(callback)),
                    );
                }
            }).await?;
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
ENCODED_FILES = {
    "u8.txt": b"\xef\xbb\xbf" + "αβ😀אב\nÉ ç日\n".encode(),
    "ul.txt": b"\xff\xfe" + "AB漢字😃\n".encode("utf-16le"),
    "ub.txt": b"\xfe\xff" + "AB漢字😃\n".encode("utf-16be"),
    "latin.txt": b"caf\xe9 et Fran\xe7ais\n",
    "un.txt": "日😃日ඞ¥😃¥\\😃\x1b高\x0e🎅\x0f€\ue5e5\nα〜\n".encode(),
    "jis.txt": "東京日本語\n".encode("iso2022_jp"),
}


CONFIG = """root = true
[*.txt]
indent_style = space
indent_size = 3
end_of_line = crlf
trim_trailing_whitespace = true
insert_final_newline = false
max_line_length = 14
[ec.txt]
charset = latin1
[utf.txt]
charset = utf-16le
[be.txt]
charset = utf-16be
[bom.txt]
charset = latin1
[other.txt]
charset = utf-8
indent_size = 7
end_of_line = lf
"""
CONFIG_FILES = {
    ".editorconfig": CONFIG.encode(),
    "ec.txt": b"a line with caf\xe9   \nanother long line in my file    ",
    "utf.txt": "a short \n\tβ      \n".encode("utf-16le"),
    "be.txt": "a short \r\n\tβ      \r\n".encode("utf-16be"),
    "bom.txt": b"\xef\xbb\xbf" + "Some text α🍎α    \n".encode(),
    "other.txt": "other line '.   \n        hello!\n".encode(),
    "nest/.editorconfig": (b"[*]\ncharset = utf-16be\nindent_style = tab\n"
                           b"insert_final_newline = true\ntrim_trailing_whitespace = false\n"),
}


def prepare(root, files, config=False):
    root.mkdir()
    (root / "nest").mkdir()
    contents = {name: text.encode() for name, text in FILES.items()}
    if any(name in ENCODED_FILES for name in files):
        contents.update(ENCODED_FILES)
    if config:
        contents.update(CONFIG_FILES)
        # Config::load_default requires a user file for :config-reload.
        home = root.parent / "home/helix"
        home.mkdir(parents=True, exist_ok=True)
        (home / "config.toml").write_text("[editor.lsp]\nenable=false\n")
    for name, data in contents.items():
        path = root / name
        path.write_bytes(data)
        os.utime(path, (1600000000, 1600000000))
    newer = root / "newer.txt"
    newer.write_bytes(b"external\n")
    os.utime(newer, (1600000200, 1600000200))


def disk_contents(path):
    if path.is_dir():
        return None
    data = path.read_bytes()
    try:
        return data.decode()
    except UnicodeDecodeError:
        # Keep the digest and failure output unambiguous for binary files.
        return {"hex": data.hex()}


def snapshot(root, state):
    view = {k: state[k] for k in FIELDS}
    for key in ("file", "status"):
        view[key] = view[key].replace(str(root), "<work>")
    view["disk"] = {p.relative_to(root).as_posix(): disk_contents(p)
                    for p in root.rglob("*")}
    return view


def reference(oracle, cases, root):
    requests = []
    for i, case in enumerate(cases):
        work = root / str(i)
        prepare(work, case["files"], case.get("config"))
        requests.append(dict(case, root=str(work)))
    # Each session writes real files. A Rust panic must fail the run without
    # retrying earlier sessions in their already modified directories.
    source = root / "in"
    output = root / "out"
    source.write_bytes(differential.wire(requests))
    home = str(root / "home")
    env = dict(os.environ, GOOSE_HELIX_INPUT=str(source), GOOSE_HELIX_OUTPUT=str(output),
               HOME=home, XDG_CONFIG_HOME=home, XDG_CACHE_HOME=home, XDG_DATA_HOME=home,
               HELIX_RUNTIME=str(ROOT / "runtime"), HELIX_LOG_LEVEL="off")
    subprocess.run([oracle, "--nocapture"], env=env, cwd=root,
                   check=True, timeout=60, stdout=subprocess.DEVNULL)
    rows = [json.loads(row) for row in output.read_bytes().splitlines()]
    assert len(rows) == len(cases)
    return [snapshot(root / str(i), row) for i, row in enumerate(rows)]


def goose(case, root):
    prepare(root, case["files"], case.get("config"))
    flags = ["--" + case["split"]] if case["split"] else []
    home = str(root.parent / "home")
    proc = subprocess.run(
        [EXE, "--json", "--keys", case["keys"], *flags, *case["files"]],
        cwd=root, env=dict(HOME=home, XDG_CONFIG_HOME=home, XDG_DATA_HOME=home,
                           XDG_CACHE_HOME=home, LANG="C.UTF-8", PATH="/usr/bin:/bin",
                           GOOSE_HELIX_LSP="", GOOSE_HELIX_RUNTIME=str(root.parent / "runtime")),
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


def configuration_edits():
    """Edit the current project's settings without closing the original document."""
    paths = ["ec.txt", "be.txt", "bom.txt", "a.txt", "other.txt"]
    update = (":o .editorconfig<ret>%croot=true<ret>[*]<ret>indent_style=space<ret>indent_size=6<ret>"
              "trim_trailing_whitespace=false<ret>insert_final_newline=true<ret>max_line_length=7<ret>"
              "charset=utf-16be<ret>end_of_line=lf<esc>:wbc<ret>")
    for path, refresh, result in itertools.product(
        paths,
        ["", ":rl<ret>", ":lang python<ret>", ":config-reload<ret>",
         ":config-reload<ret>:rl<ret>", ":config-reload<ret>:lang python<ret>", ":w saved.txt<ret>",
         ":set editor-config false<ret>:config-reload<ret>:rl<ret>", ":set editor-config false<ret>:w saved.txt<ret>"],
        [":encoding<ret>", ":indent-style<ret>", ":line-ending<ret>", "o<tab>b    <esc>",
         "i<tab>β<esc>:w<ret>", "A<ret>X  <esc>:w<ret>", ":w<ret>", "%:reflow<ret>"],
    ):
        yield dict(files=[path], split="", keys=update + refresh + result, config=True)


def settings_commands():
    """Move and reload while preserving live document choices under EditorConfig."""
    files = ["ec.txt", "utf.txt", "be.txt", "bom.txt", "other.txt", "a.txt", "b.txt", "nest/new.txt"]
    for file, prefix, suffix in itertools.product(
        files,
        ["", ":rl<ret>", ":lang python<ret>", ":lang text<ret>", ":encoding utf-8<ret>",
         ":encoding windows-1252<ret>:rl<ret>", ":set editor-config false<ret>", ":set editor-config false<ret>:lang python<ret>",
         ":indent-style 6<ret>:rl<ret>", ":line-ending lf<ret>:lang rust<ret>", ":w nest/sub.txt<ret>",
         ":mv! nest/sub.txt<ret>", ":w saved.txt<ret>", ":mv! renamed.txt<ret>"],
        [":encoding<ret>", ":indent-style<ret>", ":line-ending<ret>", "o<tab>b    <esc>", "i<tab>β<esc>:w<ret>",
         "A<ret>X  <esc>:w<ret>", ":w<ret>", "%:reflow<ret>", ":encoding utf-8<ret>:rl<ret>:encoding<ret>"],
    ):
        yield dict(files=[file], split="", keys=prefix + suffix, config=True)


def metadata():
    """Language detection and the active encoding follow the document."""
    files = list(FILES)[:3]
    changes = ["lang rust", "lang python", "lang text", "lang bad", "encoding windows-1252",
               "encoding utf-16le", "encoding shift_jis", "encoding big5", "encoding utf8",
               "encoding garbage", "encoding replacement"]
    moves = ["gn", "gngp", "ga", "<C-w>w", "<C-w>w<C-w>w<C-w>w", "w", "ge", "u",
             '"a', '"β', '"#', '"%']
    commands = [
        "lang", "encoding", "char", "rl", "rla", "n", "vs", "w", "w saved.rs", "w saved.txt",
        "w! ./nest/saved.py", "mv ./temp.rs", "o file.go", "o b.txt", "o a.txt", "bc", "bc!",
        "bca", "bco",
    ]
    suffixes = [
        "", *map(command, commands), *moves, ":rl<ret>u", ":rl<ret>:encoding<ret>",
        ":rl<ret>:char<ret>", "gn:rl<ret>gp", "gn:rla<ret>gp", "gn:lang python<ret>gp",
        ":vs<ret>:lang rust<ret><C-w>w", ":w<ret>:rl<ret>", ":w<ret>:rl<ret>:encoding<ret>",
        ":w saved.rs<ret>:lang<ret>",
    ]
    for split, start in [("", ""), ("vsplit", "iX<esc>"), ("hsplit", "wgnge")]:
        for op, other in itertools.product(changes, suffixes):
            yield dict(files=files, split=split, keys=start + command(op) + other)


def encoded():
    """Compare reloads, writes, reopening and undo on non-UTF-8 files."""
    encodings = ["", "utf-8", "utf-16le", "utf-16be", "ISO-2022-JP", "windows-1252", "Big5",
                 "shift_jis", "GBK", "gb18030", "EUC-KR", "replacement"]
    commands = [
        ":encoding<ret>", ":char<ret>", ":rl<ret>", ":rl<ret>:encoding<ret>", ":rl<ret>u",
        ":rl<ret>:w<ret>", ":rl<ret>:encoding utf-8<ret>:w<ret>", ":w<ret>", ":w<ret>:rl<ret>",
        ":w<ret>:rl<ret>u", ":w z.py<ret>", ":w test.txt<ret>:bc<ret>:o test.txt<ret>:encoding<ret>",
    ]
    for name, encoding, keys in itertools.product(ENCODED_FILES, encodings, commands):
        start = command("encoding " + encoding) if encoding else ""
        yield dict(files=[name], split="", keys=start + keys)


def file_arguments():
    """Distinguish omitted paths, empty expansions and missing parents."""
    files = ["a.txt", "b.txt"]
    commands = [
        "open", "vsplit", "hsplit", "read", "write", "write!", "write-buffer-close",
        "write-buffer-close!", "write-quit", "exit", "move", "move!", "buffer-close",
        "buffer-close!", "cd", "pushd",
    ]
    values = [
        "''", '""', "-- ''", "%reg{x}", "'' ''", "' '", "--", "missing.txt", "nest/z.txt",
        "nest", "nest/", "a.txt:2:2", "file with space", "a.txt/child", "'-x'", ":1", ":1:1",
    ]
    for cmd, value in itertools.product(commands, values):
        if cmd in ("cd", "pushd") and value == "--":
            continue  # Stay within the fixture directory.
        # The adapter needs a remaining view to inspect after :wq and :x.
        split = "vsplit" if cmd in ("exit", "write-quit") else ""
        yield dict(files=files, split=split, keys="iX<esc>" + command(cmd + " " + value))
    for cmd in ("o", "vs", "hs"):
        for args in ("'' a.txt", "b.txt ''", "'' b.txt", "a.txt '' b.txt", "b.txt :12:3"):
            yield dict(files=files, split="", keys=command(cmd + " " + args))


def write_arguments():
    """Run each command with and without a pending edit."""
    commands = ["w", "w!", "wq", "wq!", "x", "x!", "wbc", "wbc!", "mv", "mv!"]
    values = [
        "", " ''", " -- ''", " final.name", " ./other.name", " mia/p", " nest", " .", " ./",
        " a.txt/sub", " a.txt/sub/file", " nest/d.txt/child", " --no-format ''",
        " --no-code-actions ''",
    ]
    for cmd, arg, start in itertools.product(commands, values, ["", "iX<esc>"]):
        yield dict(files=["a.txt", "b.txt"], split="vsplit", keys=start + command(cmd + arg))


def read_commands():
    """Insert complete files at directed selections and exercise undo and save."""
    files = ["a.txt", "u8.txt", "b.txt"]
    positions = [
        "", "w", "ge", "evl", "wwvbh", "%", "%s[a-z]+<ret>", "%sa<ret>", "C", "CC", "V",
        "iZ<esc>", "a🌊<esc>", ":vs<ret>j", "gnge", "gngn", "gngn%C",
    ]
    paths = [
        "a.txt", "b.txt", "c.txt", "nest/d.txt", "u8.txt", "ul.txt", "ub.txt", "un.txt",
        "jis.txt", "latin.txt", "newer.txt", "a.txt:1", "missing.txt",
    ]
    for prefix, filename, suffix in itertools.product(positions, paths, ["", "u", "uU", ":w<ret>", ":r c.txt<ret>u"]):
        yield dict(files=files, split="", keys=prefix + command("r " + filename) + suffix)
    codecs = ["utf-16le", "utf-16be", "utf8", "windows-1252", "shift_jis", "iso-2022-jp", "gb18030"]
    for codec, filename, suffix in itertools.product(codecs, paths[:10], ["", "u", ":w<ret>"]):
        keys = command("encoding " + codec) + "%sa<ret>" + command("read " + filename) + suffix
        yield dict(files=files, split="hsplit", keys=keys)


def open_multiple(actions, wait=False):
    for cmd, args, suffix in itertools.product(
        ["o", "vs", "hs"],
        [
            "b.txt:2 a.txt:2:3", "b.txt:1:4 b.txt:2:2", "a.txt:2 a.txt:3 a.txt:1", "c.txt nest/d.txt:3",
            "b.txt:1:2 c.txt:1:2 b.txt:1:3", "a.txt:2 b.txt:2 c.txt:1:2", "c.txt a.txt/x:2",
            "a.txt/x c.txt", "file.tmp b.txt",
        ],
        actions,
    ):
        keys = "gniX<esc>" + command(cmd + " " + args) + suffix
        yield dict(files=["a.txt", "b.txt"], split="vsplit", keys=keys, wait=wait)


def open_commands():
    """Resolve colon suffixes in existing, modified, split and new buffers."""
    positions = [
        "", ":", "::", ":1", ":1:", ":1:1", ":1:6:", ":1:7", ":1:8", ":2:0", ":2:1",
        ":2:2", ":2:4", ":3", ":4:10", ":0", ":-2", ":+4", ":+1:+5", ":0002:03",
        ":1:1:2", ":1::", ":2:", "::2", ":1:2::", ":1:2:3:", ":2:x", ":x:3",
        ":x:0001:02", ": 2 : 3", ":2:18446744073709551616", ":18446744073709551616",
    ]
    for cmd, path, location, prefix in itertools.product(
        ["o", "vs", "hs"], ["a.txt", "b.txt", "nest/d.txt", "sample.rs", "missing.txt"],
        positions, ["ggw", "gnge", "iΩ<esc>"],
    ):
        keys = prefix + command(cmd + " '" + path + location + "'")
        yield dict(files=["a.txt", "b.txt"], split="", keys=keys)
    yield from open_multiple(["", "gn", "gp", "<C-w>w", "<C-o>", "<C-i>", "ga"])


def goto_files():
    """Quoted local names, multiple selections and paths relative to a nested file."""
    for name in ["b.txt", "a.txt", "nest/d.txt", "missing.txt", "lib.rs", "日本語.txt", "base file.txt"]:
        for move, layout, wrap in itertools.product(
            ["%", "gg", "ge", "ggl", "geh", "gg3l", "%<A-;>"],
            ("gf", "<C-w>f", "<C-w>F"), ("@", "'@'", "(@)", " @ ", "x=@,"),
        ):
            text = wrap.replace("@", name).replace(" ", "<space>")
            yield dict(files=["a.txt", "b.txt"], split="", keys="%c" + text + "<esc>" + move + layout)

    for targets in [
        ("b.txt", "c.txt"), ("a.txt", "b.txt"), ("b.txt", "b.txt"), ("c.txt", "a.txt", "b.txt"),
        ("b.txt", "nest/d.txt", "lib.rs"), ("nest/d.txt", "missing.txt"), ("lib.rs", "lib.py"),
        ("b.txt", "", "c.txt"), ("d.txt", "../a.txt", "../c.txt"), ("café.txt", "café.txt"),
        (" b.txt ", "  c.txt "), ("b.txt", "a.txt", "b.txt", "a.txt"),
    ]:
        first = "nest/d.txt" if targets[0] == "d.txt" else "a.txt"
        text = "<ret>".join(targets).replace(" ", "<space>")
        for layout, extra, split in itertools.product(
            ("gf", "<C-w>f", "<C-w>F"), ("", "<C-o>", "ga", "<C-w>w", "gp", "gn"), ("", "vsplit"),
        ):
            keys = "%c" + text + "<esc>%<A-s>" + layout + extra
            files = [first, "b.txt"]
            if split and first == "nest/d.txt":
                files.reverse()  # Keep both relative paths inside this session's directory.
            yield dict(files=files, split=split, keys=keys)


def navigation():
    """These unserved requests deliver their status via an editor callback."""
    yield from open_multiple(["gd", "gD", "gy", "gi", "gr"], wait=True)


def last_modified():
    """`gm` only returns to buffers whose text was replaced since their last visit."""
    commands = ["lang make", "lang text", "sort", "format", "reflow 200", "line-ending crlf", "encoding utf-16le",
                "indent-style 2", "reload", "w", "set-register a b", "earlier 1", "later 1", "sh echo a", "pipe cat"]
    edits = ["", "R", "&", "d", "J", "yR", "~~", "xdu", "xduU", "iX<backspace><esc>", "<gt>", "<lt>", "i<esc>"]
    for edit, visit in itertools.product(
        edits + [command(name) for name in commands],
        ["gm", ":o b.txt<ret>gm", ":o b.txt<ret>gaJ:o Makefile<ret>gmgm"],
    ):
        yield dict(files=["a.txt"], split="vsplit", keys=edit + visit.replace(" ", "<space>"))


def long_paths():
    """Linux limits one component to 255 bytes, regardless of scalar count."""
    block = "a" * 256
    names = [
        block, "nest/" + block, block + "/name", "a.txt/" + block, "🐶" * 64, "b" * 255,
        "7" * 180 + "/new.txt", "🐶" * 63 + "αa", "nest/" + block + "/file",
    ]
    for cmd, name in itertools.product(
        ["w", "w!", "wbc", "wbc!", "wq", "wq!", "mv", "mv!", "r", "cd", "pushd", "bc", "o", "vs", "hs"],
        names,
    ):
        keys = "iX<esc>" + command(cmd + " " + name)
        yield dict(files=["a.txt", "b.txt"], split="vsplit", keys=keys)


def nul_paths():
    """An expansion inside double quotes may introduce a NUL in any component."""
    args = [
        "%u{0}", '"a.txt%u{0}def"', '"%u{0}a.txt"', '"nest/d.txt%u{0}def"',
        '"nest/%u{0}d.txt"', '"nest%u{0}/d.txt"', '"new%u{0}/d.txt"', '"a.txt/%u{0}def"',
        '"nest/%u{0}/file.txt"', '"a.txt%u{0}/file.txt"', '"%u{0}/file.txt"',
    ]
    for cmd, arg, prefix in itertools.product(
        ["r", "w", "w!", "mv", "mv!", "x", "x!", "wq", "wq!", "wbc", "wbc!", "bc", "bc!", "cd", "pushd"],
        args, ["", "iX<esc>"],
    ):
        keys = prefix + command(cmd + " " + arg)
        yield dict(files=["a.txt", "b.txt"], split="vsplit", keys=keys)


def replacements():
    """Save over files that are not open. Only a newer file needs an exclamation mark."""
    prefixes = ["", "iX<esc>", ":w saved.txt<ret>", ":w b.txt<ret>", ":w saved.txt<ret>:w b.txt<ret>",
                ":mv c.txt<ret>", ":mv! c.txt<ret>", ":n<ret>iY<esc>", ":tutor<ret>", ":o new.txt<ret>"]
    writes = ["w", "w!", "wbc", "wbc!", "w --no-format"]
    targets = ["b.txt", "newer.txt", "a.txt", "saved.txt", "nest/d.txt", "nest", ".", "c.txt"]
    for prefix, target, suffix in itertools.product(prefixes, targets, ["", ":w<ret>", ":w a.txt<ret>"]):
        # The other buffer is still open after these. Saving over it is refused.
        if prefix[:2] in (":n", ":t", ":o") and "a.txt" in target + suffix:
            continue
        # Whether the folder is newer than the last save depends on the clock tick.
        if ":w" in prefix and target == ".":
            continue
        # The fork lets a buffer without a file take over another file's path.
        for op in writes if prefix.startswith(":o") else writes + ["mv", "mv!"]:
            yield dict(files=["a.txt"], split="", keys=prefix + command(op + " " + target) + suffix)
    for op, target in itertools.product(writes, ["/dev/null", "/dev/full"]):
        yield dict(files=["a.txt"], split="", keys=command(op + " " + target))


def quoted_paths():
    """Commands echo some file names literally and debug-quote others."""
    parts = [
        "x", "é", "e\u0301", "語 🙂", "☃️", "👩‍💻", "‧", "a\u00a0b", "A\u200bB", "نصّ",
        "आँख", "Σﬂ", "hi'", "a'b", 'x"y', r"a\b", "a%#b", "#abc", "$NAME", "$", "ΔΩ",
        "␀", "🙈", "t\u2009t", "𐐒æλ", "x:1", "x:2:2", " x ", "-x",
    ]
    files = ["a.txt", "b.txt"]
    for part in parts:
        arg = "'" + part.replace("'", "''") + ".txt'"
        for cmd in ("o", "vs", "read", "write", "write-buffer-close", "move", "move!", "bc", "cd", "pushd"):
            yield dict(files=files, split="", keys="iX<esc>" + command(cmd + " " + arg))
        for keys in (
            ":o @<ret>:rl<ret>", ":o @<ret>iX<esc>:q<ret>", ":o @<ret>iX<esc>:bc<ret>",
            ":o @<ret>iX<esc>:bca<ret>", ":o @<ret>iX<esc>:qa<ret>",
            ":o @<ret>:echo %{buffer_name}<ret>", ":o @<ret>:echo %{file_path_absolute}<ret>",
            ":w @<ret>:w<ret>", ":w @<ret>:bc<ret>:o @<ret>", ":o @<ret>iZ<esc>:bc!<ret>",
            ":o @<ret>:lang<ret>",
        ):
            yield dict(files=files, split="", keys=keys.replace("@", arg))


# Each digest covers the complete projected Rust states, including disk contents.
# The mixed digest uses the focused pane for the variable reload/undo case.
EXPECTED = {
    "replacements": "e1f5cd3a0a5852e4111f08dd4a0b8d720988dffebb0616477a2970e18516a1c4",
    "last_modified": "8757a87d869b5e78d0c4bff90eac9141dc09c8e3f5961323b887bfd794eccaf3",
    "overwrites": "dc25ac0b6112c3ad1e4c0bbf0648f94e19844cae4d70eb3cdfb9d9628502aebb",
    "goto_files": "6676e3202c0a9dd365011a2ad145598054e680090a6dde40d386d6dd1a2f982e",
    "links": "a11d4e57499bdf03e0bd5a0065bfb44dbd4d082168fac11824f05d362a8f4cc7",
    "configuration_edits": "7a99f566dd6995cadc6b7d938e3c1b0458b00716bf873dbe17f2a23123feeda3",
    "refresh": "4bc6a25c3f44e21c0e3773b477c7b068fac5b328a19d05e0ebb5ca2e963b699a",
    "settings_commands": "58efff60c7306967546ad87897d7ada70b049d7f51f9d6f2369f4cd0f1af1742",
    "layered": "c42682bab25355a8fcf1f20b1782fc52b1346a206154fc04b456af95de690d9b",
    "long_paths": "767b2e015d748c6b6d4907ccf4fffd36a45a8b246fcd438060b6de8254c9f28a",
    "nul_paths": "6acb6a7eb082f8352d3e9238894237ab13dc80bb4b06f1f2b97a37b67c53f29c",
    "read_commands": "9d4d50cdcd58f47abe45bce7015ccdf4b13cd9e63cb2aac1713858190b242f87",
    "open_commands": "18f4358dec94d385e88ecec96757595f48c1f6b793ee2de162b242ea9785645a",
    "locations": "fab276ba0b3b2ad37ea4d40f44f17d389d064be9ee068871aa19c41087c16d8a",
    "navigation": "df51fb8b475f30d2cb7ee961555ec4554de6357797249dba4a1db1b28b208224",
    "quoted_paths": "f52fce64c98ea0a0ac0e819cf84c59d70204575ad5538ce6ed9bcc1ffc249375",
    "file_arguments": "fc832fa33bedab7447f26622b3347d41a3491ddd5b17f9db47d9811ffa345ad9",
    "write_arguments": "d70973b9f0fc53527ce0c84a5ed061dbf15c6aa77ed10bd19ccb1b572b546ca4",
    "destinations": "2a37ccb12ad2754a6196c9e866090d953a6e9de4ab9dd06fe4f6efa17c527094",
    "quick": "84e3f38bf86be41fccae3032861449f6c0a49a4ef9d5b5d4c7cf6e20ae7751dd",
    "focused": "e8a2172e843af9dc4f650beec70d196f0074cd687b211b25c4c5a55a7df6e8f7",
    "mixed": "b4af3017e94ae799366734cb74a8a9ebfe199ebe58044e2f332203d448c87e7d",
    "saving": "0032b17d6623e0eea90841d1d626db84217802adb1c7a698632990e1613c72cf",
    "metadata": "f940e4abcc72e1332745cf80166a2cba235c4f127f521ce6c47459740c5ea804",
    "encoded": "29676f0e611a7eee0028bcda3747bf96fa05b6801aa1bcc27a23ec0c3c2454c6",
    "formats": "4eeceb7700c238e99ca4a080006cf11db1368e8b00d2932bb50edf008ee58a0d",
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
    # The Rust callback channel is process-global. A fresh process
    # gives every navigation session its own callback receiver.
    size = 1 if cases and cases[0].get("wait") else 48
    # A full .editorconfig replacement generates over a hundred key events
    # per app. Limit the accumulated hooks sharing the Rust job queue.
    if group in ("configuration_edits", "refresh"):
        size = 8
    for start in range(0, len(cases), size):
        part = cases[start:start + size]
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
            oracle = differential.build(
                args.reference.resolve(), work, REFERENCE,
                expose=("jobs: Jobs,", "compositor: Compositor,"),
            )
        cases = list(scenarios())
        if args.quick:
            verify("quick", cases[::7], oracle, work)
            verify("formats", list(metadata())[::128] + list(encoded())[::128], oracle, work)
            focus = list(file_arguments())[::36] + list(write_arguments())[::36]
            verify("destinations", focus, oracle, work)
            locations = list(read_commands())[::96] + list(open_commands())[::96]
            verify("locations", locations, oracle, work)
            verify("overwrites", list(replacements())[::29], oracle, work)
            verify("links", list(goto_files())[::23], oracle, work)
            verify("layered", list(settings_commands())[::41], oracle, work)
            verify("refresh", list(configuration_edits())[::19], oracle, work)
        else:
            verify("focused", cases, oracle, work)
            verify("mixed", list(mixed(1800, 42121)), oracle, work)
            verify("saving", list(mixed(450, 56351, True)), oracle, work)
            verify("metadata", list(metadata()), oracle, work)
            verify("settings_commands", list(settings_commands()), oracle, work)
            verify("configuration_edits", list(configuration_edits()), oracle, work)
            verify("encoded", list(encoded()), oracle, work)
            verify("file_arguments", list(file_arguments()), oracle, work)
            verify("write_arguments", list(write_arguments()), oracle, work)
            verify("replacements", list(replacements()), oracle, work)
            verify("quoted_paths", list(quoted_paths()), oracle, work)
            verify("nul_paths", list(nul_paths()), oracle, work)
            verify("long_paths", list(long_paths()), oracle, work)
            verify("read_commands", list(read_commands()), oracle, work)
            verify("open_commands", list(open_commands()), oracle, work)
            verify("goto_files", list(goto_files()), oracle, work)
            verify("navigation", list(navigation()), oracle, work)
            verify("last_modified", list(last_modified()), oracle, work)


if __name__ == "__main__":
    main()
