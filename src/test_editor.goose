import term.logging;
import term.terminal;
import term.render;
import term.ui.formatter;
import tui.buffer;
import term.application;
import term.application.read_ahead;
import term.application.handlers;
import term.configuration;
import term.input;
import term.picker;
import term.ui.picker_match;
import term.commands;
import term.prompt;
import term.commands.typed;
import term.commands.transform;
import term.commands.typed_files;
import term.commands.windows;
import view.files;
import stdx.bytes;
import stdx.fs;
import view.encoding;
import term.commands.search;
import term.commands.syntax;
import term.commands.shell;
import term.config;
import term.config.load;
import term.keymap;
import term.commands.edit;
import term.commands.insert;
import term.commands.movement;
import view.editor;
import view.object_selections;
import view.graphics;
import view.sync;
import term.settings;
import view.register;
import term.args;
import core.syntax;
import core.history;
import core.chars;
import core.graphemes;
import core.transaction;
import core.selection;
import os;
import platform.linux;
import lsp.completion;
import lsp.result;
import lsp.state;
import lsp.services;
import core.snippets;

// Compare the grouped interactive command with Helix's loop over
// insert_char. Merge adjacent cursors, cross grapheme boundaries and
// compare final directed selections as well as inserted text.
fn interactive_insert_tests() {
    for source in [
        "", "abc def", "))(())''[]", "'' x \r\n\"", "́x\ń", "🇦🇧🇨🇨🇦\r\n🇧🇨",
        "👨‍👨‍👦 ‍🙂", "क्‍क् कक", "؀؀x؀a", "각", "\t) a\n‍",
    ] {
        // Acute accent, ZWJ, virama, regional indicator, Prepend,
        // pictograph and Hangul vowel after the ASCII delimiters.
        for ch, i in [
            97, 40, 41, 39, 34, 32, 0x301, 0x200D, 0x94D, 0x1F1E6, 0x600, 0x1F642, 0x1161,
        ] {
            let n = 2+i%5;
            for append in [false, true] {
                var text: u8[>..] = [];
                var expected: hx::Range[>..] = [];
                var primary = 0;
                for grouped in [false, true] {
                    var config = editor::Config {};
                    var history = hx::History {};
                    var registers = reg::Registers {};
                    var e = editor::Editor { config: config, history: history, registers: registers, .. };
                    editor::init(e);
                    editor::switch(e, editor::new_buffer(e, "", source));
                    var pos = 0;
                    e.ranges.clear();
                    while pos < source.len {
                        let after = hx::next_grapheme(source, pos, true);
                        e.ranges.push(hx::range(pos, after));
                        pos = if i%2 == 0 { after } else { hx::next_grapheme(source, after, true) };
                    }
                    if source.len == 0 || i%3 == 0 { e.ranges.push(hx::point(source.len)); }
                    e.primary = e.ranges.len/2;
                    editor::normalize(e);
                    editor::insert_mode(e, append);
                    if grouped { editor::insert_char(e, ch, n); }
                    else { for _ in n { editor::insert_char(e, ch); } }
                    assert(!e.error);
                    if grouped {
                        assert(editor::active_text(e)[..] == text[..]);
                        assert(e.ranges[..] == expected[..] && e.primary == primary);
                    } else {
                        text.append(editor::active_text(e));
                        expected.append(e.ranges);
                        primary = e.primary;
                    }
                    editor::release(e);
                }
            }
        }
    }
}

// Keys that wait for the editor must do what they do one after the other.
fn type_through(source: const u8[:], settings: const u8[:], keys: const u8[:], append: bool, apart: bool,
                out: u8[>..]&) {
    var config = editor::Config {};
    var err: u8[>..] = [];
    assert(config::load(config, settings, err));
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    editor::switch(e, editor::new_buffer(e, "", source));
    var frame = tui::Frame {};
    var pos = 0;
    e.ranges.clear();
    while pos < source.len {
        let after = hx::next_grapheme(source, pos, true);
        e.ranges.push(hx::range(pos, after));
        pos = hx::next_grapheme(source, after, true);
    }
    e.ranges.push(hx::point(source.len));
    editor::normalize(e);
    editor::insert_mode(e, append);
    e.last_insert.clear();
    var input = editor::TerminalEvents {};
    for from in 0..(if apart { keys.len } else { 1 }) {
        input.bytes.append(if apart { keys[from..from+1] } else { keys });
        input.pending = true;
        while input.pending { let _ = editor::process_input(e, frame, input, true); }
    }
    assert(!e.error);
    format(out, editor::active_text(e), "|", e.last_insert, "|", e.completion_pos, e.completion_due >= 0, e.primary);
    for r in e.ranges { format(out, " ", r.anchor, ":", r.head); }
    editor::normal_mode(e);
    editor::travel(e, -1);
    format(out, "|", editor::active_text(e));
    editor::release(e);
}

fn typed_ahead_tests() {
    var rng = 77;
    for source in ["", "abc def", "'' x \r\n\"", "\xcc\x81x\n\xcc\x81", "🇦🇧🇨🇨🇦\r\n🇧🇨", "क्‍क् कक", "\xd8\x80\xd8\x80x\xd8\x80a",
                   "a\nb\nc\n"] {
        for settings in ["", "[editor]\ncompletion-trigger-len = 4\n", "[keys.insert]\nj = { k = \"normal_mode\" }\n",
                         "[keys.insert]\nb = \"insert_newline\"\n", "[editor.auto-pairs]\n'a' = 'z'\n"] {
            for round in 12 {
                var keys: u8[>..] = [];
                for _ in 1+round*2 {
                    rng = (rng*1103515245+12345) & 0x7fffffff;
                    keys.push("abcjkz_9 (\"."[(rng >> 16)%(if round%2 == 0 { 8 } else { 12 })]);
                }
                var alone: u8[>..] = [];
                var together: u8[>..] = [];
                type_through(source, settings, keys, round%3 == 0, true, alone);
                type_through(source, settings, keys, round%3 == 0, false, together);
                if alone != together { print(keys, "\n", alone, "\n", together); }
                assert(alone == together);
            }
        }
    }
}

