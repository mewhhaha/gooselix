// tests/core_workspace.py drives the live workspace scanner without a
// picker window. Each input record contains one expression and a document.
import os;
import core.syntax;
import core.search.matcher;
import core.search.workspace;
import core.editor_config;
import loader.ignore;
import loader.glob;
import stdx.cpu;
import stdx.path;
import term.commands.global_search;
import view.document;
import view.editor;
import core.history;
import term.settings;
import view.register;

fn collect(rows: hgrep::Rows, previous: hgrep::Rows&, out: u8[>..]&) {
    if rows.extend { previous.last = rows.last; }
    else {
        if previous.first >= 0 { format(out, previous.first, ",", previous.last, ";"); }
        previous = rows;
    }
}

fn workspace(pattern: const u8[:], text: const u8[:], smart: bool, out: u8[>..]&) {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    if !hgrep::compile(p, pattern, smart) { out.push('!'); return; }
    let multiple = hgrep::multiline(p);
    var scan = hgrep::Scan {};
    var previous = hgrep::Rows {};
    while true {
        let rows = hgrep::next_rows(p, m, text, scan, multiple, 0);
        collect(rows, previous, out);
        if rows.first < 0 { break; }
    }
}

fn read_stream(pattern: const u8[:], input: const u8[:], chunk: i64, out: u8[>..]&,
               d: hgrep::Decoder&) -> i64 {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    assert(hgrep::compile(p, pattern, false));
    let multiple = hgrep::multiline(p);
    var text: u8[>..] = [];
    hgrep::restart(d);
    var scan = hgrep::Scan {};
    var previous = hgrep::Rows {};
    var pos = 0;
    var peak = 0;
    while true {
        while !d.done && d.ready == 0 {
            let end = min(input.len, pos+chunk);
            if !hgrep::feed(d, input[pos..end], text, multiple, end == pos) {
                collect(hgrep::Rows {}, previous, out);
                return peak;
            }
            pos = end;
            peak = max(peak, text.len);
        }
        let rows, more = hgrep::scan_block(p, m, d, text, scan, multiple, 1);
        if more || rows.first == -2 { continue; }
        collect(rows, previous, out);
        if rows.first < 0 { return peak; }
    }
    return peak;
}

fn stream(pattern: const u8[:], input: const u8[:], chunk: i64, out: u8[>..]&) -> i64 {
    var d = hgrep::Decoder {};
    return read_stream(pattern, input, chunk, out, d);
}

fn encoded(pattern: const u8[:], hex: const u8[:], out: u8[>..]&, d: hgrep::Decoder&) {
    // Single-byte chunks intentionally split the BOM, UTF-16 surrogate
    // pairs and ordinary multi-byte UTF-8 characters across reads.
    var input: u8[>..] = [];
    for i in (hex.len/2) {
        input.push((16*ascii::hex_value(hex[i*2])+ascii::hex_value(hex[i*2+1])) as u8);
    }
    let _ = read_stream(pattern, input, 1, out, d);
}

fn ignored(pattern: const u8[:], name: const u8[:], directory: bool) -> bool {
    var patterns = glob::Set {};
    var entries: walk::Rule[>..] = [];
    var rules = walk::Rules { patterns: patterns, list: entries, options: walk::Options {} };
    for line in split(pattern, '\n') { walk::add_pattern(rules, line, 1, walk::IGNORE); }
    var path: u8[>..] = [];
    path.push('/');
    path.append(name);
    return walk::ignored(rules, path, path::basename(name), directory, 1);
}

fn editor_config(pattern: const u8[:], name: const u8[:]) -> bool {
    var source: u8[>..] = [];
    format(source, "root = true\n[", pattern, "]\ntrim_trailing_whitespace = true\n");
    let props, ok = ec::properties(name, source);
    return ok && props.values[ec::TRIM] == 1;
}

fn language(pattern: const u8[:], name: const u8[:]) -> bool {
    var g = glob::Set {};
    let filetype, ok = syntax::compile_file_type(g, pattern, 0);
    return ok && syntax::file_type_matches(g, filetype, name, path::basename(name));
}

