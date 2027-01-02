import os;
import core.syntax;
import stdx.path;
import view.theme;
import term.ui.preview;
import term.ui.picker;
import term.ui.line;
import term.ui.picker.row_cache;
import core.fuzzy;
import term.ui.picker_query;
import term.settings;
import platform.process;
import core.syntax.transport;
import core.syntax.highlighter;
import core.syntax.languages;
import core.line_ending;

fn main() {
    let argv = args();
    if argv.len == 2 && argv[1] == "--goose-helix-preview-worker" { exit(pick::preview_worker()); }
    var out: u8[>..] = [];
    assert(pick::load_preview("src/test_tui_preview.goose", out) == pick::PREVIEW_FILE);
    let total = out.len;
    assert(total > 0 && pick::preview_total == total);
    assert(pick::load_preview("src/test_tui_preview.goose", out) == pick::PREVIEW_FILE);
    assert(pick::preview_total == total && out.len == total);
    assert(pick::load_preview("src", out) == pick::PREVIEW_DIRECTORY && find(out, "term/") >= 0);
    assert(write_file_atomic("build/tui_preview_binary", "\x7fELF\0\0"));
    assert(pick::load_preview("build/tui_preview_binary", out) == pick::PREVIEW_PLACEHOLDER);
    assert(out == "<Binary file>");
    assert(pick::load_preview("build/missing-picker-preview-xyz", out) == pick::PREVIEW_PLACEHOLDER);
    assert(out == "<File not found>");
    render_preview();
    render_page();
    page_offsets();
    disk_themes();
    preview_files();
    preview_directories();
    search_fields();
    filter_tables();
    cached_rows();
    command_palette();
    large_previews();
    multi_line_preview();
    theme_tables();
    preview_jobs();
    print("Picker preview tests passed");
}

fn finish_preview() {
    let until = clock_ns()+10000000000;
    while !pick::preview_tick() {
        assert(pick::preview_timeout() >= 0 && clock_ns() < until);
        sleep_ms(max(1, pick::preview_timeout()));
    }
    assert(pick::preview_timeout() == -1 && pick::preview_job.enabled);
}

fn preview_jobs() {
    pick::enable_preview_worker();
    if !pick::preview_job.enabled { return; }
    var config = editor::Config {};
    config.view.rainbow_brackets = true;
    let file = "build/tui_preview_cache/scheduled.rs";
    let other = "build/tui_preview_cache/other.txt";
    var out: u8[>..] = [];
    var data: u8[>..] = [];
    for i in 3200 { format(data, "fn hello", i, "() { let x = 1; }\n"); }
    assert(write_file_atomic(file, data) && write_file_atomic(other, "second file"));
    // Debounce without prolonging the delay for a redraw of the same item.
    assert(pick::request_preview(file, out, -1, config) == pick::PREVIEW_LOADING);
    let first = pick::preview_job.due;
    assert(first > 0 && pick::preview_job.child == 0 && pick::preview_timeout() >= 0);
    let _ = pick::request_preview(file, out, -1, config);
    assert(first == pick::preview_job.due);
    let _ = pick::request_preview(other, out, -1, config);
    assert(pick::preview_job.request.file == other);
    pick::preview_job.due = 0;
    assert(!pick::preview_tick());
    let stale = pick::preview_job.child;
    assert(proc::alive(stale));
    let _ = pick::request_preview(file, out, -1, config);
    assert(pick::preview_job.cancelled && out == pick::LOADING_PREVIEW);
    finish_preview();
    assert(!proc::alive(stale));
    assert(pick::request_preview(file, out, -1, config) == pick::PREVIEW_FILE);
    assert(out.len == pick::PREVIEW_PREFIX && out == data[..out.len]);
    let id = pick::prepared_preview(file, out);
    assert(id >= 0 && pick::previews[id].partial && pick::preview_timeout() < 0);
    let _ = pick::request_preview(file, out, 2750, config);
    assert(out == pick::LOADING_PREVIEW);
    finish_preview();
    let _ = pick::request_preview(file, out, 2750, config);
    assert(out == data && pick::preview_timeout() < 0);
    let slot = pick::prepared_preview(file, out);
    assert(slot >= 0 && !pick::previews[slot].partial);
    var runtime: u8[>..] = [];
    if env("GOOSE_HELIX_RUNTIME", runtime) {
        runtime.append("/grammars/rust.tsg");
        if file_exists(runtime) {
            let entry .= pick::previews[slot];
            assert(entry.syntax.parsed && entry.mark_end > entry.end);
            var f = tui::Frame {};
            tui::begin_frame(f, 50, 12, "default");
            let start = hx::line_pos(out, 2750);
            assert(tui::preview_styles(f, slot, start, start+20, config.view));
            assert(f.syntax_spans.len > 0);
        }
    }
    // A language switch overrides the global setting in either direction.
    // It changes both the cached spans and a pending worker request.
    var profiles = syntax::Profiles {};
    let rust = syntax::profile_index(profiles, "rust");
    profiles.rows[rust].rainbow_brackets = 0;
    syntax::install_profiles(profiles);
    let _ = pick::request_preview(file, out, 2750, config);
    assert(out == pick::LOADING_PREVIEW && !pick::preview_job.request.rainbow);
    config.view.rainbow_brackets = false;
    profiles.rows[rust].rainbow_brackets = 1;
    syntax::install_profiles(profiles);
    let _ = pick::request_preview(file, out, 2750, config);
    assert(out == pick::LOADING_PREVIEW && pick::preview_job.request.rainbow);
    var opts = config.view;
    tui::disk_preview_options(opts, file, data);
    assert(opts.rainbow_brackets);
    let defaults = syntax::Profiles {};
    syntax::install_profiles(defaults);
    // A small file shows its text before its colors.
    assert(write_file_atomic(file, "updated\n"));
    assert(pick::request_preview(file, out, -1, config) == pick::PREVIEW_FILE);
    assert(out == "updated\n" && pick::preview_timeout() > 0);
    assert(pick::request_preview(other, out, -1, config) == pick::PREVIEW_FILE);
    assert(out == "second file" && pick::preview_timeout() < 0);
    assert(pick::request_preview(file, out, -1, config) == pick::PREVIEW_FILE);
    finish_preview();
    let _ = pick::request_preview(file, out, -1, config);
    assert(out == "updated\n");
    let _ = pick::request_preview(other, out, -1, config);
    pick::cancel_preview();
    assert(!pick::preview_tick() && pick::preview_timeout() == -1);
    assert(pick::active_preview == -1 && pick::preview_job.child == 0);
}