fn repeat_motion_tests() {
    // At the start of the buffer, [p keeps flipping the first range.
    // Alt-. must preserve that alternation, even for an enormous count.
    for keys, i in [
        "[p100000000<A-.>", "[p99999999<A-.>", "fz100000000<A-.>",
    ] {
        var config = editor::Config {};
        var history = hx::History {};
        var registers = reg::Registers {};
        var e = editor::Editor { config: config, history: history, registers: registers, .. };
        editor::init(e);
        editor::switch(e, editor::new_buffer(e, "", "abc\n"));
        assert(editor::run_keys(e, keys));
        assert(e.ranges.len == 1 && e.primary == 0);
        assert(e.ranges[0] == (if i == 0 { hx::range(1, 0) } else { hx::range(0, 1) }));
        editor::release(e);
    }
}

fn search_cycle_tests() {
    // All four commands wrap through three matches. A count of 100
    // million has one step left over after the last complete pass.
    for keys, i in [
        "/a<ret>100000000n", "/a<ret>100000000N",
        "/a<ret>v100000000n", "/a<ret>v100000000N",
    ] {
        var config = editor::Config {};
        var history = hx::History {};
        var registers = reg::Registers {};
        var e = editor::Editor { config: config, history: history, registers: registers, .. };
        editor::init(e);
        editor::switch(e, editor::new_buffer(e, "", "a ax a\n"));
        assert(editor::run_keys(e, keys));
        assert(e.status == "Wrapped around document" && !e.error);
        assert(editor::cursor(e) == (if i%2 == 0 { 5 } else { 0 }));
        if i < 2 { assert(e.ranges.len == 1 && e.primary == 0); }
        else { assert(e.ranges == [hx::range(0, 1), hx::range(2, 3), hx::range(5, 6)]); }
        editor::release(e);
    }
}

fn preview_selection_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    var text: u8[>..] = [];
    text.resize(8192, 'a');
    text.append(" last\n");
    editor::switch(e, editor::new_buffer(e, "", text));
    assert(editor::run_keys(e, "%s"));
    let original = e.ranges[0];
    var err: u8[>..] = [];
    for action in ["cancel", "change", "register", "empty", "complete", "commit", "stale"] {
        // Force a yield without relying on the speed of the machine.
        if !editor::prompting(e) { assert(editor::run_keys(e, "%s")); }
        e.prompt.clear();
        e.prompt.append("a");
        e.prompt_pos = 1;
        assert(hx::prepare_query(text, "a", true, err));
        e.regex = editor::RegexPreview { doc: e.doc, revision: e.docs[e.doc].revision,
                                         generation: hx::search_generation, .. };
        assert(!editor::regex_preview_tick(e, 1));
        assert(e.ranges == [original] && e.scan_ranges.len > 0 && e.scan_ranges.len < 8192);
        if action == "change" {
            editor::dispatch(e, "s");
            let _ = editor::regex_preview_tick(e, 0);
            assert(e.ranges == [hx::range(8194, 8196)]);
        } else if action == "register" {
            e.prompt_register = true;
            editor::dispatch(e, ".");
            assert(e.prompt == "aa");
        } else if action == "stale" {
            e.regex.revision--;
            assert(!editor::regex_preview_tick(e, 0));
            assert(e.ranges == [original] && e.regex.doc < 0);
        } else if action == "empty" {
            editor::dispatch(e, "backspace");
            assert(e.prompt.len == 0 && editor::regex_preview_tick(e, 0));
            assert(e.ranges.len == 8193);
        } else if action == "complete" {
            while editor::pending_regex(e) { let _ = editor::regex_preview_tick(e, 1); }
            assert(e.ranges.len == 8193 && e.ranges[8192] == hx::range(8194, 8195));
        } else if action == "commit" {
            let generation = hx::search_generation;
            editor::dispatch(e, "ret");
            assert(hx::search_generation == generation);
            assert(e.ranges.len == 8193 && e.regex.doc < 0);
            editor::dispatch(e, "%");
        }
        if editor::prompting(e) { editor::dispatch(e, "esc"); }
        assert(e.regex.doc < 0 && e.scan_ranges.len == 0 && e.ranges == [original]);
    }
    editor::release(e);
}

fn preview_validation_tests() {
    for action in ["accept", "revision", "smart", "changed", "forward", "reverse", "nowrap", "empty", "invalid"] {
        var config = editor::Config {};
        var history = hx::History {};
        var registers = reg::Registers {};
        var e = editor::Editor { config: config, history: history, registers: registers, .. };
        editor::init(e);
        editor::switch(e, editor::new_buffer(e, "", "AaaA\n"));
        let motion = action == "forward" || action == "reverse" || action == "nowrap";
        if !motion { editor::dispatch(e, "%"); }
        let original = e.ranges[0];
        let keys = if action == "forward" { "/a" } else if motion { "?a" }
                   else if action == "empty" { "sz" } else if action == "invalid" { "s[" } else { "sa" };
        assert(editor::run_keys(e, keys));
        let _ = editor::regex_preview_tick(e, 0);
        assert(!editor::pending_regex(e));
        let view = e.tree.focus;
        let entries = e.jumps[view].entries.len;
        assert((action != "invalid") == editor::current_regex(e));
        if action == "revision" { e.regex.revision--; }
        else if action == "smart" { config.smart_case = false; }
        else if action == "nowrap" { config.wrap_search = false; }
        else if action == "changed" {
            var err: u8[>..] = [];
            assert(hx::prepare_query("AaaA\n", "A", true, err));
        }
        let generation = hx::search_generation;
        editor::dispatch(e, "ret");
        assert(e.regex.doc < 0 && e.scan_ranges.len == 0);
        let reused = action == "accept" || action == "forward" || action == "reverse" || action == "empty";
        assert((hx::search_generation == generation) == reused);
        if action == "invalid" {
            assert(e.jumps[view].entries.len == entries && e.ranges == [original]);
        } else if action == "empty" {
            assert(e.error && e.status == "nothing selected" && e.ranges == [original]);
        } else if action == "nowrap" { assert(e.ranges == [original]); }
        else {
            if action == "smart" { assert(e.ranges == [hx::range(1, 2), hx::range(2, 3)]); }
            else if action == "forward" { assert(e.ranges == [hx::range(1, 2)]); }
            else if action == "reverse" { assert(e.ranges == [hx::range(3, 4)]); }
            else { assert(e.ranges.len == 4); }
            editor::dispatch(e, "C-o");
            assert(e.ranges == [original]);
        }
        editor::release(e);
    }
}

