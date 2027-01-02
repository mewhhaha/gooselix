#!/usr/bin/env python3
"""Compare Goose editor state with Helix's real Rust terminal key handler.

Only the reference executable depends on Cargo. Build it in a temporary
source copy. The comparison never writes to the original Helix checkout.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
FIELDS = ("text", "selections", "index", "mode")
EDITOR_FIELDS = (*FIELDS, "status", "modified", "views", "buffers", "buffer_index",
                 "register", "error", "language")

# Reuse the fork's Application and integration backend. Expose one private
# event handler in the temporary copy so no terminal painting or idle timer
# is needed. The test only inserts the initial state and observes the result.
ORACLE = r"""
//! Optional editor oracle for the Goose port, compiled only in a local copy of Helix.
#![cfg(feature = "integration")]
#![allow(dead_code)]
#[path = "test/helpers.rs"] mod helpers;
use helix_core::{Range,Selection,Transaction};
use helix_loader::workspace_trust::WorkspaceTrust;
use helix_term::application::Application;
use helix_view::{input::parse_macro, current, current_ref};
use std::io::{BufRead, Write};
use termina::event::{Event, KeyEvent};

fn main_case(spec: &serde_json::Value) -> anyhow::Result<serde_json::Value> {
    let mut config = helpers::test_config();
    if let Some(raw) = spec["keymap"].as_str() {
        let custom = helix_term::config::Config::load(Ok(&raw.to_string()),Err(Default::default()))
            .map_err(|error| anyhow::anyhow!("{error}"))?;
        config.keys = custom.keys;
    }
    let mut app = Application::new(Default::default(),config,Default::default(),
                                   WorkspaceTrust::fully_trusted())?;
    if spec["commands"].as_bool().unwrap_or_default() {
        use std::sync::{Arc, OnceLock};
        static LOADER: OnceLock<Arc<helix_core::syntax::Loader>> = OnceLock::new();
        let loader = LOADER.get_or_init(|| Arc::new(helix_core::config::default_lang_loader()));
        app.editor.syn_loader.store(loader.clone());
    }
    let text = spec["input"].as_str().unwrap_or_default();
    let ranges = spec["ranges"].as_array().unwrap();
    let to_char = |n: &serde_json::Value| text[..n.as_u64().unwrap() as usize].chars().count();
    let primary = spec["primary"].as_u64().unwrap_or_default() as usize;
    let selection = Selection::new(ranges.iter().map(|r| Range::new(to_char(&r[0]),to_char(&r[1]))).collect(),primary);
    let (view, doc) = current!(app.editor);
    let sel = doc.selection(view.id).clone();
    let trans = Transaction::change_by_selection(doc.text(),&sel, |_| {
        (0, doc.text().len_chars(), Some(text.into()))
    }).with_selection(selection);
    doc.apply(&trans,view.id);
    doc.append_changes_to_history(view);
    doc.history.set(Default::default());
    doc.reset_modified();
    view.apply(&Transaction::new(doc.text()),doc);
    for key in parse_macro(spec["keys"].as_str().unwrap())? {
        app.handle_terminal_event(Ok(Event::Key(KeyEvent::from(key))));
        // The normal application loop consumes configuration updates before
        // returning control to the next command in an interactive session.
        while let Ok(event) = app.editor.config_events.1.try_recv() {
            app.handle_config_events(event);
        }
    }
    let (view,doc) = current_ref!(app.editor);
    let sel = doc.selection(view.id);
    let bytes = |i| doc.text().char_to_byte(i);
    let ranges: Vec<_> = sel.iter().map(|r| [bytes(r.anchor),bytes(r.head)]).collect();
    // The first visible line, the visual rows hidden above it and the first
    // visible column.
    let offset = doc.view_offset(view.id);
    let line = doc.text().char_to_line(offset.anchor);
    let hidden = helix_core::visual_offset_from_block(
        doc.text().slice(..),doc.text().line_to_char(line),offset.anchor,
        &doc.text_format(view.inner_width(doc),None),&view.text_annotations(doc,None),
    ).0.row + offset.vertical_offset;
    Ok(serde_json::json!({
        "text": doc.text().to_string(), "selections":ranges, "index":sel.primary_index(),
        "mode":format!("{:?}",app.editor.mode()).to_lowercase(),
        "modified":doc.is_modified(), "views":app.editor.tree.views().count(),
        "buffers":app.editor.documents.len(),
        "buffer_index":app.editor.documents.keys().position(|id| *id == doc.id()).unwrap(),
        "error":app.editor.is_err(),
        "register":app.editor.selected_register.map(|ch| ch as i64).unwrap_or(-1),
        "language":doc.language_name().unwrap_or(helix_view::document::DEFAULT_LANGUAGE_NAME),
        "status":app.editor.status_msg.as_ref().map(|s| s.0.as_ref()).unwrap_or_default(),
        "scroll":[line,hidden,offset.horizontal_offset]
    }))
}