fn render_preview() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    let area = tui::rect(0, 0, 50, 12);
    let opts = tui::Options {};
    let sample = "fn alpha() {\n    let x = 1;\n    x + 1\n}\n";
    tui::begin_frame(f, 50, 12, "default");
    // All annotations on the document underneath the popup must stay local
    // to that document. The preview has its own syntax and target row.
    tui::highlight_style(f, 0, 2, tui::Style { bg: 0x123456, .. });
    tui::inlay(f, 0, "hidden");
    tui::breakpoint(f, 0, true, true);
    tui::render_preview(f, area, "a.rs", sample, 1, opts);
    let revision = f.preview_revision;
    assert(revision > 0);
    tui::snapshot(f, area, out);
    assert(find(out, "fn alpha()") >= 0 && find(out, "hidden") < 0);
    let keyword = tui::cell_at(f, 2, 1);
    assert(keyword.source == 0 && keyword.style != f.base && keyword.style.bg != 0x123456);
    assert(tui::cell_at(f, 40, 2).style.bg != f.base.bg);
    assert(tui::source_byte(f, 2, 3) == find(sample, "    x"));
    for i in 2 {
        tui::begin_frame(f, 50, 12, "default");
        tui::render_preview(f, area, "a.rs", if i == 0 { sample } else { "fn b() {}" }, -1, opts);
        assert((f.preview_revision == revision) == (i == 0));
    }
    // A named document explicitly switched to plain text must not
    // rediscover Rust from the path or reuse its cached highlights.
    for id in [syntax::language_id("rust"), -1, syntax::language_id("rust")] {
        let open = tui::Options { language: id, revision: 30991, .. };
        tui::begin_frame(f, 50, 12, "default");
        tui::render_preview(f, area, "a.rs", sample, 1, open);
        assert((tui::cell_at(f, 2, 1).style.fg != f.base.fg) == (id >= 0));
    }
    out.clear();
    tui::begin_frame(f, 50, 12, "default");
    tui::render_preview(f, area, "src", "bin/\nmain.rs\n", pick::PREVIEW_DIRECTORY, opts);
    assert(tui::cell_at(f, 2, 1).style == tui::themed(f, "ui.text.directory"));
    assert(tui::cell_at(f, 2, 2).style == f.base);
    tui::render_preview(f, area, "binary", "<Binary file>", pick::PREVIEW_PLACEHOLDER, opts);
    tui::snapshot(f, area, out);
    assert(find(out, "<Binary file>") >= 0 && find(out, "main.rs") < 0);
    assert(tui::cell_at(f, 18, 6).style == f.base);
    out.clear();
    tui::snapshot(f, tui::rect(17, 6, 2, 1), out);
    assert(out == " <");
    out.clear();
    tui::render_preview(f, area, "a.rs", sample, 40, opts);
    tui::snapshot(f, area, out);
    assert(find(out, "<Invalid file location>") >= 0);
    // The buffer picker can target the empty line after a trailing LF.
    // The neighboring rows and the target's full-width highlight remain.
    tui::render_preview(f, area, "a.rs", sample, 4, opts);
    assert(tui::source_byte(f, 2, 4) == find(sample, "}"));
    assert(tui::source_byte(f, 2, 5) == sample.len);
    assert(tui::cell_at(f, 40, 5).style.bg != f.base.bg);
    tui::render_preview(f, area, "a.rs", "one\r\n", 1, opts);
    assert(tui::source_byte(f, 2, 2) == 5 && tui::cell_at(f, 40, 2).style.bg != f.base.bg);
    tui::render_preview(f, area, "a.rs", "", 0, opts);
    assert(tui::source_byte(f, 2, 1) == 0 && tui::cell_at(f, 40, 1).style.bg != f.base.bg);
    var long: u8[>..] = [];
    long.resize(1048577, 'A');
    tui::render_preview(f, area, "long.txt", long, -1, opts);
    assert(tui::source_byte(f, 47, 1) == 45);
    // Ink enables soft wrapping in languages.toml, independently of
    // the editor-wide setting used by the plain-text preview above.
    tui::render_preview(f, area, "story.ink", long[..120], -1, opts);
    assert(tui::source_byte(f, 4, 2) == 46);
}