fn picker_rescore_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::open_picker(e, keys::Picker.Last);
    assert(e.error && e.status == "no last picker");
    editor::clear_status(e);
    editor::picker_begin(e, editor::Picker.Files, pick::Table.Files);
    for i in 4096 {
        if i > 0 { e.choices.push('\n'); }
        format(e.choices, if i%2 == 0 { "src/" } else { "tests/" }, "file", i, ".goose");
    }
    e.query.append("src");
    editor::publish_rows(e, true, 1);
    assert(e.picker_busy && pick::filter_pending() && e.candidates.len == 0);
    e.query.clear();
    e.query.append("tests");
    editor::publish_rows(e, true, 1);
    assert(pick::scored_rows() == 64 && e.picker_published == 0);
    var chosen = keys::Bound {};
    editor::picker_key(e, "esc", chosen);
    assert(!e.picker_busy && !pick::filter_pending() && !editor::picking(e));
    editor::open_picker(e, keys::Picker.Last);
    let _ = editor::advance_picker(e, true);
    assert(!e.picker_busy && e.candidates.len == 2048 && e.picker_total == 4096);
    assert(e.candidates[0] == 1 && e.candidates[2047] == 4095);
    e.choice = 100;
    let selected = editor::picker_index(e);
    for i in 200 { format(e.choices, "\ntests/a", i); }
    editor::publish_rows(e, false, 1);
    assert(e.picker_busy && editor::picker_index(e) == selected);
    while e.picker_busy { let _ = editor::picker_tick(e); }
    // Rust's render_picker clamps the cursor rank when the new result
    // snapshot places a better match above a previously selected file.
    assert(e.choice == 100 && editor::picker_index(e) != selected && e.candidates.len == 2248);
    e.picker_root.append("/repo");
    var file: u8[>..] = [];
    editor::picker_file(e, editor::picker_index(e), file);
    assert(file == "/repo/tests/a100");
    e.query.append(" ");
    editor::refilter(e);
    assert(e.choice == 100);
    e.query.append("a");
    editor::publish_rows(e, true, 1);
    assert(e.choice == 0 && pick::filter_pending());
    let _ = editor::advance_picker(e, true);
    assert(e.candidates.len == 200);
    for i in 200 { format(e.choices, "\ntests/b", i, "a"); }
    editor::publish_rows(e, false, 1);
    assert(pick::filter_pending());
    editor::hide_picker(e);
    editor::open_picker(e, keys::Picker.Last);
    let _ = editor::advance_picker(e, true);
    assert(e.candidates.len == 400 && !pick::filter_pending());
    editor::picker_key(e, "C-t", chosen);
    assert(!e.picker_preview);
    editor::hide_picker(e);
    editor::open_picker(e, keys::Picker.Last);
    assert(!e.picker_preview);
    editor::hide_picker(e);

    editor::picker_begin(e, editor::Picker.Explorer, pick::Table.Files);
    assert(e.picker_preview);
    e.choices.append("../");
    for i in 2048 { format(e.choices, "\nsrc", i, "/"); }
    for i in 2048 { format(e.choices, "\nfile", i); }
    e.query.append("src");
    editor::publish_rows(e, true, 1);
    assert(e.picker_busy && pick::filter_pending() && e.candidates.len == 0);
    let _ = editor::advance_picker(e, true);
    assert(!e.picker_busy && e.candidates.len == 2048 && e.picker_total == 4097);
    assert(e.candidates[0] == 1 && e.candidates[2047] == 2048);
    editor::hide_picker(e);

    editor::picker_begin(e, editor::Picker.Search, pick::Table.Search);
    for i in 1024 {
        if i > 0 { e.choices.push('\n'); }
        format(e.choices, "src/file.rs:", i+1);
    }
    e.picker_path.append("file");
    editor::publish_rows(e, true, 1);
    assert(pick::filter_pending());
    e.headless = true;
    editor::picker_key(e, "end", chosen);
    assert(!e.picker_busy && !pick::filter_pending() && editor::picker_index(e) == 1023);
    editor::hide_picker(e);
}