// A deadline can expire while a greedy Unicode regex is still extending
// the same candidate. Cancelling it must not affect a subsequent search.
fn check_resume() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    // grep-regex uses a 100 MiB NFA limit, ten times the editor limit.
    assert(hgrep::compile(p, "\\w{2098}", false));
    assert(!hgrep::compile(p, "\\w{2099}", false));
    assert(hgrep::compile(p, "\\W{2253}", false));
    assert(!hgrep::compile(p, "\\W{2254}", false));
    var scan = hgrep::Scan {};
    var text: u8[>..] = [];
    for _ in 30000 { text.append("αβ\n"); }
    text.append("end\n");
    assert(hgrep::compile(p, "(?s)α.*end", true));
    assert(hgrep::multiline(p));
    var rows = hgrep::next_rows(p, m, text, scan, true, 1);
    assert(rows.first == -2);
    while rows.first == -2 { rows = hgrep::next_rows(p, m, text, scan, true, 1); }
    assert(rows.first == 0 && rows.last == 30000 && !rows.extend);
    assert(hgrep::next_rows(p, m, text, scan, true, 0).first == -1);
    scan = hgrep::Scan {};
    assert(hgrep::next_rows(p, m, text, scan, true, 1).first == -2);
    scan = hgrep::Scan {};
    assert(hgrep::compile(p, "end", true) && !hgrep::multiline(p));
    rows = hgrep::next_rows(p, m, text, scan, false, 0);
    assert(rows.first == 30000 && rows.last == 30000 && !rows.extend);
}

// Expire every time slice, including scans between a match and its
// terminator, delayed row counting, and validation of ill-formed files.
fn check_long_lines() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    assert(hgrep::compile(p, "hit", false));
    var text: u8[>..] = [];
    text.append("hit");
    text.resize(16*hgrep::BLOCK-1, 'x');
    text.append("\nhit\n");
    var scan = hgrep::Scan {};
    for _ in 15 {
        assert(hgrep::next_rows(p, m, text, scan, false, 1).first == -2);
    }
    var rows = hgrep::next_rows(p, m, text, scan, false, 0);
    assert(rows.first == 0 && rows.last == 0 && !rows.extend);
    rows = hgrep::next_rows(p, m, text, scan, false, 1);
    assert(rows.first == 1 && rows.last == 1 && !rows.extend);
    assert(hgrep::next_rows(p, m, text, scan, false, 0).first == -1);

    text.clear();
    text.resize(5*hgrep::BLOCK, '\n');
    text.append("hit");
    scan = hgrep::Scan {};
    var delayed = false;
    rows = hgrep::next_rows(p, m, text, scan, false, 1);
    while rows.first == -2 {
        if scan.hit.start >= 0 && scan.first < 0 { delayed = true; }
        rows = hgrep::next_rows(p, m, text, scan, false, 1);
    }
    assert(delayed && rows.first == 5*hgrep::BLOCK && rows.last == rows.first);

    // Keep an invalid byte outside the matched line, then inside it.
    // The UTF-8 scalar on that line straddles the verification block.
    text.clear();
    text.append("\xff\n");
    text.resize(hgrep::BLOCK+1, 'b');
    text.append("🫖");
    text.resize(4*hgrep::BLOCK, 'c');
    text.append("hit");
    text.resize(10*hgrep::BLOCK, 'd');
    for invalid in 2 {
        scan = hgrep::Scan { invalid: true, .. };
        rows = hgrep::next_rows(p, m, text, scan, false, 1);
        while rows.first == -2 { rows = hgrep::next_rows(p, m, text, scan, false, 1); }
        if invalid == 0 {
            assert(rows.first == 1 && rows.last == 1);
            assert(hgrep::next_rows(p, m, text, scan, false, 1).first == -1);
        } else { assert(rows.first == -1); }
        text[text.len-1] = 0xff;
    }
}