fn page_offsets() {
    for text in ["a\nb\nc\nx", "a\nb\nc\nx\n", "\r\nb\nc\nx", "this\n🇺🇸\rhidden\nprefix\nx", "c\n\nx\nabc"] {
        for from in 4 {
            let previous = hx::nth_newline(text, from);
            for row in 4 {
                let byte = line::row_start(text, row, 4, from, previous);
                assert(byte == hx::nth_newline(text, row));
                assert(line::nth(text, row, row, byte) == line::nth(text, row));
            }
        }
    }
    var labels: u8[>..] = [];
    for i in 10000 { format(labels, "entry-", i, "\n"); }
    var previous = -1;
    var offset = -1;
    for row in [0, 5, 50, 51, 9876, 9875, 9999, 5001, 5000, 11, 0, 9999] {
        offset = line::row_start(labels, row, 10000, previous, offset);
        previous = row;
        assert(offset == hx::nth_newline(labels, row));
    }
}

fn render_page() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    var list: u8[>..] = [];
    for i in 5000 { format(list, "src/a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q/r/猫", i, ".rs\n"); }
    tui::begin_frame(f, 88, 16, "default");
    tui::picker(f, pick::Table.Files, "猫rs !test", list, 4999, 5400, -1, "fn example() {}", "猫4999.rs", -1, tui::Options {}, 5000);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "5000/5400") >= 0 && find(out, " > …") >= 0 && find(out, "猫4999.rs") >= 0);
    let y = f.list_area.y + 4999 - f.list_offset;
    assert(tui::item_at(f, 4, y) == 4999 && tui::item_at(f, 48, y) == -1);
    let edge = tui::right(f.list_area);
    assert((tui::cell_at(f, edge-1, y).style.add & tui::BOLD) != 0);
    assert((tui::cell_at(f, edge-2, y).style.add & tui::BOLD) != 0);
    assert((tui::cell_at(f, edge-9, y).style.add & tui::BOLD) != 0);
    assert(tui::cell_at(f, edge-8, y).width == 0);
}

fn disk_themes() {
    var dirs: tui::ThemeDirectory[>..] = [];
    assert(path::mkdir_all("build/tui_theme/override"));
    assert(path::mkdir_all("build/tui_theme/base"));
    tui::theme_directory(dirs, "build/tui_theme", "/override");
    tui::theme_directory(dirs, "build/tui_theme", "/base");
    assert(dirs.len == 2);
    assert(write_file_atomic("build/tui_theme/base/custom.toml",
        "inherits = 'default'\nkeyword = 'accent'\n[palette]\naccent = '#ff0000'"));
    assert(write_file_atomic("build/tui_theme/override/custom.toml",
        "inherits = 'custom'\n[palette]\naccent = '#ff00ff'"));
    assert(write_file_atomic("build/tui_theme/override/another.toml",
        "inherits = 'custom'\n'ui.menu'.fg = 'accent'\n'ui.menu'.bg = '#112233'"));
    var theme = tui::Theme {};
    var warnings: u8[>..] = [];
    var err: u8[>..] = [];
    assert(tui::resolve_theme(theme, "another", "", false, dirs, warnings, err));
    assert(tui::get_style(theme, "ui.text").fg == 0xa4a0e8);
    assert(tui::get_style(theme, "keyword").fg == 0xff00ff);
    assert(tui::get_style(theme, "ui.menu").fg == 0xff00ff);
    assert(tui::get_style(theme, "ui.menu").bg == 0x112233);
    assert(write_file_atomic("build/tui_theme/override/bad.toml", "inherits='cycle'"));
    assert(write_file_atomic("build/tui_theme/override/cycle.toml", "inherits='bad'"));
    assert(!tui::resolve_theme(theme, "bad", "", false, dirs, warnings, err));
    assert(!tui::resolve_theme(theme, "inline", "inherits='../file'", true, dirs, warnings, err));
    assert(theme.name == "another");
}