fn picker_column_rescore_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::picker_begin(e, editor::Picker.Service, pick::Table.WorkspaceDiagnostics);
    let rows = 20480;
    for i in rows {
        if i > 0 { e.choices.push('\n'); }
        format(e.choices, if i%2 == 0 { "WARN" } else { "INFO" },
               "\trust-analyzer\tE123\tsrc/main.rs:", i, "\tUnknown type\rsee declaration");
    }
    // Force a yield after every chunk and change the query twice
    // before a scan completes, including a return to the empty query.
    e.query.append("declar %sev WARN");
    editor::publish_rows(e, true, 1);
    assert(e.picker_busy && pick::filter_pending() && pick::scored_rows() == 64);
    e.query.clear();
    e.query.append("type %path main %sev INFO");
    editor::publish_rows(e, true, 1);
    assert(e.picker_busy && pick::scored_rows() == 64 && e.picker_total == rows);
    e.query.clear();
    editor::publish_rows(e, true, 1);
    assert(!e.picker_busy && !pick::filter_pending() && e.filtered == e.choices);
    e.query.append("declar %sev WARN");
    editor::publish_rows(e, true, 1);
    var partial = false;
    var turns = 0;
    while e.picker_busy {
        editor::publish_rows(e, false, 1);
        assert(e.picker_total == rows && turns < 3000);
        if e.picker_busy && e.candidates.len > 0 {
            partial = true;
            assert(editor::picker_index(e) == 0 && e.candidates.len < rows/2);
        }
        turns++;
    }
    assert(partial && e.candidates.len == rows/2 && e.picker_published == e.choices.len);
    for index, i in e.candidates { assert(index == i*2); }
    // A replacement may have the same size, query and title. Restart
    // inside the first scan chunk and drain synchronously for replay.
    editor::publish_rows(e, true, 1);
    assert(e.picker_busy && pick::scored_rows() == 64);
    e.choices[..4].copy_from("INFO");
    editor::publish_rows(e, true, 1);
    let _ = editor::advance_picker(e, true);
    assert(!e.picker_busy && e.candidates.len == rows/2-1 && editor::picker_index(e) == 2);
    editor::hide_picker(e);
}

fn picker_buffer_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    e.config.buffer_previous = false;
    let first = editor::new_buffer(e, "first.rs", "fn main() {\n    run();\n}\n");
    editor::switch(e, first);
    editor::select(e, hx::range(16, 19));
    let other = editor::new_buffer(e, "second.py", "def f():\n    pass\n");
    editor::switch(e, other);
    e.docs[first].tab_width = 8;
    editor::picker_buffers(e);
    assert(e.candidates.len == 2 && e.targets[0].doc == other && e.targets[1].doc == first);
    editor::picker_preview(e);
    assert(e.preview_doc == other && e.preview.len == 0 && editor::picker_preview_text(e) == editor::active_text(e));
    assert(editor::picker_preview_options(e).language == syntax::language_id("python"));
    assert(e.preview_line == 0 && e.preview_last_line == 0);
    let previous = e.preview_revision;
    var t = hx::Transaction {};
    hx::change(t, 0, 0, "# added\n");
    assert(editor::apply(e, t));
    assert(editor::picker_preview_doc(e) < 0);
    editor::picker_preview(e);
    assert(e.preview_revision != previous && e.preview_revision == e.docs[other].revision);
    assert(e.preview_line == 1 && editor::picker_preview_text(e) == "# added\ndef f():\n    pass\n");
    e.choice = 1;
    editor::picker_preview(e);
    assert(e.preview_doc == first && e.preview.len == 0 && e.preview_line == 1);
    assert(editor::picker_preview_text(e) == "fn main() {\n    run();\n}\n");
    let opts = editor::picker_preview_options(e);
    assert(opts.language == syntax::language_id("rust") && opts.tab_width == 8 && opts.revision == e.docs[first].revision);
    var chosen = keys::Bound {};
    editor::picker_key(e, "A-ret", chosen);
    assert(e.doc == first && e.picker == editor::Picker.Buffers);
    // The same preview now belongs to the active editor.
    assert(editor::picker_preview_text(e) == editor::active_text(e) && e.preview.len == 0);
    editor::hide_picker(e);
    assert(editor::picker_preview_doc(e) < 0 && editor::picker_preview_options(e).revision == -1);
    editor::release(e);
}

fn picker_jump_tests() {
    // Cover UTF-8 continuation bytes crossing all eight word lanes.
    var sample: u8[>..] = [];
    for _ in 31 { sample.append("好🎁a\n\ré"); }
    var at = 0;
    var ordinal = 0;
    var line = 0;
    while at <= sample.len {
        var from_byte = editor::JumpPosition {};
        var from_scalar = editor::JumpPosition {};
        editor::advance_jump_position(sample, from_byte, at, true);
        editor::advance_jump_position(sample, from_scalar, ordinal, false);
        assert(from_byte == from_scalar && from_scalar.byte == at && from_scalar.scalar == ordinal);
        assert(from_byte.row == line);
        if at == sample.len { break; }
        if sample[at] == '\n' { line += 1; }
        ordinal += 1;
        at = hx::next_char(sample, at);
    }

    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    editor::switch(e, editor::new_buffer(e, "", "éa\r\nβð\n文字Q"));
    editor::select(e, hx::range(0, 2));
    e.ranges.push(hx::range(7, 5));
    e.primary = 1;
    editor::push_jump(e);
    editor::select(e, hx::range(2, 5));
    editor::push_jump(e);
    editor::select(e, hx::range(16, 10));
    editor::push_jump(e);
    editor::picker_jumps(e);
    assert(e.candidates.len == 3 && e.targets[0].row == 2 && e.targets[1].row == 0 && e.targets[2].row == 1);
    assert(e.choices == "1\t[scratch]:3\t (*)\t文字\n1\t[scratch]:1\t (*)\ta\n1\t[scratch]:2\t (*)\té β");
    editor::hide_picker(e);

    // The label is a snapshot, but the live preview and action resolve
    // the old selection's scalar coordinates against the new document.
    var t = hx::Transaction {};
    hx::change(t, 0, 3, "🧩\n");
    assert(editor::apply(e, t));
    editor::checkpoint(e);
    editor::open_picker(e, keys::Picker.Last);
    editor::picker_preview(e);
    assert(e.preview_line == 3 && e.targets[2].row == 2 && starts_with(e.choices, "1\t[scratch]:3"));
    e.choice = 2;
    editor::picker_preview(e);
    assert(e.preview_line == 2);
    var chosen = keys::Bound {};
    editor::picker_key(e, "ret", chosen);
    assert(e.ranges.len == 2 && e.primary == 1);
    assert(e.ranges[0] == hx::range(0, 4) && e.ranges[1] == hx::range(9, 7));
    hx::reset(t);
    hx::change(t, 0, editor::active_text(e).len, "x");
    assert(editor::apply(e, t));
    editor::open_picker(e, keys::Picker.Last);
    e.choice = 0;
    editor::picker_key(e, "ret", chosen);
    assert(e.ranges.len == 1 && e.ranges[0] == hx::point(1));
    editor::picker_jumps(e);
    for row in e.targets { assert(row.row == 0); }
    editor::hide_picker(e);
    editor::release(e);
}