fn check_stream() {
    var text: u8[>..] = [];
    var expected: u8[>..] = [];
    var actual: u8[>..] = [];
    // Every logical block ends at LF. The BOM belongs to the contents
    // of later rows and cannot be consumed as a second file header.
    for i in 16 {
        if i > 0 { text.append("\xef\xbb\xbf"); }
        text.append("item");
        text.resize((i+1)*hgrep::BLOCK-1, 'x');
        text.push('\n');
    }
    workspace("\xef\xbb\xbfitem", text, false, expected);
    assert(starts_with(expected, "1,1;2,2;") && ends_with(expected, "15,15;"));
    for chunk in [4095, hgrep::BLOCK-1, hgrep::BLOCK] {
        actual.clear();
        let peak = stream("\xef\xbb\xbfitem", text, chunk, actual);
        assert(expected == actual && peak <= hgrep::BLOCK+chunk);
    }

    text.clear();
    expected.clear();
    for i in 50000 {
        if i%127 == 0 { text.append("hit\r\n"); }
        else { text.append("テスト 🫖\r\n"); }
    }
    text.append("last hit");
    workspace("hit", text, false, expected);
    for chunk in [8191, hgrep::BLOCK] {
        actual.clear();
        let peak = stream("hit", text, chunk, actual);
        assert(expected == actual && peak <= hgrep::BLOCK+chunk);
    }
    assert(ends_with(expected, "50000,50000;"));
}

fn check_view(pattern: const u8[:], text: const u8[:]) {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    assert(hgrep::compile(p, pattern, false));
    let multiple = hgrep::multiline(p);
    var d = hgrep::Decoder {};
    var s = hgrep::Scan {};
    var previous = hgrep::Rows {};
    var actual: u8[>..] = [];
    var expected: u8[>..] = [];
    let _ = stream(pattern, text, 4096, expected);
    var attempts = 0;
    while true {
        let rows = hgrep::view_rows(p, m, d, text, s, multiple, 1);
        if rows.first == -2 {
            attempts += 1;
            assert(attempts < 10000);
            continue;
        }
        collect(rows, previous, actual);
        if rows.first < 0 { break; }
    }
    assert(actual == expected && attempts > 0);
}

fn check_open_buffers() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    e.docs.push(editor::Document { path: "/project/a.rs", revision: 1, .. });
    e.docs.push(editor::Document { path: "/project/b.rs", revision: 2, .. });
    e.doc = 0;
    var text: u8[>..] = "hit\n";
    for i in 12 {
        text.resize((i+1)*hgrep::BLOCK-2, 'x');
        text.append("🌱\nhit\n");
    }
    hx::load_text(hx::live, text, unix::document_limit());
    for pattern in ["hit", "🌱", "^hit", "hit\\nx+", "(?s)hit.*x"] { check_view(pattern, editor::active_text(e)); }
    text.push(0);
    text.append("hit\n");
    hx::load_text(hx::live, text, unix::document_limit());
    check_view("hit", editor::active_text(e));
    check_view("^hit", editor::active_text(e));

    // Both the active buffer and stored documents may change while a
    // picker is processing events. Drop stale results before resuming.
    editor::store_text(e.docs[..], 1, "hit\nold\n");
    assert(hgrep::compile(editor::workspace_regex, "hit", false));
    var s = editor::WorkspaceScan {};
    for id in 2 {
        let prior = e.targets.len;
        s.file.append(e.docs[id].path);
        s.name.append(path::basename(s.file));
        editor::bind_search_source(e, s);
        let rows, more = editor::next_search_rows(e, s, 0);
        assert(!more && rows.first == 0 && s.text.len == 0 && s.document == id);
        editor::record_match(e, s, s.file, s.name, rows);
        assert(e.targets.len == prior+1);
        e.filtered.clear();
        e.filtered.append(e.choices);
        e.picker_published = e.choices.len;
        e.candidates.push(prior);
        e.docs[id].revision += 10;
        if id == e.doc { hx::load_text(hx::live, "x\nhit\n", unix::document_limit()); }
        else { editor::store_text(e.docs[..], id, "x\ny\nhit\n"); }
        editor::refresh_search_source(e, s);
        assert(e.targets.len == prior && e.candidates.len == 0 && e.filtered.len == 0);
        let fresh, reading = editor::next_search_rows(e, s, 0);
        assert(!reading && fresh.first == id+1);
        editor::record_match(e, s, s.file, s.name, fresh);
        editor::end_search_file(s);
    }
    assert(e.choices == "a.rs:2\nb.rs:3");
    assert(e.choice_data == "/project/a.rs/project/b.rs");
    editor::release_text(e.docs[1]);
}

fn tree_name(out: u8[>..]&, folder: i64, file: i64) {
    out.clear();
    format(out, "d", folder%7, "/e", folder, "/file", file, ".txt");
}