fn preview_files() {
    assert(pick::is_binary("%PDF-1.6") && pick::is_binary("\x89PNG"));
    assert(pick::is_binary("ab\0cd"));
    var data: u8[>..] = [];
    data.resize(1024, 'A');
    data.push(0);
    assert(!pick::is_binary(data));
    let dir = "build/tui_preview_cache";
    assert(path::mkdir_all(dir));
    let file = "build/tui_preview_cache/source";
    for sample in ["\xef\xbb\xbfabc", "\xff\xfea\0b\0c\0", "\xfe\xff\0a\0b\0c"] {
        assert(write_file_atomic(file, sample));
        assert(pick::load_preview(file, data) == pick::PREVIEW_FILE && data == "abc");
    }
    // Helix does not know the UTF-32 marks. One reads as UTF-16, the other as Windows-1252.
    assert(write_file_atomic(file, "\xff\xfe\0\0a\0\0\0b\0\0\0"));
    assert(pick::load_preview(file, data) == pick::PREVIEW_FILE && data == "\0a\0b\0");
    assert(write_file_atomic(file, "\0\0\xfe\xff\0\0\0a"));
    assert(pick::load_preview(file, data) == pick::PREVIEW_FILE && data == "\0\0þÿ\0\0\0a");
    assert(write_file_atomic(file, "changed"));
    assert(pick::load_preview(file, data) == pick::PREVIEW_FILE && data == "changed");
    var name: u8[>..] = [];
    for i in pick::MAX_CACHED_PREVIEWS+1 {
        name.clear();
        format(name, dir, "/file-", i);
        assert(write_file_atomic(name, "replacement"));
        assert(pick::load_preview(name, data) == pick::PREVIEW_FILE && data == "replacement");
    }
    assert(pick::previews.len == pick::MAX_CACHED_PREVIEWS);
    assert(pick::preview_total == pick::MAX_CACHED_PREVIEWS*"replacement".len);
    for &entry in pick::previews {
        assert(entry.path != file && entry.path != "build/tui_preview_cache/file-0");
    }
    assert(delete_file(name));
    assert(pick::load_preview(name, data) == pick::PREVIEW_PLACEHOLDER && data == "<File not found>");
}

fn query_case(input: const u8[:], contents: const u8[:], path: const u8[:], active: bool) {
    var value: u8[>..] = [];
    var files: u8[>..] = [];
    assert(pick::global_query(input, value, files) == active);
    assert(value == contents && files == path);
}

fn search_fields() {
    query_case("hello world", "hello world", "", false);
    query_case("hello %path src %content world", "hello world", "src", false);
    query_case("%c hello %p foo %pa src", "hello", "foo src", true);
    query_case("%unknown hello", "hello", "", false);
    query_case("hello %unknown", "hello", "", false);
    query_case("\\bfoo\\b \\%path", "\\bfoo\\b %path", "", false);
    query_case("hello  %path  one  ", "hello ", " one ", true);
    query_case("%path 散歩/空", "", "散歩/空", true);
    query_case("abc %", "abc", "", false);
    var value: u8[>..] = [];
    var files: u8[>..] = [];
    let input = "hello %path foo %contents bar";
    for i in input.len+1 {
        let active = pick::global_query(input, value, files, i);
        assert(active == (i > find(input, "%path") && i <= find(input, "%contents")));
    }
}

fn multi_line_preview() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    let theme = "inherits = 'default'\n'ui.picker.header' = { bg = '#110011' }\n'ui.picker.header.column.active' = '#123456'\n'ui.picker.header.column' = '#654321'\n'ui.text.directory' = '#099099'\n'constant.numeric.integer' = '#bbbb00'\npunctuation='#001122'";
    assert(tui::load_theme_source(f.theme, "test", theme));
    let query = "hello %pa mai";
    let paths = "src/main.rs:2\nsrc/main.rs:12";
    let contents = "one\ntwo\nthree\nfour\nfive\nsix\n";
    for cursor in [0, query.len] {
        tui::begin_frame(f, 96, 16, "test");
        tui::picker(f, pick::Table.Search, query, paths, 0, 15, cursor, contents, "src/main.rs", 1, tui::Options {},
                    2, true, "mai", 3, true);
        out.clear();
        tui::snapshot(f, f.bounds, out);
        assert(find(out, "(running) 2/15") >= 0);
        assert(find(out, " > src/main.rs:2") >= 0 && find(out, "path") >= 0);
        assert(tui::picker_page(tui::overlaid(f.bounds), pick::Table.Search) == f.list_area.height);
        assert(tui::item_at(f, 4, 3) < 0 && tui::item_at(f, 4, 4) == 0);
        assert(tui::cell_at(f, 1, 3).style.bg == 0x110011);
        assert(tui::cell_at(f, 4, 3).style.fg == (if cursor > 0 { 0x123456 } else { 0x654321 }));
        assert(tui::cell_at(f, 4, 5).style.fg == 0x099099);
        assert((tui::cell_at(f, 8, 4).style.add & tui::BOLD) != 0);
        assert(tui::cell_at(f, 15, 5).style.fg == 0x001122);
        assert(tui::cell_at(f, 16, 5).style.fg == 0xbbbb00);
        for y in 1..7 { assert((tui::cell_at(f, 90, y).style.bg != f.base.bg) == (y >= 2 && y <= 4)); }
    }
    tui::begin_frame(f, 96, 16, "test");
    tui::picker(f, pick::Table.Search, "", "", 0, 0, 0, "", "", -1, tui::Options {}, 0, false, "", -1, true);
    assert(f.list_area.width == 46 && tui::item_at(f, 4, 4) < 0);
    tui::begin_frame(f, 70, 16, "test");
    tui::picker(f, pick::Table.Search, query, paths, 0, 15, -1, contents, "src/main.rs", 1, tui::Options {},
                2, false, "mai", 3, true);
    assert(f.list_area.width == 68);
}