fn picker_start_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    editor::switch(e, editor::new_buffer(e, "", ""));
    e.config.files.depth = 0;
    e.headless = true;
    editor::open_picker(e, keys::Picker.Files { keys::Root.Buffer });
    assert(e.error && e.status == "Current buffer has no parent, opening file picker in current working directory");
    assert(e.picker == editor::Picker.Files && e.picker_root == e.cwd && !e.picker_busy);
    editor::hide_picker(e);
    editor::open_picker(e, keys::Picker.Explorer { keys::Root.Buffer });
    assert(e.error && e.status == "Current buffer has no parent, opening file explorer in current working directory");
    assert(e.picker == editor::Picker.Explorer && e.picker_root == e.cwd && !e.picker_busy);
    assert(e.filtered == e.choices && e.candidates.len == e.picker_total);
    editor::hide_picker(e);
    e.cwd.clear();
    e.cwd.append("/dev/null/nonexistent");
    e.root.clear();
    e.root.append(e.cwd);
    let workspace: keys::Picker[2] = [keys::Picker.Files { keys::Root.Workspace }, keys::Picker.Explorer { keys::Root.Workspace }];
    for picker in workspace {
        editor::open_picker(e, picker);
        assert(e.error && e.status == "Workspace directory does not exist" && !editor::picking(e));
    }
    let working: keys::Picker[2] = [keys::Picker.Files { keys::Root.WorkingDirectory }, keys::Picker.Explorer { keys::Root.WorkingDirectory }];
    for picker in working {
        editor::open_picker(e, picker);
        assert(e.error && e.status == "Current working directory does not exist" && !editor::picking(e));
    }
    let buffer: keys::Picker[2] = [keys::Picker.Files { keys::Root.Buffer }, keys::Picker.Explorer { keys::Root.Buffer }];
    for picker in buffer {
        editor::open_picker(e, picker);
        assert(e.error && e.status == "Current buffer has no parent and current working directory does not exist");
        assert(!editor::picking(e));
    }
    editor::open_picker(e, keys::Picker.Search);
    e.query.append("abc");
    editor::refilter(e, true);
    assert(editor::advance_picker(e, true));
    // The dynamic query only logs that the directory is missing.
    assert(!e.error && e.status.len == 0 && !e.picker_busy && e.candidates.len == 0);
    editor::hide_picker(e);
    editor::release(e);
}

fn picker_prompt_tests(e: editor::Editor&) {
    var chosen = keys::Bound {};
    assert(reg::set(e.registers, 'x', "src/"));
    editor::picker_begin(e, editor::Picker.Files, pick::Table.Files);
    e.choices.append("main.rs\nsrc/main.rs\nsrc/main.rs.txt");
    editor::refilter(e);
    for key in ["m", "a", "i", "n", "C-r", "down", "C-a", "C-q"] {
        editor::picker_key(e, key, chosen);
    }
    assert(e.picker_register && e.choice == 1 && e.query == "main" && e.picker_pos == 0);
    editor::picker_key(e, "A-x", chosen);
    assert(!e.picker_register && e.query == "src/main" && e.picker_pos == 4);
    assert(e.choice == 0 && e.candidates == [1, 2]);
    editor::picker_key(e, "C-j", chosen);
    editor::picker_key(e, "C-m", chosen);
    assert(e.query == "src/jmmain" && editor::picking(e));
    editor::hide_picker(e);

    assert(reg::set(e.registers, '/', "100% charged"));
    editor::open_picker(e, keys::Picker.Search);
    var frame = tui::Frame {};
    var screen: u8[>..] = [];
    let before = e.config.view.cursor_insert;
    e.config.view.cursor_insert = tui::CursorShape.Underline;
    editor::render(e, frame, 96, 24, screen);
    screen.clear();
    tui::snapshot(frame, frame.bounds, screen);
    assert(find(screen, "100% charged") >= 0 && frame.cursor.kind == tui::CursorShape.Underline);
    e.config.view.cursor_insert = before;
    editor::picker_key(e, "ret", chosen);
    assert(e.query == "100\\% charged" && e.picker_pattern == "100% charged");
    assert(e.picker_pos == e.query.len && e.picker_busy);
    editor::hide_picker(e);
    assert(reg::set(e.registers, '/', ""));
    editor::open_picker(e, keys::Picker.Search);
    editor::picker_key(e, "ret", chosen);
    assert(e.picker == editor::Picker.Search && e.query.len == 0);
    editor::hide_picker(e);
}