fn make_tree(root: const u8[:], seed: rng&) {
    let parts = ["hit", "\n", "\n", "\r\n", " ", "x", "🌱", "HIT", "other words\n", "hi", "\xff", "t\n"];
    var text: u8[>..] = [];
    var name: u8[>..] = [];
    var path: u8[>..] = [];
    for folder in 40 {
        path.clear();
        format(path, root, "/d", folder%7, "/e", folder);
        assert(path::mkdir_all(path));
        for file in 25 {
            text.clear();
            for _ in rand_int(seed, 40) { text.append(parts[rand_int(seed, parts.len)]); }
            // Some files are binary, some fill more than a packet with
            // rows, and some have more than one block.
            if rand_int(seed, 40) == 0 { text.push(0); }
            if rand_int(seed, 200) == 0 { for _ in 20000 { text.append("hit\nx\n"); } }
            tree_name(name, folder, file);
            path.clear();
            format(path, root, "/", name);
            assert(write_file(path, text));
        }
    }
}

// What a search finds does not depend on who does it.
fn check_leader(root: const u8[:]) {
    var seed = rng { s: 61283 };
    make_tree(root, seed);
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    assert(path::canonicalize(root, e.picker_root));
    e.picker = editor::Picker.Search;
    var name: u8[>..] = [];
    for id in 3 {
        tree_name(name, rand_int(seed, 40), rand_int(seed, 25));
        var file: u8[>..] = [];
        path::join(e.picker_root, name, file);
        e.docs.push(editor::Document { path: file, revision: 1, .. });
    }
    e.doc = 0;
    hx::slot_bytes(0).clear();
    hx::slot_bytes(0).append("open hit\n");
    for id in 1..3 { editor::store_text(e.docs[..], id, "x\nhit hit\n🌱\n"); }
    var choices: u8[>..] = [];
    var data: u8[>..] = [];
    var targets: editor::Choice[>..] = [];
    for pattern in ["hit", "^hit$", "hit\\nx", "(?i)hit", "x|🌱", "absent", "."] {
        for helped in [false, true] {
            e.choices.clear();
            e.targets.clear();
            e.choice_data.clear();
            e.picker_pattern.clear();
            e.picker_pattern.append(pattern);
            editor::scan.alone = !helped;
            assert(editor::start_scan(e));
            editor::scan.started = 0;
            var led = false;
            while editor::scan_files(e, clock_ns()+1000000) { led = led || editor::leader.fd >= 0; }
            assert(led == (helped && cpu::parallelism() > 1));
            if !helped {
                choices = e.choices.copy();
                data = e.choice_data.copy();
                targets = e.targets.copy();
            }
        }
        assert(e.choices == choices && e.choice_data == data && e.targets.len == targets.len);
        assert((choices.len == 0) == (pattern == "absent"));
        for target, i in targets {
            let other = e.targets[i];
            assert(target.a == other.a && target.b == other.b && target.doc == other.doc);
            assert(target.row == other.row && target.last_row == other.last_row);
        }
        // A query that replaces this one stops the leader at any point.
        assert(editor::start_scan(e));
        editor::scan.started = 0;
        for _ in rand_int(seed, 8) { let _ = editor::scan_files(e, clock_ns()+500000); }
        editor::cancel_scan();
        assert(editor::leader.fd < 0);
    }
    for id in 1..3 { editor::release_text(e.docs[id]); }
}

fn main() {
    if arg_count() > 1 { check_leader(args()[1]); print("parallel searches passed"); return; }
    check_resume();
    check_long_lines();
    check_stream();
    check_open_buffers();
    var shared = hgrep::Decoder {};
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(input);
    for line in split(input, 0) {
        if line.len == 0 { continue; }
        let mode, rest, _ = split_once(line, '\t');
        let pattern, text, _ = split_once(rest, '\t');
        if mode == "E" { out.push(if editor_config(pattern, text) { '1' } else { '0' }); }
        else if mode == "B" { encoded(pattern, text, out, shared); }
        else if mode == "Z" {
            var fresh = hgrep::Decoder {};
            encoded(pattern, text, out, fresh);
        }
        else if mode == "L" { out.push(if language(pattern, text) { '1' } else { '0' }); }
        else if mode == "G" || mode == "D" {
            out.push(if ignored(pattern, text, mode == "D") { '1' } else { '0' });
        } else { workspace(pattern, text, mode == "1", out); }
        out.push(0);
    }
    write_stdout(out);
}