fn theme_tables() {
    var t = tui::Theme {};
    let src = "inherits = 'default'\nkeyword = 'accent'\n[\"ui.text\"]\nfg = 'accent'\nbg = '#121212'\n[\"diagnostic.error\".underline]\nstyle = 'dotted'\ncolor = 'accent'\n[palette]\naccent = '#abcdef'\n";
    assert(tui::load_theme_source(t, "table", src));
    let style = tui::get_style(t, "ui.text");
    assert(style.fg == 0xabcdef && style.bg == 0x121212);
    assert(tui::get_style(t, "keyword").fg == 0xabcdef);
    let diagnostic = tui::get_style(t, "diagnostic.error");
    assert(diagnostic.underline == 4 && diagnostic.underline_color == 0xabcdef);
    assert(tui::load_theme_source(t, "inline", "palette={foo='#123456'}\nkeyword='foo'\n"));
    assert(tui::get_style(t, "keyword").fg == 0x123456);
    assert(tui::load_theme_source(t, "dotted", "palette.foo='#654321'\nkeyword='foo'\n"));
    assert(tui::get_style(t, "keyword").fg == 0x654321);
    for broken in ["missing equals", "key = {", "keyword='bad", "inherits=123", "inherits=''", "a='blue'\na='green'"] {
        assert(!tui::load_theme_source(t, "broken", broken) && t.name == "dotted");
    }
}

fn filter_tables() {
    var candidates: i64[>..] = [];
    var filtered: u8[>..] = [];
    let buffers = "1\t*\tsrc/main.rs\n12\t+\tsrc/máš.rs\n3\t\tlib/main.rs";
    let jumps = "3\tlib/main.rs:22\t\tlet version = 22;\n1\tsrc/main.rs:42\t (*)\tsearch(cat)";
    pick::filter_columns(pick::Table.Buffers, buffers, "", candidates, filtered);
    assert(filtered == buffers && candidates.len == 3);
    pick::filter_columns(pick::Table.Buffers, buffers, "^src %flags +", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 1 && filtered == "12\t+\tsrc/máš.rs");
    pick::filter_columns(pick::Table.Buffers, buffers, "%i ^3 %p main", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 2);
    pick::filter_columns(pick::Table.Buffers, buffers, "%i 9", candidates, filtered);
    assert(candidates.len == 0 && filtered.len == 0);
    pick::filter_columns(pick::Table.Jumps, jumps, "main %c cat %f *", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 1);
    pick::filter_columns(pick::Table.Jumps, jumps, "%c version %id 3", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 0);
    let symbols = "method\tshow_item\tMenu\tsrc/view.rs\nfunction\tshow\t\tsrc/util.rs";
    let diagnostics = "ERROR\trc\tE112\tsrc/menu.rs\tMissing item\nWARN\tra\tW012\tsrc/main.rs\tUnused item";
    pick::filter_columns(pick::Table.Symbols, "method\tshow_item\tMenu\nfunction\tshow\t", "show %co Menu", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 0);
    pick::filter_columns(pick::Table.WorkspaceSymbols, symbols, "remote %kind fn %path util", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 1);
    pick::filter_columns(pick::Table.SyntaxSymbols, "method\tshow_item\nfunction\tshow", "item", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 0);
    pick::filter_columns(pick::Table.SyntaxWorkspaceSymbols, "method\tshow_item\tmenu.rs", "^sh.* %p menu", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 0);
    pick::filter_columns(pick::Table.Diagnostics, "ERROR\trc\tE112\tMissing item", "missing %sev err %co 11", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 0);
    pick::filter_columns(pick::Table.WorkspaceDiagnostics, diagnostics, "item %s ra %sev WARN %p main %co 012", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 1);
    var f = tui::Frame {};
    var out: u8[>..] = [];
    pick::service_query(pick::Table.WorkspaceSymbols, "hidden %p src %name lookup %k fn", out);
    assert(out == "hidden lookup");
    out.clear();
    tui::begin_frame(f, 96, 16, "default");
    tui::picker(f, pick::Table.WorkspaceDiagnostics, "%co W", diagnostics, 0);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "severity source code path") >= 0);
    assert(find(out, " > ERROR") >= 0 && find(out, "Missing item") >= 0);
    assert(tui::cell_at(f, 5, 5).style.fg == tui::themed(f, "warning").fg);
    let messages = "ERROR\trc\tE112\tMissing item\rTry a longer name\nWARN\tra\tW012\tUnused item";
    pick::filter_columns(pick::Table.Diagnostics, messages, "longer", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 0);
    out.clear();
    tui::begin_frame(f, 96, 16, "default");
    tui::picker(f, pick::Table.Diagnostics, "longer", filtered, 0);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "Missing item") >= 0 && find(out, "Try a longer name") < 0);
    // Equal-score rows break ties by total grapheme count, including
    // hidden diagnostic continuations and columns without a query.
    let ties = "WARN\tabc\tX\tmessage\rmore\nWARN\t🇺🇸\tX\tmessage\rmore\nWARN\txx\tX\tmessage\rmore";
    pick::filter_columns(pick::Table.Diagnostics, ties, "more %sev W", candidates, filtered);
    assert(candidates.len == 3 && candidates[0] == 1 && candidates[1] == 2 && candidates[2] == 0);
    out.clear();
    tui::begin_frame(f, 96, 16, "default");
    tui::picker(f, pick::Table.Buffers, "%flags +", buffers, 1);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "id flags path") >= 0);
    assert(find(out, " > 12 +     src/máš.rs") >= 0);
    assert((tui::cell_at(f, 7, 5).style.add & tui::BOLD) != 0);
    out.clear();
    tui::begin_frame(f, 96, 16, "default");
    tui::picker(f, pick::Table.Jumps, "%c search", jumps, 1);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "id path") >= 0 && find(out, "flags contents") >= 0);
    assert(find(out, "src/main.rs:42") >= 0 && find(out, "search(cat)") >= 0);
    let threads = "Main\tpaused\nWorker\trunning";
    pick::filter_columns(pick::Table.Threads, threads, "Wor %st run", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 1);
    out.clear();
    tui::begin_frame(f, 96, 16, "default");
    tui::picker(f, pick::Table.Threads, "%st run", threads, 1);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "name   state") >= 0 && find(out, " > Worker running") >= 0);
    let with_header = f.list_area;
    for table, i in [pick::Table.Templates, pick::Table.Frames, pick::Table.WorkspaceCommands, pick::Table.Locations] {
        let labels = ["%template rust", "%frame rust", "%command rust", "%location rust"];
        pick::filter_columns(table, "rust\nother", labels[i], candidates, filtered);
        assert(candidates.len == 1 && candidates[0] == 0);
        out.clear();
        tui::begin_frame(f, 96, 16, "default");
        tui::picker(f, table, labels[i], filtered, 0);
        tui::snapshot(f, f.bounds, out);
        assert(find(out, " > rust") >= 0);
        assert(f.list_area.y+1 == with_header.y);
    }
    for width in 1..36 {
        tui::begin_frame(f, width, 10, "default");
        tui::picker(f, pick::Table.Jumps, "%c search", jumps, 1);
        tui::picker(f, pick::Table.WorkspaceDiagnostics, "%source test", diagnostics, 1);
    }
}