fn popup_keys() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    editor::switch(e, editor::new_buffer(e, "", "123456789"));
    for kind in [tui::PopupKind.Shell, tui::PopupKind.Variables] {
        editor::show_popup(e, kind, "content");
        let before = editor::cursor(e);
        editor::handle_key(e, "l");
        assert(editor::cursor(e) == before + 1 && e.popup == "content");
        editor::handle_key(e, "C-d");
        assert(e.popup_offset == 1);
        editor::picker_begin(e, editor::Picker.Buffers, pick::Table.Buffers);
        assert(e.popup_kind == kind && e.table == pick::Table.Buffers);
        editor::handle_key(e, "esc");
        assert(!editor::picking(e) && e.popup == "content");
        editor::handle_key(e, "i");
        assert(e.mode == editor::Mode.Insert && e.popup == "content");
        editor::handle_key(e, "esc");
        assert(e.popup.len == 0 && e.mode == editor::Mode.Insert);
        editor::handle_key(e, "esc");
        assert(e.mode == editor::Mode.Normal);
        editor::show_popup(e, kind, "second");
        editor::handle_key(e, "C-c");
        assert(e.popup.len == 0);
    }
    editor::show_popup(e, tui::PopupKind.Hover, "hover");
    editor::handle_key(e, "l");
    assert(e.popup.len == 0);
    editor::release(e);
}

// A failed completion must preserve the directed selections, the
// preceding undo step, the active snippet and the dot command.
// The terminal may infer Shift from a Unicode scalar, report it directly
// or fold it into a CSI-u alternate key. Only the recording keeps the raw
// modifier. Motion and insertion still use the same canonical spelling.
fn macro_input_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    editor::switch(e, editor::new_buffer(e, "", "aa\nbb\ncc\n"));
    var input = editor::TerminalEvents {};
    input.bytes.append("QAvÉΣ\x1b[65u\x1b[97:65;2u\x1b[97;2u\x1b[45;2u\x1b[27uQjq");
    input.pending = true;
    while editor::next_ready(input, true) {
        editor::dispatch(e, input.key, input.decoder.shifted_char);
        editor::consume_event(input);
    }
    assert(input.bytes.len == 0 && !e.error && e.recording < 0);
    var values = reg::Values {};
    reg::saved(registers, '@', values);
    assert(reg::get(values, 0) == "<S-A>v<S-É><S-Σ>AA<S-a><S-minus><esc>");
    // <S-a> parses as A on replay. The live key had no alternate scalar.
    assert(editor::active_text(e) == "aavÉΣAAa-\nbbvÉΣAAA-\ncc\n");
    editor::release(e);
}

fn completion_capacity_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, headless: true, .. };
    editor::init(e);
    let source = "pr\npr\nprefix\n";
    editor::switch(e, editor::new_buffer(e, "", source));
    assert(editor::run_keys(e, "geiX<esc>%s^pr$<ret>a<C-x><C-n>"));
    assert(e.completion && e.completion_selected == 0 && e.ranges.len == 2);
    let left = e.ranges[0];
    let right = e.ranges[1];
    let primary = e.primary;
    let previous = e.docs[e.doc].branch;
    let reserved = e.reserved_bytes;
    let size = e.history.data.len;
    // Simulate other open buffers using nearly all document storage.
    e.reserved_bytes = unix::document_limit()-3;
    assert(editor::run_keys(e, "<ret>"));
    e.reserved_bytes = reserved;
    assert(e.error && e.status == "Edit exceeds the document size limit for this build");
    assert(e.ranges.len == 2 && e.ranges[0] == left && e.ranges[1] == right && e.primary == primary);
    assert(e.docs[e.doc].branch == previous && e.history.data.len == size && e.insert_changes.len == 0);
    assert(editor::run_keys(e, "<esc>u") && editor::active_text(e) == source);
    editor::stop(e);

    svc::clear_result();
    svc::update_buffer("", source, "", "", true);
    svc::selections([hx::point(2), hx::point(5)], 0, false, 1);
    var old = snippet::Rendered {};
    assert(snippet::render("OLD $1", snippet::Context {}, old));
    snippet::insert(svc::active, old, 0);
    snippet::activate(svc::active);
    svc::snippet_state.pending = true;
    let tiny = hx::EditBudget { bytes: 100, history: 8, edits: 2, selections: 2 };
    svc::insert_completion(2, hx::range(0, 2), "print($1)", true, false, null, 0, -1, tiny);
    assert(svc::result.error && svc::result.status == "Edit exceeds the undo history size limit for this build");
    assert(svc::result.edits.len == 0 && svc::result.data.len == 0 && svc::result.selections.len == 0);
    assert(svc::snippet_state.pending && svc::active.stops.len == 2 && svc::active.stops[0].start == 4);
    svc::clear_result();
    svc::snippet_state.pending = false;
    snippet::clear(svc::active);

    // Every line in this short snippet expands to the enclosing indent.
    var indent: u8[>..] = [];
    var lines: u8[>..] = [];
    indent.resize(8192, ' ');
    lines.resize(600, '\n');
    svc::update_buffer("", indent, "", "", true);
    var data: u8[>..] = [];
    var edits: svc::Edit[>..] = [];
    var selected: hx::Range[>..] = [];
    data.append("seed");
    assert(svc::render_preview([hx::point(indent.len)], lines, true, indent.len, data, edits, selected, true) < 0);
    assert(data == "seed" && edits.len == 0 && selected.len == 0);
    svc::insert_completion(indent.len, hx::point(indent.len), lines, true, false, null);
    assert(svc::result.error && svc::result.edits.len == 0 && svc::result.data.len == 0);
    svc::clear_result();
    svc::stop();
}