#[tokio::test(flavor = "multi_thread",worker_threads = 1)]
async fn goose_helix() -> anyhow::Result<()> {
    let input = std::fs::File::open(std::env::var("GOOSE_HELIX_INPUT")?)?;
    let mut output = std::fs::File::create(std::env::var("GOOSE_HELIX_OUTPUT")?)?;
    for line in std::io::BufReader::new(input).lines() {
        let spec = serde_json::from_str(&line?)?;
        let state = main_case(&spec).map_err(|e| anyhow::anyhow!("{spec}: {e}"))?;
        writeln!(output,"{}",state)?;
        tokio::task::yield_now().await;
    }
    Ok(())
}
"""

KEYS = """
    h l j k 2j 2k 5l 3h f<space> F<space> t<space> T<space> f<space><A-.> 2f<space> rA r<ret> r<tab> ~ ` <A-`> <home> <end>
    w b e W B E 2w 2b 2e 3W 3B 3E vw vb ve vW vB vE vj vk vh vl vgl vgh vge vgg
    2G gg g| 4g| 4gg 4ge ge gh gl gs gk gj 4gj g. 2gk
    iX<esc> IX<esc> aX<esc> AX<esc> oX<esc> OX<esc> cX<esc> o<esc> O<esc> 2oX<esc> 2OX<esc>
    i<esc> a<esc> A<esc> I<esc> 3iX<esc> 3aX<esc> 2cX<esc> iX<esc>. aX<esc>. cw<esc>. iX<esc>2. iX<esc>u iX<esc>uU
    i<ret><esc> a<ret><esc> i<tab><esc> i<backspace><esc> i<del><esc> i<C-w><esc> i<C-u><esc> i<C-k><esc> i<C-h><esc> i<C-d><esc> i<C-t><esc>
    i(<ret><esc> i"<esc> i'<esc> i[<esc> i<space><esc> i<right>X<left>Y<esc> i<end>X<home>Y<esc>
    d du duU 2d <A-d> C <A-C> 3C <A-s> <A-minus> <A-_> ; <A-;> % x X <A-x> 2x 2X 2<A-x> xx xxx vx vX v<A-x> v2x
    mm ms( ms" mr([ md( mi( ma( miw maw miW maW mip map mi" ma" [p ]p 2[p 2]p [<space> ]<space> 2[<space> 2]<space>
    yP yp yR y2p y2P dp dP xp xyp xyP xdp xddP ygp p P R <gt> 2<gt> <lt> J 2J <A-J> , <A-,> & _ ( ) 2( 2) <A-(> <A-)> 2<A-(> 2<A-)> <A-:> <esc> <C-c> <C-a> <C-x> 3<C-a> 3<C-x> <C-s>ggj<C-o> ge<C-o> ge<C-o><C-i>
    s.<ret> S<space><ret> %s\\w+<ret> %s\\w+<ret>cX<esc> %S<space><ret> K.<ret> <A-K>.<ret> /o<ret> ?o<ret> /o<ret>n /o<ret>N *n *N <A-*>n /o<esc>
    :sort<ret> :sort<space>-r<ret> :reverse<ret> :reflow<ret> :line-ending<space>crlf<ret> :line-ending<space>lf<ret> :2<ret> :goto<space>3<ret> :toggle<space>cursorline<ret>
""".split()

# Weights are intentional. The sequences stay within modal text editing.
ACTIONS = """
    h l j k 3j 2h w w w e b W E B 2w 2b 3e x X % ; v <esc> <A-;> <A-:> ~
    f<space> ge gh gl gg gs gj gk 3G <gt> <lt> iX<esc> aY<esc> o<esc> O<esc>
    cabc<esc> d J y y p P R u U <C-s> <C-o> <C-i> <A-s> r- C <A-C> , <A-,>
    ( ) <A-(> <A-)> <C-c> i<ret><esc> i<backspace><esc> i<tab><esc>
    [<space> ]<space> miw maw ms( mm [p ]p <C-a> <C-x> *n n
""".split()


def initial_states():
    for text in ("one two three\nfour five\n\nabc def\n", "", "word",
                 '  abc  (b c) "d" \n \t p_q \n', "one\r\ntwo\r\nthree\r\n",
                 "äßéÉ αβ👩‍💻\n中。\né\n", " \n\n\t\n\n\n end\n",
                 "01 -124 0xab_bf 2018-03-13 \n1  2015\n"):
        size = len(text.encode())
        offsets = [len(text[:i].encode()) for i, c in enumerate(text)
                   if c != "\n" or not i or text[i-1] != "\r"]
        count = len(offsets)
        ranges = [[[0, 0]], [[size, size]]]
        if count > 5:
            mid = offsets[count // 2]
            ranges += [
                [[offsets[2], offsets[3]]],
                [[offsets[4], offsets[3]]],
                [[0, offsets[4]]],
                [[size, 0]],
                [[mid, mid]],
                [[0, offsets[1]], [offsets[4], offsets[3]]],
                [[offsets[2], 0], [offsets[3], offsets[5]]],
            ]
        for group in ranges:
            yield dict(input=text, ranges=group, primary=len(group)-1)


def generate(count, seed):
    states = list(initial_states())
    for state in states:
        for keys in KEYS:
            yield dict(**state, keys=keys)
    rng = random.Random(seed)
    for _ in range(count):
        actions = rng.choices(ACTIONS, k=rng.randint(2, 12))
        yield dict(**rng.choice(states), keys="".join(actions))


def insert_sequences(count, seed):
    states = list(initial_states())
    rng = random.Random(seed)
    entering = ["i", "I", "a", "A", "c", "o", "O", "2i", "2o", "3c"]
    typing = """
        a X @ $ , ' " ( ) [ ] { } * u é 中 <space> <C-s> <C-w> <A-backspace>
        <A-d> <A-del> <C-u> <C-k> <C-h> <backspace> <S-backspace> <C-d> <del>
        <C-j> <ret> <tab> <S-tab> <up> <down> <left> <right> <home> <end>
    """.split()
    for _ in range(count):
        keys = rng.choice(entering)
        keys += "".join(rng.choices(typing, k=rng.randint(1, 9)))
        keys += "<esc>" + rng.choice(["", "", "", "", ".", "2.", "u", "uU", "uu", "uuU"])
        yield dict(**rng.choice(states), keys=keys)


def settings_commands(settings):
    # Exercise deserialization as well as reading the initial object. The
    # adapter drains config events so a second command sees the updated value.
    for name in settings:
        for value in ("bad", "0", "true"):
            yield f"set {name} {value}"
        yield f"toggle {name} invalid"
    for name in ("smart-tab", "cursor-smear", "cursor-shape", "gutters", "lsp", "whitespace.render",
                 "soft-wrap", "search", "file-picker", "statusline", "auto-save", "word-completion",
                 "workspace-trust", "whitespace", "whitespace.characters", "terminal", "auto-pairs",
                 "clipboard-provider.custom", "clipboard-provider.custom.yank",
                 "clipboard-provider.custom.yank.args", "whitespace.render.tab",
                 "whitespace.render.default", "auto-pairs.q", "shell.0"):
        for value in ("null", "{}", "true", "0", "[]", '"hi"'):
            yield f"set {name} {value}"
        yield f"get {name}"
    for name, values in {
        "smart-tab": ["null", "true", '{"enable":false}'],
        "terminal": ["{}", '{"args":[]}', '{"command":"x"}', '{"command":"x","args":["1","2"]}'],
        "gutters": ['["diagnostics"]', '{"layout":["diagnostics"]}'],
        "cursor-shape": ['{"insert":"bar"}', '{"normal":"underline"}'],
        "auto-save": ["true", "false"],
        "auto-pairs": ['{"q":"Q","a":"A"}', '{"q":"Q"}<ret>:set auto-pairs.q Z'],
        "whitespace": ['{"render":{"space":"all"}}', '{"render":{"space":"all","default":"none"}}'],
        "rulers": ["[33,48]", '["33"]', "[null]"],
        "shell": ["[2]", "[]"],
        "cursor-smear.frame-rate": ["600", "1", "0"],
        "jump-label-alphabet": ["a", "abca"],
    }.items():
        for value in values:
            yield f"set {name} {value}<ret>:get {name}"
    yield 'set search.smart-case false<ret>:set search {"wrap-around":false}<ret>:get search'
    yield 'set soft-wrap.enable true<ret>:set soft-wrap {"max-wrap":100}<ret>:get soft-wrap'
    for action in ("get whitespace.render.default", "get whitespace.render.space",
                   'set whitespace.render.tab "all"<ret>:get whitespace.render',
                   'set whitespace.render.default "all"<ret>:get whitespace.render'):
        yield 'set whitespace {"render":{"space":"all"}}<ret>:' + action
    yield 'set terminal {"command":"x"}<ret>:get terminal.args'
    yield 'set auto-pairs {"q":"Q"}<ret>:get auto-pairs.q'
    yield 'set auto-pairs {"q":"Q"}<ret>:set auto-pairs.q Y<ret>:get auto-pairs.q'


def setting_names():
    table, _ = (ROOT / "src/view/setting_names.goose").read_text().split("let MORE_SETTINGS")
    settings = re.findall(r'^    NamedSetting \{ "([^"]+)"', table, re.MULTILINE)
    assert settings
    groups = {name.rsplit(".", 1)[0] for name in settings if "." in name}
    groups.update(name.split(".")[0] for name in groups.copy())
    return settings, sorted(groups)


def commands():
    # Cover all serialized options, every intermediate object, and the
    # status produced by incomplete commands, expansions, flags and history.
    settings, groups = setting_names()
    cases = ["get " + name for name in settings + groups]
    cases.extend([
        "echo", "sort -ir", "sort --reverse -r", "sort --odd", "q foo", "wq --bad",
        "echo -- -a", "echo %u{0001}", "echo %reg{a}", "echo --", "set-register a --test",
        "echo %reg{}}", "set x a", "get x", "get SCROLLOFF", "toggle mouse", "toggle line-number",
        "set scrolloff 9", "set scrolloff test", "theme", "set-language", "encoding", "line-ending",
        "indent-style", "character-info", "goto 2", "2", "bogus", "no", "noop", "noop -", "echo -",
        "echo -name", "sh --wrong", "set-register", "set-register a", "set-register a b c",
        "cquit -1", "update --no-code-actions", "get scrolloff a", "set-language blah",
        "set mouse false", "set cursor-shape.normal bar", "toggle line-number relative absolute",
        "toggle scrolloff 8 9", "set shell ['sh', '-c']", "pw<tab>", "ec<tab> hello", "g<tab>",
        "get scrollo<tab>", "get srlof<tab>", "get text-wid<tab>", "set-language rus<tab>",
        "echo %{cursor_l<tab>}", "echo %u<tab>{0041}", "sort --rev<tab>", "echo %sh<tab>{printf hi}",
        "echo abc<ret>:<ret>:<up>", "echo one<ret>:echo two<ret>:<down>",
        "echo one<ret>:echo two<ret>:<up><up>", "echo abc<ret>:", "echo <C-s>",
        "echo one<ret>:echo two<ret>:echo %reg{:}", "echo one<ret>:echo one<ret>:echo %reg{:}",
        "toggle scrolloff", "toggle scrolloff x 4", "toggle scrolloff 4 x", "toggle scrolloff 5 true",
        "toggle line-number x y", "toggle line-number relative 100", "toggle mouse true",
        "toggle soft-wrap.max-wrap 7 9", "toggle rulers [80, 90] [120]", "get shell.0",
        "get terminal.command", 'set auto-pairs {"x":"y"}', "set soft-wrap.wrap-indicator +",
        'set soft-wrap.wrap-indicator "+"', "set scrolloff -1", "set lsp.enable z",
        "set-language plaintext", "set mouse 1", 'set cursor-shape {"normal":"bar"}',
        'set soft-wrap {"enable":true}', 'toggle shell ["fish","-c"] ["sh","-c"]',
        'set terminal {"command":"term","args":[]}',
    ])
    cases.extend(settings_commands(settings))
    for command in dict.fromkeys(cases):
        yield dict(input="hello world\nfoo bar\n", ranges=[[0, 1]], primary=0,
                   keys=f":{command}<ret>", commands=True)


def window_sequences(count=4600, seed=2772):
    # The Rust adapter starts at a clean scratch containing the test text.
    # Include modified and unmodified buffers, clones and independent panes.
    actions = """
        h j k l 3l gg ge w e x <C-s> <C-o> <C-i> iA<esc> aB<esc> % d u U
        :new<ret> gn gp 2gn 3gp ga gm :bn<ret> :bp<ret> :bc<ret> :bc!<ret>
        :bco<ret> :bco!<ret> :bca<ret> :bca!<ret>
        :vs<ret> :hs<ret> :vnew<ret> :hnew<ret> <C-w>v <C-w>s <C-w>w
        <C-w>h <C-w>j <C-w>k <C-w>l <C-w>H <C-w>J <C-w>K <C-w>L <C-w>t <C-w>o
    """.split()
    initial = dict(input="hello world\nfoo bar\nline three\n", ranges=[[0, 1]], primary=0, windows=True)
    for prefix in ("", "jj", "iA<esc>", ":new<ret>", ":new<ret>iQ<esc>", "iP<esc>:new<ret>iQ<esc>",
                   ":vs<ret>", ":hs<ret>j", ":vnew<ret>", ":hnew<ret>iX<esc>",
                   "iM<esc>:new<ret>iN<esc>:new<ret>iO<esc>", "iQ<esc>:new<ret>iY<esc>ga<C-w>v"):
        for action in actions:
            yield dict(initial, keys=prefix + action)
    rng = random.Random(seed)
    for _ in range(count):
        seq = rng.choices(actions, k=rng.randint(2, 15))
        prefix = rng.choice(["", ":new<ret>", "iP<esc>:new<ret>iQ<esc>", "l:vs<ret>",
                             ":vnew<ret>iN<esc>", "iQ<esc>"])
        yield dict(initial, keys=prefix + "".join(seq))


def build(source, work, oracle=ORACLE, expose=()):
    tree = work / "helix"
    shutil.copytree(source, tree, ignore=shutil.ignore_patterns(".git", "target", "grammars"))
    app = tree / "helix-term/src/application.rs"
    text = app.read_text()
    for item in ("fn handle_terminal_event(", *expose):
        private = "    " + item
        if text.count(private) != 1:
            raise RuntimeError(f"Unexpected {item}. Check the pinned Helix revision.")
        text = text.replace(private, "    pub " + item)
    app.write_text(text)
    (tree / "helix-term/tests/goose_helix.rs").write_text(oracle)
    env = dict(os.environ, HELIX_DISABLE_AUTO_GRAMMAR_BUILD="1")
    env.setdefault("CARGO_TARGET_DIR", str(ROOT / "build/reference"))
    proc = subprocess.run(
        ["cargo", "test", "--locked", "--features", "integration", "--test",
         "goose_helix", "--no-run", "--message-format=json-render-diagnostics"],
        env=env, cwd=tree, stdout=subprocess.PIPE, check=True,
    )
    for line in proc.stdout.splitlines():
        item = json.loads(line)
        if item.get("target", {}).get("name") == "goose_helix" and item.get("executable"):
            return Path(item["executable"]).resolve()
    raise RuntimeError("Cargo did not report the reference test executable")


def wire(cases):
    return b"".join((json.dumps(c, ensure_ascii=False) + "\n").encode() for c in cases)


def reference(oracle, cases, work):
    # Application creates global event hooks. Bound each test process so
    # long runs do not accumulate hooks on the same document id.
    with tempfile.TemporaryDirectory(dir=work) as directory:
        path = Path(directory)
        (path / "in").write_bytes(wire(cases))
        env = dict(os.environ, GOOSE_HELIX_INPUT=str(path / "in"),
                   GOOSE_HELIX_OUTPUT=str(path / "out"), HELIX_LOG_LEVEL="off")
        try:
            subprocess.run([oracle, "--nocapture"], env=env, cwd=path, check=True,
                           timeout=30, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
            if len(cases) < 2:
                # A reproducible Rust panic cannot supply expected state.
                # Preserve the input and the actual failure in the report.
                if (isinstance(error, subprocess.CalledProcessError) and
                        error.returncode == 101 and b"panicked at" in error.stderr):
                    return [{"panic": error.stderr.decode(errors="replace").strip()}]
                raise
            mid = len(cases) // 2
            return reference(oracle, cases[:mid], work) + reference(oracle, cases[mid:], work)
        rows = (path / "out").read_bytes().splitlines()
        assert len(rows) == len(cases)
        return [json.loads(row) for row in rows]


def compare(args, work, oracle):
    cases = []
    if not args.commands_only and not args.windows_only:
        cases.extend(generate(args.random, args.seed))
        cases.extend(insert_sequences(args.insert, args.insert_seed))
    if args.commands or args.commands_only:
        cases.extend(commands())
    if args.windows or args.windows_only:
        cases.extend(window_sequences())
    binary = ROOT / "build/test_cases"
    proc = subprocess.run([binary, "--allow-files", "/", "--allow-env", "*", "--"],
                          cwd=work, input=wire(cases), stdout=subprocess.PIPE,
                          timeout=300, check=True)
    actual = [json.loads(line) for line in proc.stdout.splitlines()]
    assert len(actual) == len(cases)
    # A heavily loaded reference process can stall after about 50
    # Application instances accumulate global handlers. Keep a margin
    # below that point instead of retrying full 30-second timeouts.
    batch = 32
    chunks = [cases[i:i+batch] for i in range(0, len(cases), batch)]
    with ThreadPoolExecutor(args.jobs) as pool:
        groups = pool.map(lambda group: reference(oracle, group, work), chunks)
        expected = [entry for group in groups for entry in group]

    def project(state):
        return {key: state[key] for key in EDITOR_FIELDS}

    errors = 0
    variants = 0
    panics = 0
    for case, got, ref in zip(cases, actual, expected, strict=True):
        size = len(got["text"].encode())
        assert 0 <= got["index"] < len(got["selections"]), (case, got)
        assert all(0 <= n <= size for pair in got["selections"] for n in pair), (case, got)
        if "panic" in ref:
            print("RUST PANIC", case, ref["panic"])
            panics += 1
            continue
        if project(got) == project(ref):
            continue
        # The fork constructs '*' patterns by iterating a Rust HashSet.
        # Overlapping alternatives can be returned in either order. Report
        # any such case separately and require actual evidence for that state.
        if "*" in case["keys"] and len(case["ranges"]) > 1:
            repeats = reference(oracle, [case] * 24, work)
            if any("panic" not in item and project(got) == project(item) for item in repeats):
                print("VARIABLE Rust result", case)
                variants += 1
                continue
        errors += 1
        print("FAIL", case, "\n  Helix", project(ref), "\n  Goose", project(got))
    print(f"{len(cases)-panics} comparisons, {errors} failures, "
          f"{variants} variable Rust results, {panics} Rust panics")
    return int(errors > 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Checkout of mewhhaha/helix")
    parser.add_argument("--commands", action="store_true", help="Include the command-line cases")
    parser.add_argument("--commands-only", action="store_true", help="Compare prompt cases only")
    parser.add_argument("--windows", action="store_true", help="Include the buffer and window cases")
    parser.add_argument("--windows-only", action="store_true", help="Compare buffer and window cases only")
    parser.add_argument("--random", type=int, default=4500, help="Extra mixed command sequences")
    parser.add_argument("--seed", type=int, default=1337)
    parser.add_argument("--insert", type=int, default=0, help="Extra insert/repeat/undo sequences")
    parser.add_argument("--insert-seed", type=int, default=2212)
    parser.add_argument("-j", "--jobs", type=int, default=2)
    args = parser.parse_args()
    subprocess.run(["make", "build/test_cases"], cwd=ROOT, check=True)
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        return compare(args, work, build(args.source, work))


if __name__ == "__main__":
    raise SystemExit(main())