fn large_previews() {
    var text: u8[>..] = [];
    var out: u8[>..] = [];
    text.resize(pick::PREVIEW_PREFIX-1, 'a');
    text.append("🚦\nlast\n");
    let file = "build/tui_preview_cache/prefix";
    assert(write_file_atomic(file, text));
    assert(pick::load_preview(file, out, -1) == pick::PREVIEW_FILE);
    assert(out.len == pick::PREVIEW_PREFIX-1 && out == text[..out.len]);
    assert(pick::load_preview(file, out, 1) == pick::PREVIEW_FILE && out == text);
    pick::copy_preview(text, out, -1);
    assert(out.len == pick::PREVIEW_PREFIX-1 && out == text[..out.len]);
    pick::copy_preview(text, out, 0);
    assert(out == text);
    text.clear();
    text.append("\xff\xfe");
    for _ in pick::PREVIEW_PREFIX/2-2 { text.append("x\0"); }
    text.append("\x3d\xd8\xa6\xde\n\0");
    assert(write_file_atomic(file, text));
    assert(pick::load_preview(file, out, -1) == pick::PREVIEW_FILE && out.len == pick::PREVIEW_PREFIX/2-2);
    assert(pick::load_preview(file, out, 0) == pick::PREVIEW_FILE && ends_with(out, "🚦\n"));
    text.clear();
    for _ in 30000 { text.append("fn plus_one(x: i32) -> i32 { x + 1 }\n"); }
    let start = text.len;
    text.append("fn target() { /* selected */ }\n\n");
    var f = tui::Frame {};
    let opts = tui::Options {};
    tui::begin_frame(f, 50, 12, "default");
    tui::render_preview(f, f.bounds, "large.rs", text, 30000, opts);
    assert(tui::source_byte(f, 2, 6) == start && tui::cell_at(f, 2, 6).style.fg != f.base.fg);
    assert(tui::cell_at(f, 40, 6).style.bg != f.base.bg);
    assert(tui::cell_at(f, 40, 7).style.bg == f.base.bg);

    // Open documents have a stable series of revision IDs. Jumping among
    // nearby matches should preserve the original source bytes both with
    // the active line index and in a borrowed inactive document.
    let active = tui::Options { language: syntax::language_id("rust"), revision: 31002, .. };
    for indexed in [false, true] {
        if indexed { hx::index_lines(text, active.revision); }
        for row in [30000, 29996, 29999, 1, 29800] {
            tui::begin_frame(f, 50, 12, "default");
            tui::render_preview(f, f.bounds, "large.rs", text, row, active);
            assert(tui::source_byte(f, 2, 1+min(5, row)) == hx::line_pos(text, row));
            assert(f.preview_lines.revision == active.revision && f.preview_source.len == 0);
        }
    }

    if ts::available("rust") {
        // The entire middle of this file is a block comment. A small
        // fallback window cannot know that. Reuse the document's tree.
        text.clear();
        text.append("/*\n");
        for i in 30000 { text.append("fn plus_one(x: i32) -> i32 { x + 1 }\n"); }
        text.append("*/\n");
        var current = active;
        current.revision += 1;
        let at = hx::line_pos(text, 27000);
        var marks: ts::Mark[>..] = [];
        assert(ts::highlights("rust", text, at, at+30, current.revision, 0, marks));
        assert(marks.len > 0 && starts_with(marks[0].name, "comment"));
        tui::begin_frame(f, 50, 12, "default");
        tui::render_preview(f, f.bounds, "large.rs", text, 27000, current);
        assert(tui::source_byte(f, 2, 6) == at);
        assert(tui::cell_at(f, 2, 6).style.fg == tui::themed(f, marks[0].name).fg);
        ts::shutdown();
    }
}