// A checkpoint before an edit can still depend on the word after it.
// Compare retained windows with new layouts after edits and history travel.
fn wrap_edit_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    var initial: u8[>..] = [];
    for _ in 1200 { initial.append("one two three λ\té🍎abcdefghi + "); }
    editor::switch(e, editor::new_buffer(e, "wrap.txt", initial));

    fn check() {
        let text = editor::active_text(e);
        let rev = e.docs[e.doc].revision;
        var cached: tui::VisualLine[>..] = [];
        var full: tui::VisualLine[>..] = [];
        for width in [13, 43, 117] {
            var opts = tui::Options { soft_wrap: true, revision: rev, .. };
            cached.clear();
            full.clear();
            tui::format_line(cached, text, 0, 0, text.len, width, opts, [], text.len, -1, 12);
            opts.revision = -1;
            tui::format_line(full, text, 0, 0, text.len, width, opts, [], text.len, -1, 12);
            assert(cached[..] == full[..]);
        }
    }

    fn insert(at: i64, data: const u8[:]) {
        var t = hx::Transaction {};
        hx::change(t, at, at, data);
        assert(editor::apply(e, t));
    }

    fn retained() -> i64 {
        for entry in tui::wrap_entries {
            if entry.revision == e.docs[e.doc].revision && entry.geometry.width == 43 {
                return entry.count;
            }
        }
        0
    }

    check();
    let count = retained();
    assert(count > 20);
    insert(initial.len, "tail");
    insert(initial.len+4, "́");
    assert(retained() >= count-1);
    check();
    editor::checkpoint(e);
    // Mutate the lookahead of a saved row boundary. A combining
    // scalar can extend the last grapheme examined by the old layout.
    var pos = 0;
    for entry, i in tui::wrap_entries {
        if entry.revision == e.docs[e.doc].revision && entry.geometry.width == 43 {
            let at = i*tui::WRAP_POINTS + 12;
            pos = tui::wrap_points[at].through;
            break;
        }
    }
    assert(pos > 10000);
    insert(pos, "́");
    assert(retained() == 12);
    check();
    editor::checkpoint(e);
    editor::travel(e, -2);
    assert(editor::active_text(e) == initial && retained() == 12);
    check();
    editor::travel(e, 2);
    assert(retained() == 12);
    check();
    insert(0, "    ");
    assert(retained() == 0);
    check();
}

fn theme_config_tests() {
    var c = editor::Config {};
    var err: u8[>..] = [];
    assert(config::load(c, "theme = 'default'", err) && c.theme == "default");
    assert(config::load(c, "[theme]\nlight='base16_default'\ndark='default'", err) && c.theme == "default");
    assert(config::load(c, "theme={dark='default',light='base16_default',fallback='ayu_dark'}", err));
    assert(c.theme == "ayu_dark" && c.view.adaptive.light == "base16_default");
    for invalid in ["theme={dark='default'}", "[theme]\nlight=3\ndark='default'",
                    "theme={dark='a',light='b',extra='c'}", "[theme]\nlight='b'"] {
        err.clear();
        assert(!config::load(c, invalid, err) && err.len > 0);
    }
}

// Expanded selections belong to a view. Restoring one also needs the
// old character coordinates if the new text has different UTF-8 widths.
fn object_selection_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    let doc = editor::new_buffer(e, "", "Aβ🍎Z\n");
    editor::switch(e, doc);
    let left = e.tree.focus;
    let original = [hx::range(3, 1), hx::range(7, 8)];
    editor::remember_expansion(e, original, 1);
    editor::select(e, hx::range(7, 3));
    e.tree.nodes[left].vp.top = 4;
    editor::split_current(e, tui::Split.Vertical);
    assert(e.ranges[..] == [hx::range(7, 3)] && e.tree.nodes[e.tree.focus].vp.top == 4);
    let right = e.tree.focus;
    assert(e.syntax_stack.len == 2 && e.syntax_ranges.len == 4);
    editor::remember_expansion(e, [hx::range(1, 7)], 0);
    editor::focus(e, left);
    editor::switch(e, editor::new_buffer(e, "", "12345\n"));
    editor::select(e, hx::range(0, 6));
    assert(editor::restore_expansion(e));
    assert(e.primary == 1 && e.ranges[..] == [hx::range(2, 1), hx::range(3, 4)]);
    assert(!editor::restore_expansion(e));
    editor::focus(e, right);
    editor::select(e, hx::range(0, 9));
    assert(editor::restore_expansion(e) && e.ranges[..] == [hx::range(1, 7)]);
    editor::select(e, hx::range(0, 9));
    assert(editor::restore_expansion(e) && e.ranges[..] == original[..] && e.primary == 1);
    assert(e.syntax_stack.len == 0 && e.syntax_ranges.len == 0);
    // An incompatible selection invalidates only the focused view.
    editor::remember_expansion(e, original, 1);
    editor::switch(e, doc, tui::Split.Horizontal);
    assert(e.ranges[..] == [hx::range(0, 1)] && e.tree.nodes[e.tree.focus].vp.top == 0);
    assert(!editor::restore_expansion(e));
    assert(e.syntax_stack.len == 1 && e.syntax_ranges.len == 2);
    editor::close(e, false, false);
    editor::close(e, false, false);
    assert(e.syntax_stack.len == 0 && e.syntax_ranges.len == 0);
    assert(e.history.ranges.len == 0);
    editor::release(e);
}

const LARGE = hx::LARGE_TEXT+4096;