// picker/row_cache.rs::changed_patterns_keep_formatting_but_refresh_highlights
fn cached_rows() {
    var cache = tui::RowCache {};
    var matcher = fuzzy::Matcher {};
    var hits: i64[>..] = [];
    let item = "src/界/file.rs";
    tui::prepare_rows(cache, pick::Table.Files, "src", true, 1);
    let slot, width = tui::measure_item(cache, 0, 0, item);
    assert(width == 14 && slot == 0);
    fuzzy::parse(matcher, "src", true);
    tui::row_matches(cache, slot, matcher, item, hits);
    assert(hits == [0, 1, 2] && cache.hits == 0);
    tui::row_matches(cache, slot, matcher, item, hits);
    assert(hits == [0, 1, 2] && cache.hits == 1);
    let last = cache.generation;
    tui::prepare_rows(cache, pick::Table.Files, "file", true, 1);
    assert(cache.entries.len == 1 && cache.entries[0].width == width && last != cache.generation);
    fuzzy::parse(matcher, "file", true);
    tui::row_matches(cache, slot, matcher, item, hits);
    assert(hits == [8, 9, 10, 11] && cache.hits == 1);
    let updated, w = tui::measure_item(cache, 0, 0, "file.rs");
    assert(updated == slot && w == 7);
    tui::row_matches(cache, slot, matcher, "file.rs", hits);
    assert(hits == [0, 1, 2, 3] && cache.hits == 1);
    tui::prepare_rows(cache, pick::Table.Files, "file", false, 1);
    assert(cache.entries.len == 0);
    // Entries 0 and 512 collide in the fast lookup. Refresh 0 just
    // before inserting 512. The next access to 0 must recover its hit.
    for k in 512 { let _, _ = tui::measure_item(cache, k, 0, item); }
    let old, _ = tui::measure_item(cache, 0, 0, item);
    tui::row_matches(cache, old, matcher, item, hits);
    let alternate, _ = tui::measure_item(cache, 512, 0, "file.rs");
    assert(alternate != old && cache.entries.len == 512);
    let again, _ = tui::measure_item(cache, 0, 0, item);
    tui::row_matches(cache, again, matcher, item, hits);
    assert(again == old && hits == [8, 9, 10, 11] && cache.hits == 2);
    for &entry in cache.entries { assert(entry.item != 1); }
    var large: u8[>..] = [];
    large.resize(4200, 'x');
    let missing, long = tui::measure_item(cache, 0, 0, large);
    assert(missing == -1 && long == large.len);
    tui::prepare_rows(cache, pick::Table.Files, large, true, 1);
    assert(!cache.enabled);
    tui::prepare_rows(cache, pick::Table.Buffers, "file", true, 200, 3);
    assert(!cache.enabled);
    tui::prepare_rows(cache, pick::Table.Buffers, "file", true, 40, 3);
    assert(cache.enabled && cache.entries.len == 0);

    // Updating the source, pattern, selection or theme while paging
    // through results must give exactly the same cells as a fresh draw.
    var cached = tui::Frame {};
    var fresh = tui::Frame {};
    var items: u8[>..] = [];
    for step in 22 {
        items.clear();
        let table = if step < 12 { pick::Table.Files } else { pick::Table.Buffers };
        let query = if step%6 < 3 { "file" } else { "src" };
        let theme = if step >= 10 { "gruvbox" } else { "default" };
        let cursor = (step/2)%3*20+step%2;
        for i in 80 {
            if table == pick::Table.Buffers { format(items, i, "\t+\t"); }
            if i%2 == 0 { format(items, "src/🙂/é/file", i, ".rs\n"); }
            else { format(items, "test/file/long/src/name", i+step%3, ".rs\n"); }
        }
        tui::begin_frame(cached, 49, 20, theme);
        tui::begin_frame(fresh, 49, 20, theme);
        fresh.picker_rows.entries.clear();
        tui::picker(cached, table, query, items, cursor);
        tui::picker(fresh, table, query, items, cursor);
        assert(cached.cells == fresh.cells && cached.glyphs == fresh.glyphs);
        assert(cached.list_area == fresh.list_area && cached.cursor == fresh.cursor);
    }
    assert(cached.picker_rows.hits > 0 && fresh.picker_rows.hits == 0);
    tui::begin_frame(cached, 80, 30, "default");
    assert(cached.picker_rows.entries.len == 0);
}

fn command_palette() {
    var config = editor::Config {};
    var choices: u8[>..] = [];
    var candidates: i64[>..] = [];
    var filtered: u8[>..] = [];
    pick::command_rows(editor::Mode.Normal, config, choices);
    pick::filter_columns(pick::Table.Palette, choices, "", candidates, filtered);
    assert(candidates.len == keys::COMMANDS.len+keys::TYPABLE.len && choices == filtered);
    assert(find(choices, "move_char_left\th <left>\tMove left\n") >= 0);
    assert(find(choices, "command_palette\t<space>?\tOpen command palette\n") >= 0);
    assert(find(choices, "align_view_center\tzz zc Zz Zc\t") >= 0);
    assert(find(choices, ":hsplit\t<C-w><C-s> <C-w>s <space>w<C-s> <space>ws\t") >= 0);
    assert(find(choices, "indent\t<gt>\t") >= 0);
    pick::filter_columns(pick::Table.Palette, choices, "%b <space>? %d palette", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == keys::static_id("command_palette"));
    pick::command_rows(editor::Mode.Select, config, choices);
    assert(find(choices, "move_char_left\t\tMove left\n") >= 0);
    assert(find(choices, "extend_char_left\th <left>\tExtend left\n") >= 0);
    assert(keys::bind(config, editor::Mode.Normal, "", "h", "no_op"));
    assert(keys::bind(config, editor::Mode.Normal, "", "left", "move_line_down\0move_char_left"));
    assert(keys::bind(config, editor::Mode.Normal, "", "C-w", ":w"));
    assert(keys::bind(config, editor::Mode.Normal, "", "F5", "@abc"));
    assert(keys::bind(config, editor::Mode.Normal, "", "F6", ":w /tmp/example"));
    assert(keys::bind(config, editor::Mode.Normal, "", "F7", "move_line_up"));
    assert(keys::bind(config, editor::Mode.Normal, "space", "q", "move_line_up"));
    pick::command_rows(editor::Mode.Normal, config, choices);
    assert(find(choices, "move_char_left\t\tMove left\n") >= 0);
    assert(find(choices, "<F5>") < 0 && find(choices, "<C-w>s") < 0);
    assert(find(choices, "move_line_up\tgk <space>q <F7>\t") >= 0);
    assert(find(choices, ":write\t<C-w> <F6>\tWrite changes") >= 0);
    pick::filter_columns(pick::Table.Palette, choices, "^:write$ %bindings F6", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == keys::COMMANDS.len+keys::typed("write"));
    let changes = "modified\t\tsrc/main.rs\n\tuntracked\tlib.rs\nrenamed\tmodified\told -> new";
    pick::filter_columns(pick::Table.ChangedFiles, changes, "new %st ren %un mod", candidates, filtered);
    assert(candidates.len == 1 && candidates[0] == 2);
    var f = tui::Frame {};
    var out: u8[>..] = [];
    tui::begin_frame(f, 90, 16, "default");
    tui::picker(f, pick::Table.ChangedFiles, "", changes, 2);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "staged   unstaged  path") >= 0 && find(out, "old -> new") >= 0);
    assert(tui::cell_at(f, 4, 4).style == tui::themed(f, "diff.delta"));
    assert(tui::cell_at(f, 13, 5).style == tui::themed(f, "diff.plus"));
}

fn preview_directories() {
    var out: u8[>..] = [];
    var cfg = editor::Config {};
    let dir = "build/tui_preview_cache/explorer";
    assert(path::mkdir_all("build/tui_preview_cache/explorer/z/deeper"));
    assert(write_file_atomic("build/tui_preview_cache/explorer/.dot", "hidden"));
    assert(write_file_atomic("build/tui_preview_cache/explorer/a", "visible"));
    assert(pick::load_preview(dir, out, -1, cfg) == pick::PREVIEW_DIRECTORY);
    assert(out == "../\nz/deeper/\n.dot\na");
    cfg.explorer.flatten = false;
    cfg.explorer.hidden = true;
    assert(pick::load_preview(dir, out, -1, cfg) == pick::PREVIEW_DIRECTORY);
    assert(out == "../\nz/\na");
    assert(pick::load_preview("build/tui_preview_cache/explorer/z/../", out, -1, cfg) == pick::PREVIEW_DIRECTORY);
    assert(out == "../\nz/\na");
    var listing: u8[>..] = [];
    listing.append("../");
    for i in pick::MAX_DIRECTORY_PREVIEW_ROWS-1 { format(listing, "\n", i); }
    out.clear();
    pick::directory_rows(listing, out);
    assert(out == listing);
    listing.append("\nextra");
    out.clear();
    pick::directory_rows(listing, out);
    assert(ends_with(out, pick::TRUNCATED_DIRECTORY_PREVIEW) && find(out, "254") < 0);
    var query: u8[>..] = [];
    pick::file_query("src %p mod %path test", query);
    assert(query == "src mod test");
    pick::file_query("\\%done", query);
    assert(query == "%done");
    pick::file_query("x  ", query);
    assert(query == "x ");
    pick::file_query("%pat", query);
    assert(query.len == 0);
}