// Large texts stay in place while others are active. There are more of them
// than slots. The services see a change only once they are told.
fn large_document_tests() {
    var config = editor::Config { lsp: false, .. };
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    var seed = rng { s: 7201 };
    // The expected texts, one after another, in the editor and the services.
    var texts: u8[>..] = [];
    for i in 7 {
        let size = if i == 6 { 5000 } else { LARGE };
        for at in LARGE { if at < size { texts.push(if rand_int(seed, 30) == 0 { '\n' } else { 'a'+(at%26) as u8 }); } }
        texts.resize(LARGE*(i+1), 0);
        var name: u8[>..] = [];
        format(name, "/nowhere/", i, ".txt");
        assert(editor::new_buffer(e, name, texts[LARGE*i..LARGE*i+size]) == i);
    }
    editor::switch(e, 0);
    editor::sync_services(e);
    var known: u8[>..] = [];
    known.append(texts);
    fn text_of(all: const u8[:], i: i64) -> const u8[:] { all[LARGE*i..LARGE*i+(if i == 6 { 5000 } else { LARGE })] }
    var synced = 0;
    for _ in 400 {
        let action = rand_int(seed, 6);
        if action < 3 { editor::switch(e, if rand_int(seed, 2) == 0 { rand_int(seed, 7) } else { rand_int(seed, 3) }); }
        else if action < 5 {
            // Move a few bytes, so that the size stays the same.
            let text = text_of(texts, e.doc);
            let a = rand_int(seed, text.len-20);
            let b = a+10+rand_int(seed, min(text.len-a-20, if rand_int(seed, 2) == 0 { 50 } else { text.len }));
            var moved: u8[>..] = [];
            moved.append(text[a..a+5]);
            var t = hx::Transaction {};
            hx::delete(t, a, a+5);
            hx::change(t, b, b, moved);
            assert(editor::apply(e, t));
            let first = LARGE*e.doc+a;
            texts[first..first+b-a-5].move_from(texts[first+5..first+b-a]);
            texts[first+b-a-5..first+b-a].move_from(moved);
        } else {
            editor::sync_services(e);
            known.clear();
            known.append(texts);
            synced = e.doc;
        }
        assert(bytes::same(svc::snapshot_text(), text_of(known, synced)));
        for doc, i in svc::documents {
            if i != synced { assert(bytes::same(svc::stored(doc.text), text_of(known, i))); }
        }
        for &doc, i in e.docs {
            let text = if i == e.doc { editor::active_text(e)[..] } else { editor::stored_text(doc) };
            assert(bytes::same(text, text_of(texts, i)));
        }
        let row = rand_int(seed, 20000);
        let text = editor::active_text(e)[..];
        assert(hx::line_pos(text, row, e.docs[e.doc].revision) == hx::line_pos(text, row));
    }
    svc::closed("/nowhere/2.txt");
}

// Compare the order of random keys, most of which start alike, with
// that of the whole keys.
fn sort_order_tests() {
    var random = rng { s: 7 };
    var text: u8[>..] = [];
    var keys: hx::Range[>..] = [];
    var order: editor::SortKey[>..] = [];
    for round in 400 {
        text.clear();
        keys.clear();
        for _ in rand_int(random, 20)+1 {
            let start = text.len;
            if round%3 == 0 { text.append("shared start"); }
            for _ in rand_int(random, 12) { text.push(rand_int(random, 3) as! u8); }
            keys.push(hx::range(start, text.len));
        }
        for reverse in [false, true] {
            order.clear();
            editor::sorted_keys(text, keys, reverse, order);
            for entry, i in order {
                if i == 0 { continue; }
                let before = compare(hx::fragment(text, keys[order[i-1].index]), hx::fragment(text, keys[entry.index]));
                assert(if before == 0 { order[i-1].index < entry.index } else { (before < 0) != reverse });
            }
        }
    }
}

fn main() {
    large_document_tests();
    sort_order_tests();
    object_selection_tests();
    theme_config_tests();
    wrap_edit_tests();
    macro_input_tests();
    completion_capacity_tests();
    interactive_insert_tests();
    typed_ahead_tests();
    repeat_motion_tests();
    search_cycle_tests();
    preview_selection_tests();
    preview_validation_tests();
    popup_keys();
    picker_rescore_tests();
    picker_start_tests();
    picker_column_rescore_tests();
    picker_buffer_tests();
    picker_jump_tests();
    // Timestamp vectors from helix-term/src/logging.rs.
    var stamp: u8[>..] = [];
    hxlog::format_timestamp(0, 0, stamp);
    assert(stamp=="1970-01-01T00:00:00.000");
    stamp.clear();
    hxlog::format_timestamp(90061, 7, stamp);
    assert(stamp=="1970-01-02T01:01:01.007");
    stamp.clear();
    hxlog::format_timestamp(1709209845, 123, stamp);
    assert(stamp=="2024-02-29T12:30:45.123");
    stamp.clear();
    hxlog::format_timestamp(951868800, 0, stamp);
    assert(stamp=="2000-03-01T00:00:00.000");
    var a = cli::Args {};
    let av = args();
    let tty_test = av.len > 1;
    assert(cli::parse(a, av));
    assert(syntax::detect("/tmp/test.rs", "")==0);
    var r = reg::Registers {};
    var values = reg::Values {};
    assert(reg::set(r, 'a', "x"));
    assert(reg::prepend(r, 'a', "y"));
    reg::saved(r, 'a', values);
    assert(reg::get(values, 0)=="y" && reg::get(values, 2)=="x");
    reg::clear(r, -1);
    var cfg = editor::Config {};
    var err: u8[>..] = [];
    assert(config::load(cfg, "[editor]\ncursorline=true\n[keys.normal]\nspace={ a = \"no_op\" }\n", err));
    assert(cfg.view.cursorline && cfg.bindings.len==2);
    var h = hx::History {};
    var e = editor::Editor { config: cfg, history: h, registers: r, .. };
    editor::init(e);
    editor::switch(e, editor::new_buffer(e, "test.rs", "hello"));
    editor::switch(e, editor::new_buffer(e, "foo.py", "world"));
    editor::switch(e, 0);
    assert(editor::active_text(e)=="hello");
    picker_prompt_tests(e);
    assert(editor::run_keys(e, "iabc<esc>") && editor::active_text(e) == "abchello");
    e.config.lsp = false;
    editor::sync_services(e);
    let _ = editor::service_tick(e);
    editor::invoke_service(e, svc::Command.GotoTabstop { forward: true }, "");
    var frame = tui::Frame {};
    var screen: u8[>..] = [];
    editor::render(e, frame, 80, 24, screen);
    assert(screen.len > 0);
    if tty_test { let _ = editor::interactive(e); }
    editor::stop(e);
    print("editor tests passed");
}
