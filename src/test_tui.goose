import os;
import stdx.bundle;
import core.syntax;
import loader.walk;
import tui.queries;
import tui.layout;
import tui.widgets.table;
import tui.widgets.borders;
import tui.widgets.paragraph;
import term.application.event_batch;
import term.ui.editor;
import term.ui.completion_preview;
import term.ui.bufferline;
import term.ui.select;
import term.ui.info;
import term.ui.lsp.hover;
import term.ui.lsp.signature_help;
import term.ui.formatter;
import term.ui.statusline;
import term.ui.prompt;
import core.transaction;
import core.syntax.layers;
import core.syntax.languages;
import core.syntax.transport;
import tui.terminal;
import tui.backend.protocol;
import tui.backend.termina;
import tui.text;
import view.theme;
import view.input;
import view.jump;
import view.tree;
import view.graphics;
import view.document;
import view.wrap_indicator;

fn test_geometry() {
    let a = tui::rect(0, 0, 3, 5);
    let b = tui::rect(1, 2, 4, 6);
    assert(tui::intersection(a, b) == tui::rect(1, 2, 2, 3));
    assert(tui::union(a, b) == tui::rect(0, 0, 5, 8));
    assert(tui::intersects(a, b));
    assert(tui::area(tui::clip_left(a, 9)) == 0);
    assert(tui::clip_top(a, 9).y == 5);
    assert(tui::inner(a, tui::Margin { horizontal: 2, .. }) == tui::Rect {});
    assert(tui::from_hex("#012") == 0x001122);
    assert(tui::from_hex("#c0ffEE") == 0xc0ffee);
    assert(tui::from_hex("#abcg") == tui::INHERIT);
    assert(tui::from_hex("#abcdeg") == tui::INHERIT);
    let style = tui::patch(tui::Style { fg: 42, add: tui::BOLD | tui::ITALIC, .. },
        tui::Style { bg: 37, sub: tui::ITALIC, .. });
    assert(style.fg == 42 && style.bg == 37 && style.add == tui::BOLD);
}

fn main() {
    if arg_count() > 1 {
        var mode: u8[>..] = [];
        arg(1, mode);
        if mode == "themes" { dump_themes(); return; }
        if mode == "aliases" { dump_injection_aliases(); return; }
    }
    test_geometry();
    test_tree();
    test_view_positions();
    test_input();
    test_event_batch();
    test_themes();
    test_surface_styles();
    test_terminal();
    test_protocol();
    test_chrome();
    test_gutter_focus();
    test_prompt_window();
    test_help();
    test_selection_length();
    test_status_config();
    test_large_layout();
    test_large_indicator();
    test_language_rulers();
    test_language_text_width();
    test_formatter();
    test_guides_and_split_resize();
    test_horizontal_clipping();
    test_visual_offsets();
    test_document();
    test_random_layers();
    test_cursor_styles();
    test_selection_cursor_spans();
    test_widgets();
    test_picker();
    test_popup();
    test_lsp_popups();
    test_signature_layout();
    test_command_suggestions();
    test_bufferline();
    test_modal_select();
    test_completion_pages();
    test_menu_metrics();
    test_completion_preview();
    test_preview_revisions();
    test_queries();
    test_injection_aliases();
    test_highlighting();
    test_highlight_cache();
    test_render_cache();
    test_selection_window();
    test_cursor_column_walk();
    test_cursor_column_cache();
    test_long_lines();
    test_lexical_edits();
    test_markdown_syntax();
    test_example_pressure();
    test_markdown_layout();
    test_diagnostic_options();
    test_inline_hints();
    test_jump_labels();
    test_inline_diagnostics();
    test_diagnostic_tags();
    test_overlay_order();
    test_visible_overlays();
    test_diagnostic_panel();
    test_diagnostic_delay();
    test_split_diagnostic_delay();
    test_annotated_motion();
    test_annotated_splits();
    test_display_options();
    test_wrap_windows();
    test_wrapped_frame_limits();
    test_disjoint_views();
    print("TUI tests passed");
}

fn test_tree() {
    var t = tui::Tree {};
    tui::resize(t, tui::screen(180, 81));
    let l0 = tui::split(t, 11, true);
    let r0 = tui::split(t, 22, true);
    assert(t.nodes[l0].area == tui::rect(0, 0, 90, 80));
    assert(t.nodes[r0].area == tui::rect(91, 0, 89, 80));
    t.focus = l0;
    let l1 = tui::split(t, 33, false);
    t.focus = l0;
    let l2 = tui::split(t, 44, true);
    // Reproduce helix-view/src/tree.rs's directional navigation examples.
    // | L0 | L2 |    |
    // |    L1   | R0 |
    assert(tui::neighbor(t, tui::Direction.Left) == l0);
    assert(tui::neighbor(t, tui::Direction.Right) == r0);
    assert(tui::neighbor(t, tui::Direction.Down) == l1);
    assert(tui::neighbor(t, tui::Direction.Up) == l2);
    assert(tui::cycle(t, true) == l1);
    assert(tui::cycle(t, false) == l0);
    t.focus = r0;
    assert(tui::neighbor(t, tui::Direction.Left) == l2);
    assert(tui::cycle(t, true) == l0);
    t.focus = l0;
    assert(tui::cycle(t, false) == r0);
    tui::swap_views(t, l1);
    assert(t.focus == l0 && t.nodes[l0].doc == 11);
    assert(t.nodes[l1].vp.refresh == tui::ViewRefresh.Preserve);
    assert(tui::neighbor(t, tui::Direction.Up) == l1);
    assert(tui::neighbor(t, tui::Direction.Right) == r0);
    tui::swap_views(t, r0);
    assert(tui::neighbor(t, tui::Direction.Right) == l0);
    assert(tui::neighbor(t, tui::Direction.Down) == l0);
    assert(tui::view_at(t, 172, 20) == l0);
    t.focus = l2;
    tui::swap_views(t, l1);
    assert(tui::neighbor(t, tui::Direction.Right) == l1);
    tui::swap_views(t, l1);
    assert(tui::neighbor(t, tui::Direction.Left) == l1);
    tui::remove(t, l1);
    assert(t.nodes[r0].vp.refresh == tui::ViewRefresh.Ensure);
    tui::remove(t, l2);
    assert(t.count == 2 && t.nodes[r0].area == tui::rect(0, 0, 90, 80));
    tui::transpose(t);
    assert(t.nodes[r0].area == tui::rect(0, 0, 180, 40));
    assert(t.nodes[r0].vp.refresh == tui::ViewRefresh.Preserve);
    let keep = t.focus;
    tui::only(t);
    assert(t.count == 1 && t.focus == keep && t.nodes[keep].area == t.area);
    tui::remove(t, keep);
    assert(t.focus == 0 && t.count == 0);
    for i in 200 {
        let x = tui::split(t, i, true);
        tui::remove(t, x);
    }
    assert(t.nodes.len == 7);
}

fn check_key(input: const u8[:], expected: const u8[:]) {
    var key: u8[>..] = [];
    let n = tui::decode(input, true, key);
    if n != input.len || key != expected {
        print("Key mismatch: expected ", expected, ", got ", key, ", consumed ", n, " of ", input.len);
    }
    assert(n == input.len && key == expected);
}

fn edit_views(tree: tui::Tree&, views: editor::ViewState[:], edit: hx::Transaction&, revision: i64) {
    var text: u8[>..] = [];
    text.append(hx::live_text());
    let old = hx::Replaced { text };
    assert(hx::prepare(edit, text.len));
    editor::map_view_positions(tree, views, 2, old, edit, revision);
    hx::apply_text(hx::live, edit);
}

fn test_view_positions() {
    hx::load_text(hx::live, "a\nb\nc\nd\n", 1000);
    var tree = tui::Tree {};
    let left = tui::split(tree, 2, true);
    let active = tui::split(tree, 2, true);
    let hidden = tui::split(tree, 3, true);
    tree.focus = active;
    tree.nodes[left].vp.top = 3;
    tree.nodes[active].vp.top = 2;
    tree.nodes[hidden].vp.top = 18;
    var views = [
        editor::ViewState { view: left, doc: 2, vp: tree.nodes[left].vp, .. },
        editor::ViewState { view: hidden, doc: 2, vp: tui::Viewport { top: 1, .. }, .. },
    ];
    // Two changes in one undo/redo walk. Inserting a complete line at the
    // active view's first byte must leave that view before the insertion.
    var edit = hx::Transaction {};
    hx::change(edit, 0, 2, "");
    edit_views(tree, views, edit, 751);
    hx::reset(edit);
    hx::change(edit, 2, 2, "X\n");
    edit_views(tree, views, edit, 751);
    assert(hx::live_text() == "b\nX\nc\nd\n");
    editor::finish_view_positions(tree, views, 2, 752);
    assert(tree.nodes[active].vp.top == 1 && tree.nodes[left].vp.top == 3);
    assert(views[1].vp.top == 0 && tree.nodes[hidden].vp.top == 18);

    // A join can place the anchor in the middle of a logical line. Keep
    // that exact byte for subsequent soft-wrap changes and transactions.
    hx::reset(edit);
    hx::change(edit, 5, 6, "");
    edit_views(tree, views, edit, 752);
    assert(hx::live_text() == "b\nX\ncd\n");
    editor::finish_view_positions(tree, views, 2, 753);
    assert(tree.nodes[left].vp.top == 2 && tree.nodes[left].vp.anchor.byte == 5);
    assert(views[0].vp.anchor == tree.nodes[left].vp.anchor);
    hx::reset(edit);
    hx::change(edit, 4, 4, "\n");
    edit_views(tree, views, edit, 753);
    assert(hx::live_text() == "b\nX\n\ncd\n");
    editor::finish_view_positions(tree, views, 2, 754);
    assert(tree.nodes[left].vp.top == 3 && tree.nodes[left].vp.anchor.byte == 6);
}

fn test_input() {
    check_key(":", ":");
    check_key("\x17", "C-w");
    check_key("\x08", "C-h");
    check_key("\x1c", "C-4");
    check_key("\x1d", "C-5");
    check_key("\x1e", "C-6");
    check_key("\x1f", "C-7");
    check_key("\x1b\x1c", "A-C-4");
    check_key("\x7f", "backspace");
    check_key("\x1b", "esc");
    check_key("\x1b-", "A--");
    check_key("\x1bX", "A-X");
    check_key("\t", "tab");
    check_key("\r", "ret");
    check_key("\x1b[Z", "S-tab");
    check_key("\x1b[A", "up");
    check_key("\x1b[1;5D", "C-left");
    check_key("\x1b[5D", "C-left");
    check_key("\x1b[3B", "A-down");
    check_key("\x1b[1;4B", "A-S-down");
    check_key("\x1b[3;3~", "A-del");
    check_key("\x1b[24~", "F12");
    check_key("\x1b[28~", "F13");
    check_key("\x1b[31;5~", "C-F14");
    check_key("\x1b[34;2~", "S-F17");
    check_key("\x1b[[A", "F1");
    check_key("\x1b[[E", "F5");
    check_key("\x1b[1;5R", "");
    check_key("\x1bOP", "F1");
    check_key("\x1b[27u", "esc");
    // termina knows neither modifyOtherKeys nor the keypad in SS3, and an old
    // Alt-Up is an Escape followed by two keys.
    check_key("\x1b[27;5;105~", "");
    check_key("\x1bOM", "");
    check_key("\x1bOR", "F3");
    check_key("\x1b[E", "");
    check_key("\x1b[1;2Z", "");
    check_key("\x1b[119;5u", "C-w");
    check_key("\x1b[119:87;4u", "A-W");
    check_key("\x1b[97;2u", "a");
    check_key("\x1b[97:65;2u", "A");
    check_key("\x1b[97::113;6u", "C-a");
    check_key("\x1b[97:65:113;6u", "C-A");
    check_key("\x1b[32;6u", "C-space");
    check_key("\x1b[57376;1u", "F13");
    check_key("\x1b[57413;2u", "+");
    check_key("\x1b[57441;1u", "S-leftshift");
    check_key("\x1b[57449;5u", "A-C-rightalt");
    check_key("\x1b[119;5:3u", "");
    check_key("\x1b[?1;2c", "");
    check_key("\x1b[<0;4;3M", "mouse-left:3:2");
    check_key("\x1b[<0;4;3m", "mouse-release:3:2");
    check_key("\x1b[<1;4;3m", "mouse-release-middle:3:2");
    check_key("\x1b[<2;4;3m", "mouse-release-right:3:2");
    check_key("\x1b[<8;4;3M", "mouse-alt-left:3:2");
    check_key("\x1b[<8;4;3m", "mouse-alt-release:3:2");
    check_key("\x1b[<9;4;3M", "mouse-alt-middle:3:2");
    check_key("\x1b[<9;4;3m", "mouse-alt-release-middle:3:2");
    check_key("\x1b[<10;4;3m", "mouse-alt-release-right:3:2");
    check_key("\x1b[<12;4;3M", "mouse-left:3:2");
    check_key("\x1b[<32;4;3M", "mouse-drag:3:2");
    check_key("\x1b[<33;4;3M", "mouse-drag-middle:3:2");
    check_key("\x1b[<34;4;3M", "mouse-drag-right:3:2");
    check_key("\x1b[<35;4;3M", "mouse-move:3:2");
    check_key("\x1b[<32;4;3m", "mouse-drag:3:2");
    check_key("\x1b[<97;4;3M", "mouse-move:3:2");
    check_key("\x1b[<98;4;3M", "");
    check_key("\x1b[<128;4;3M", "");
    check_key("\x1b[<65;4;3M", "mouse-scroll-down:3:2");
    let event, ok = tui::parse_mouse("mouse-drag:14:451");
    assert(ok && event.mouse == (tui::Mouse.Drag { tui::Button.Left }) && event.x == 14 && event.y == 451);
    check_key("🥭", "🥭");
    check_key("\x1b界", "A-界");
    check_key("\x1b[I", "focus");
    check_key("\x1b[O", "blur");
    var key: u8[>..] = [];
    assert(tui::decode("\x1b[[", false, key) == 0 && key.len == 0);
    assert(tui::escape_timeout("\x1b") && tui::escape_timeout("\x1b_") && tui::escape_timeout("\x1b\x1b"));
    for event in ["é", "月", "🐱", "\x1bé", "\x1b[97:65;2u", "\x1b[D", "\x1bOD",
                  "\x1b[M !!", "\x1b[<65;4;3M", "\x1b]11;rgb:0/a/4\x07", "\x1bP0$r\x1b\\"] {
        for i in event.len {
            assert(tui::decode(event[..i], false, key) == 0 && key.len == 0);
            assert(tui::escape_timeout(event[..i]) == (i == 1 && event[0] == 27));
        }
    }
    let paste: const u8[:] = "\x1b[200~a\x1b:b\r😺\x1b[201~";
    for i in paste.len {
        assert(tui::decode(paste[..i], false, key) == 0 && key.len == 0);
        assert(tui::escape_timeout(paste[..i]) == (i == 1));
    }
    assert(tui::decode(paste, true, key) == paste.len && key == "paste");
    assert(tui::decode("\x1b[200~:q\r", true, key) == 0);
    assert(tui::decode("\x1b[4", false, key) == 0);
    assert(tui::decode("\x1b[At", false, key) == 3 && key == "up");
    assert(tui::decode("\xe2\x82", false, key) == 0);
    assert(tui::decode("\xe2\x82x", false, key) == 2 && key.len == 0);
    assert(tui::decode("\x1b\x1b", false, key) == 2 && key == "esc");
    assert(tui::decode("\x1b\x1b[A", false, key) == 2 && key == "esc");
    var decoder = tui::InputDecoder {};
    for event in [paste, "\x1b]10;rgb:0/1/aA23\x07", "\x1b]4;1;rgb:0/1/2\x1b\\",
                  "\x1bP>|WezTerm 20240402\x1b\\", "\x1bP1+r544e=787465726d\x1b\\",
                  "\x1b]52;c;eHl6\x07", "\x1b]133;A\x07", "\x1b]bad\x1b\\"] {
        for i in event.len { assert(tui::decode(decoder, event[..i], false, key) == 0); }
        assert(tui::decode(decoder, event, false, key) == event.len);
        assert(key == (if event == paste { "paste" } else { "" }));
    }
    // Drop large strings as we read, including a split final ST. Neither
    // a paste marker nor embedded key-like text can end the discard.
    var large: u8[>..] = [];
    large.append("\x1b]52;c;");
    for i in 8300 { large.push('x'); }
    assert(tui::decode(decoder, large, false, key) == large.len && key.len == 0);
    assert(tui::decode(decoder, "\x1b[200~:q!\x1b", false, key) == 10 && key.len == 0);
    assert(tui::decode(decoder, "\\i", false, key) == 1 && key.len == 0);
    assert(tui::decode(decoder, "i", false, key) == 1 && key == "i");
}

fn test_event_batch() {
    var events = editor::TerminalEvents {};
    assert(!editor::next_ready(events, false));
    events.bytes.append("j\x1b[<65;4;3M\xe6\x9c");
    events.pending = true;
    assert(editor::next_ready(events, false) && events.key == "j" && editor::batchable_event(events.key));
    editor::consume_event(events);
    // A non-key starts the next frame. Looking ahead and polling again
    // must keep the event available exactly once.
    for i in 2 {
        assert(editor::next_ready(events, false) && events.key == "mouse-scroll-down:3:2");
        assert(!editor::batchable_event(events.key) && events.offset == 1);
    }
    editor::consume_event(events);
    assert(!editor::next_ready(events, false) && !events.pending && events.bytes == "\xe6\x9c");
    events.bytes.append("\x88\x1b[200~text\x1b[20");
    events.pending = true;
    assert(editor::next_ready(events, false) && events.key == "月");
    editor::consume_event(events);
    assert(!editor::next_ready(events, false) && !events.pending && events.offset == 0);
    events.bytes.append("1~\x1b[I\x1b[O\x1b");
    events.pending = true;
    for name in ["paste", "focus", "blur"] {
        assert(editor::next_ready(events, false) && events.key == name && !editor::batchable_event(name));
        editor::consume_event(events);
    }
    assert(!editor::next_ready(events, false) && tui::escape_timeout(events.bytes));
    events.pending = true;
    assert(editor::next_ready(events, true) && events.key == "esc");
    editor::consume_event(events);
    assert(!events.pending && events.bytes.len == 0);
}

fn test_themes() {
    var theme = tui::Theme {};
    var names: u8[>..] = [];
    tui::theme_names(names);
    assert(tui::has_theme("default") && !tui::has_theme("no-such-theme"));
    assert(tui::load_theme(theme, "default"));
    assert(tui::get_style(theme, "ui.text").fg == 0xa4a0e8);
    assert(tui::get_style(theme, "ui.text.no.such.scope") == tui::get_style(theme, "ui.text"));
    assert(tui::get_style(theme, "ui.selection.primary").bg == 0x540099);
    assert(tui::get_style(theme, "diagnostic.error").underline == 3);
    assert(tui::get_style(theme, "ui.cursor").add == tui::REVERSED);
    assert(tui::load_theme_source(theme, "custom", "inherits = 'default'\n[palette]\nlavender = '#abcdef'\n"));
    assert(tui::get_style(theme, "ui.text").fg == 0xabcdef);
    assert(!tui::load_theme_source(theme, "invalid", "inherits = 'no-such-theme'"));
    assert(theme.name == "custom");
    assert(tui::load_theme(theme, "base16_default"));
    assert(tui::get_style(theme, "keyword").fg == tui::INDEXED + 5);
    for name in tui::bundled_themes() {
        assert(tui::load_theme(theme, name));
        assert(theme.name == name && theme.rainbow_length > 0);
        assert(theme.entries.len > 10);
        assert(find(names, name) >= 0);
    }
}

// A sparse theme makes background patches, text patches, and independent
// surfaces visibly different even when each one specifies only one color.
fn test_surface_styles() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var docs = [editor::Document {}];
    let opts = tui::Options {};
    tui::begin_frame(f, 80, 10, "default");
    tui::set_style(f.theme, "ui.background", tui::Style { fg: 0x112233, bg: 0x445566, .. });
    tui::set_style(f.theme, "ui.text", tui::Style { fg: 0x223344, bg: 0x556677, .. });
    tui::set_style(f.theme, "ui.statusline", tui::Style { bg: 0x778899, .. });
    tui::set_style(f.theme, "ui.menu", tui::Style { bg: 0x8899aa, .. });
    tui::set_style(f.theme, "ui.bufferline.background", tui::Style { bg: 0x99aabb, .. });
    tui::set_style(f.theme, "ui.bufferline.active", tui::Style { fg: 0xaabbcc, .. });
    tui::set_style(f.theme, "ui.text.info", tui::Style { bg: 0xbbccdd, .. });
    tui::begin_frame(f, 80, 10, "default");
    let a = tui::bufferline(f, docs, 0, tui::Bufferline.Always);
    tui::draw_view(f, a, vp, "abc", [hx::point(0)], 0, "a.txt", editor::Mode.Normal, false, true, opts);
    let tab = tui::cell_at(f, 1, 0).style;
    assert(tab.fg == 0xaabbcc && tab.bg == 0x99aabb);
    assert(tui::cell_at(f, 40, 0).style.fg == tui::RESET);
    assert(tui::cell_at(f, vp.gutter+1, 1).style == f.base && f.base.bg == 0x556677);
    assert(tui::cell_at(f, 40, 1).style == f.background && f.background.bg == 0x445566);
    let status = tui::cell_at(f, 7, 8).style;
    assert(status.fg == 0x112233 && status.bg == 0x778899);
    assert(tui::menu_style(f).fg == tui::RESET && tui::menu_style(f).bg == 0x8899aa);
    tui::info(f, "keys", "x", 8);
    assert(tui::cell_at(f, 76, 6).style.bg == 0xbbccdd);
}

fn test_terminal() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    tui::enter(out, true);
    assert(find(out, "\x1b[?1049h") >= 0);
    out.clear();
    for i in 3 {
        tui::begin_frame(f, 8, 3, "default");
        assert(tui::set_string(f, 0, 0, "a界é", 8, f.base) == 4);
        tui::set_cursor(f, 1, 0, tui::CursorShape.Bar);
        tui::end_frame(f, out);
        if i == 0 {
            assert(find(out, "a界\x1b[1;4Hé") >= 0 && find(out, "\x1b[6 q") >= 0);
            out.clear();
        } else { assert(out.len == 0); }
    }
    // A changed cluster with as many columns and bytes as the old one has
    // equal cells.
    for ch, i in ["aé界", "aê界", "a漢é", "a界é"] {
        tui::begin_frame(f, 8, 3, "default");
        assert(tui::set_string(f, 0, 0, ch, 8, f.base) == 4);
        tui::set_cursor(f, 1, 0, tui::CursorShape.Bar);
        if i == 1 { assert(f.cells == f.previous && f.glyphs != f.prev_glyphs); }
        tui::end_frame(f, out);
        assert(find(out, ch[1..4]) >= 0);
        out.clear();
    }
    // Helix skips the cell after a wide glyph, whatever was drawn there.
    // Only a popup erases the glyph that its border cuts.
    tui::put(f, 2, 0, "|", 1, f.base);
    tui::snapshot(f, tui::rect(0, 0, 4, 1), out);
    assert(out == "a界é");
    out.clear();
    tui::end_frame(f, out);
    assert(find(out, "|") < 0);
    out.clear();
    tui::erase_edges(f, tui::rect(2, 0, 2, 1));
    tui::put(f, 2, 0, "|", 1, f.base);
    tui::snapshot(f, tui::rect(0, 0, 4, 1), out);
    assert(out == "a |é");
    out.clear();
    tui::end_frame(f, out);
    assert(find(out, " |") >= 0 && find(out, "a界") < 0);
    out.clear();
    tui::set_cursor(f, 3, 1, tui::CursorShape.Underline);
    tui::end_frame(f, out);
    assert(find(out, "\x1b[2;4H") >= 0 && find(out, "\x1b[4 q") >= 0);
    out.clear();
    tui::begin_frame(f, 5, 2, "default");
    let _ = tui::set_string(f, 0, 0, "\x1b[2J", 4, f.base);
    tui::snapshot(f, tui::rect(0, 0, 4, 1), out);
    assert(out == "␛[2J");
    out.clear();
    tui::end_frame(f, out);
    assert(find(out, "␛[2J") >= 0);
    out.clear();
    tui::begin_frame(f, 24, 2, "default");
    let _ = tui::set_string(f, 0, 0, "🤘🏻X", 24, f.base);
    tui::end_frame(f, out);
    assert(find(out, "🤘🏻\x1b[1;3H") >= 0 && find(out, "X") >= 0);
    tui::begin_frame(f, 24, 2, "default");
    // Keep an oversized grapheme's source and layout without copying it
    // into the terminal symbol. Only the displayed glyph is replaced.
    let overlong = "👩🏼‍❤️‍💋‍👨🏽";
    assert(overlong.len > tui::SYMBOL_CAPACITY);
    tui::put(f, 0, 0, overlong, 12, f.base, 42);
    out.clear();
    tui::snapshot(f, tui::rect(0, 0, 12, 1), out);
    assert(out == "�           " && tui::source_byte(f, 11, 0) == 42);
    out.clear();
    tui::leave(out);
    assert(find(out, "\x1b[?25h") >= 0 && find(out, "\x1b[?1049l") >= 0);
}

fn test_help() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    tui::begin_frame(f, 96, 16, "default");
    tui::key_info(f, editor::Mode.Normal, "z");
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "┌View─") >= 0 && find(out, "up, k") >= 0 && find(out, "c, z") >= 0);

    tui::begin_frame(f, 96, 16, "default");
    tui::key_info(f, editor::Mode.Select, "g");
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "Extend to column") > 0 && find(out, "Extend to column") < find(out, "Goto files/URLs"));
    out.clear();
    tui::pending_keys(out, "Z", "Z");
    assert(out.len == 0);
    tui::pending_keys(out, "space G s", "space G");
    assert(out == "s");

    var config = editor::Config {};
    assert(keys::bind(config, editor::Mode.Normal, "m", "A--", "@abc"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "s", "no_op"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "f", "move_char_left"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "left", "move_char_left"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "h", "move_char_right"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "h", "move_char_left"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "g", ":q"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "j", "move_line_down\0move_char_left"));
    assert(keys::bind(config, editor::Mode.Normal, "m", "q", ":e test.md"));
    tui::begin_frame(f, 96, 20, "default");
    tui::key_info(f, editor::Mode.Normal, "m", config);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "Surround add") < 0 && find(out, "Move right") < 0);
    assert(find(out, "left, f, h") >= 0 && find(out, "Move left") >= 0);
    assert(find(out, "Close the current view.") >= 0 && find(out, ":open \"test.md\"") >= 0);
    assert(find(out, "A-minus") >= 0 && find(out, "@abc") >= 0 && find(out, "[Multiple commands]") >= 0);
    assert(find(out, "A-minus") < find(out, "left, f, h") && find(out, "[Multiple commands]") < find(out, ":open"));

    assert(keys::bind(config, editor::Mode.Normal, "j", "界", "move_char_left"));
    tui::begin_frame(f, 35, 10, "default");
    tui::key_info(f, editor::Mode.Normal, "j", config);
    out.clear();
    tui::snapshot(f, tui::rect(17, 6, 18, 1), out);
    assert(out == "│ 界   Move left │");
    assert(keys::bind(config, editor::Mode.Normal, "j", "界", "no_op"));
    tui::begin_frame(f, 35, 10, "default");
    tui::key_info(f, editor::Mode.Normal, "j", config);
    out.clear();
    tui::snapshot(f, tui::rect(31, 5, 4, 3), out);
    assert(out == "┌──┐\n│  │\n└──┘");

    var registers = reg::Registers {};
    var values = reg::Values {};
    reg::add(values, "value\nnext");
    reg::add(values, "second");
    assert(reg::write(registers, 'a', values));
    assert(reg::set(registers, 'b', ""));
    tui::begin_frame(f, 96, 16, "default");
    tui::pending_info(f, keys::Waiting.SelectRegister, -1, registers);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "a  value") >= 0 && find(out, "b  <empty>") >= 0);
    assert(find(out, "next") < 0 && find(out, "second") < 0 && find(out, "<selection contents>") >= 0);
    assert(reg::set(registers, 0x6f22, "wide"));
    tui::begin_frame(f, 96, 16, "default");
    tui::pending_info(f, keys::Waiting.SelectRegister, -1, registers);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "漢   wide") >= 0 && find(out, "a   value") >= 0);
    assert(find(out, "_   <empty>") >= 0);
    reg::clear(registers, -1);

    tui::begin_frame(f, 96, 16, "default");
    tui::pending_info(f, keys::Waiting.Textobject { around: true }, -1, registers);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "┌Match around") >= 0 && find(out, "Closest surrounding pair") >= 0);
    for pass in 2 {
        tui::begin_frame(f, 96, 16, "default");
        tui::pending_info(f, keys::Waiting.ReplaceSurround, pass-1, registers);
        out.clear();
        tui::snapshot(f, f.bounds, out);
        assert((find(out, "Nearest matching pair") >= 0) == (pass == 0));
        assert(find(out, "Angled brackets") >= 0);
    }
}

fn test_chrome() {
    var length = tui::SelectionLength {};
    var f = tui::Frame {};
    var out: u8[>..] = [];
    let opts = tui::Options {};
    tui::begin_frame(f, 50, 5, "default");
    assert(tui::gutter_width(1001, true, 50, opts) == 8);
    assert(tui::gutter_width(99, true, 7, opts) == 0);
    tui::diagnostic(f, 3, 7, 8, 2);
    tui::diagnostic(f, 3, 8, 9, 1);
    tui::hunk(f, 3, 4, "add");
    tui::gutter(f, tui::rect(0, 0, 7, 1), 3, 5, false, true, false, true);
    tui::snapshot(f, tui::rect(0, 0, 7, 1), out);
    assert(out == "●   2 ▍");
    assert(tui::cell_at(f, 0, 0).style.fg == tui::get_style(f.theme, "error").fg);
    out.clear();
    tui::statusline(f, length, tui::rect(0, 3, 50, 1),
                    tui::StatusContext { "hello.txt", editor::Mode.Insert, true, true, 13, 16, 2, 1, .. }, opts);
    tui::snapshot(f, tui::rect(0, 3, 50, 1), out);
    assert(starts_with(out, " INS   hello.txt [+]") && ends_with(out, " 2/2 sels  14:17 "));
    out.clear();
    tui::message(f, "Oops", true, "gg");
    tui::snapshot(f, tui::rect(0, 4, 50, 1), out);
    assert(starts_with(out, "Oops") && out[35..37] == "gg");
    out.clear();
    tui::message(f, "́one\ttwo\r\nthree\nfour\x1b[2J", true, "gg");
    tui::snapshot(f, tui::rect(0, 4, 50, 1), out);
    assert(starts_with(out, "onetwothreefour[2J") && out[35..37] == "gg");
    out.clear();
    var pending: u8[>..] = [];
    tui::pending_keys(pending, "space C-w m");
    assert(pending == "<space><C-w>m");
    tui::message(f, "Loaded", false, pending, true, 'q');
    tui::snapshot(f, tui::rect(0, 4, 50, 1), out);
    assert(starts_with(out, "Loaded") && ends_with(out, "<space><C-w>m  [⚠][q]"));
    assert((tui::cell_at(f, 45, 4).style.add & tui::BOLD) != 0);
    tui::fill(f, tui::rect(0, 4, 50, 1), tui::Style { bg: 0x112233, .. });
    tui::message(f, "", false, "123456789012界x", true, 'q');
    out.clear();
    tui::snapshot(f, tui::rect(29, 4, 21, 1), out);
    assert(out == "23456789012界x [⚠][q]");
    assert(tui::cell_at(f, 46, 4).style.bg == 0x112233 && tui::cell_at(f, 48, 4).style.bg == 0x112233);
    tui::prompt(f, ":", "wq", 2);
    assert(f.cursor.x == 3 && f.cursor.y == 4);
    tui::begin_frame(f, 5, 2, "default");
    tui::prompt(f, "/", "世界a", 7);
    assert(f.cursor.x == 2);
    out.clear();
    tui::snapshot(f, tui::rect(0, 1, 5, 1), out);
    assert(out == "/…   ");
}

// helix-term/src/ui/prompt.rs::highlighted_prompt_scrolls_at_grapheme_boundaries
fn test_prompt_window() {
    var f = tui::Frame {};
    tui::begin_frame(f, 30, 4, "default");
    let line = tui::rect(3, 2, 12, 1);
    var text: u8[>..] = [];
    for _ in 12 { text.append("(界é)"); }
    var out: u8[>..] = [];
    tui::set_style(f.theme, "punctuation.bracket", tui::Style { fg: 0xff0000, .. });
    tui::set_style(f.theme, "markup.raw.inline", tui::Style { fg: 0x00ff00, .. });
    tui::prompt_line(f, line, "λ ", text, 0, f.base, "", true);
    assert(f.cursor.x == 5 && f.cursor.y == 2);
    tui::snapshot(f, tui::rect(5, 2, 8, 1), out);
    assert(out == "(界é)(… ");
    let bracket = tui::cell_at(f, 5, 2).style.fg;
    assert(bracket == (if ts::available("regex") { 0xff0000 } else { 0x00ff00 }));
    tui::prompt_line(f, line, "λ ", text, text.len, f.base, "", true);
    assert(f.cursor.x == 12 && f.cursor.y == 2);
    assert(tui::cell_at(f, 11, 2).style.fg == bracket);
    out.clear();
    tui::snapshot(f, tui::rect(5, 2, 8, 1), out);
    assert(out == "…)(界é) ");
    out.clear();
    tui::prompt(f, ":", "a\tb\r\nc\n\x1f", 1);
    tui::snapshot(f, tui::rect(0, 3, 11, 1), out);
    assert(out == ":a    b↵c↵�");
    assert(f.cursor.x == 2);
    tui::prompt(f, ":", "", 0, "write", false, tui::CursorShape.Underline);
    assert(f.cursor.x == 1 && f.cursor.kind == tui::CursorShape.Underline);
    assert(tui::cell_at(f, 1, 3).glyph == 'w');
    assert(tui::cell_at(f, 1, 3).style == tui::themed(f, "ui.text.inactive"));
    tui::prompt(f, ":", "aि", 1);
    assert(f.cursor.x == 1);
    let tiny = tui::input_window("界", 0, 1);
    assert(tiny.start == 0 && tiny.end == 0 && tiny.column == 0 && tiny.elide_right);
}

fn test_formatter() {
    var rows: tui::VisualLine[>..] = [];
    let hints: tui::Inlay[0] = [];
    // ViewPosition.anchor is a source byte, not a row number. Keep
    // it through multiple reflows, including a temporarily unwrapped
    // layout that displays the anchor in the middle of its first row.
    var wide: u8[..256] = [];
    for i in 0..220 { wide.push('x'); }
    var style = tui::Options { soft_wrap: true, follow_cursor: false, .. };
    style.revision = 193227;
    var pane = tui::Viewport { width: 42, height: 6, .. };
    tui::scroll_rows(wide, pane, style, 2);
    assert(pane.wrap_offset == 2 && pane.anchor.byte == 82);
    style.wrap_at_text_width = true;
    style.text_width = 24;
    let narrow = tui::visible_rows(rows, wide, pane, style, 82, 0, 1, hints);
    assert(pane.wrap_offset == 3 && rows[narrow].start == 68);
    assert(tui::in_row(rows[narrow], 82));
    rows.clear();
    style.soft_wrap = false;
    let nowrap = tui::visible_rows(rows, wide, pane, style, 82, 0, 1, hints);
    assert(pane.wrap_offset == 0 && rows[nowrap].start == 0);
    rows.clear();
    style.soft_wrap = true;
    style.wrap_at_text_width = false;
    let restored = tui::visible_rows(rows, wide, pane, style, 82, 0, 1, hints);
    assert(pane.wrap_offset == 2 && rows[restored].start == 82);
    rows.clear();
    let opts = tui::Options { scrolloff: 0, soft_wrap: true, .. };
    let text: const u8[:] = "  abcdefgh xx longwordsthatneedwrapping\nz\n";
    var vp = tui::Viewport { width: 12, height: 3, .. };
    let first = tui::visible_rows(rows, text, vp, opts, 0, 0, 3, hints);
    assert(first == 0 && rows.len >= vp.height);
    assert(rows[0].end == 11 && rows[1].prefix == 4 && rows[1].start == 11);
    for row in rows {
        assert(row.end > row.start);
        if row.line == 0 && row.part != 0 { assert(row.prefix == 4); }
    }
    let r = tui::move_visual(text, hx::point(5), 1, false, vp, opts);
    assert(r.head == 12 && r.old_col == 5);
    let back = tui::move_visual(text, r, -1, false, vp, opts);
    assert(back.head == 5);
    let short = tui::move_logical(text, r, 1, false, vp, opts);
    assert(short.old_row == 1 && short.old_col == 5 && hx::cursor(text, short) == text.len-1);
    let previous = tui::move_logical(text, short, -1, false, vp, opts);
    assert(hx::cursor(text, previous) == 12 && previous.old_row == 1);
    let visual = tui::move_visual(text, previous, -1, false, vp, opts);
    assert(visual.old_row == 0 && hx::cursor(text, visual) == 5);
    rows.clear();
    let offset = tui::visible_rows(rows, text, vp, opts, text.len, 2, 3, hints);
    assert(tui::in_row(rows[offset+2], text.len));
    assert(vp.wrap_offset > 0);
    rows.clear();
    let crlf: const u8[:] = "ab\r\ncdefghijklmn\r\n";
    vp.height = 4;
    let p = tui::visible_rows(rows, crlf, vp, opts, 0, 0, 3, hints);
    assert(p == 0 && rows[0].line_end == 2 && rows[1].start == 4);
    assert(rows[2].start == 16 && rows[2].end == 17 && rows[3].start == 18);

    // A separator tab begins at column ten, with one column left.
    rows.clear();
    let tabbed = "1234567890\tZ";
    tui::format_line(rows, tabbed, 0, 0, tabbed.len, 11, opts, hints);
    assert(rows.len == 2 && rows[0].end == 11 && rows[1].start == 11);
    // The second two-cell grapheme makes the word longer than max-wrap.
    // The first one stays on this row instead of moving the whole word.
    rows.clear();
    let double_width = "123456789 测试 oui";
    tui::format_line(rows, double_width, 0, 0, double_width.len, 13, opts, hints);
    assert(rows.len == 2 && rows[1].start == find(double_width, "试"));
}

fn test_gutter_focus() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    var opts = tui::Options {};
    opts.min_line_width = 72;
    assert(tui::gutter_width(104, false, 98, opts) == 76);
    assert(tui::gutter_width(104, false, 76, opts) == 0);
    tui::begin_frame(f, 50, 8, "default");
    tui::set_style(f.theme, "ui.gutter.selected", tui::Style { bg: 0x112233, .. });
    tui::set_style(f.theme, "ui.linenr", tui::Style { fg: 0xcccccc, .. });
    tui::set_style(f.theme, "ui.linenr.selected", tui::Style { fg: 0xffffff, .. });
    tui::breakpoint(f, 3, true, false, true);
    tui::breakpoint(f, 4, false, false, false, true);
    tui::breakpoint(f, 5, true, true, true, true);
    tui::breakpoint(f, 6, true, true, false, false, true);
    for i in 4 {
        tui::gutter(f, tui::rect(0, i, 7, 1), 3+i, 5, true, true, false, true, opts.gutters, false, false);
    }
    tui::gutter(f, tui::rect(0, 4, 7, 1), 5, 5, true, true, false, true);
    tui::gutter(f, tui::rect(0, 5, 7, 1), 3, 5, true, true, false, true);
    tui::snapshot(f, tui::rect(0, 0, 7, 6), out);
    assert(out == "●   4  \n◯   5  \n●   6  \n    7  \n▶   6  \n●   2  ");
    assert(tui::cell_at(f, 4, 0).style.bg == 0x112233);
    assert(tui::cell_at(f, 4, 0).style.fg == 0xcccccc && tui::cell_at(f, 4, 5).style.fg == 0xffffff);
    assert(tui::cell_at(f, 0, 0).style.fg == tui::get_style(f.theme, "error").fg);
    assert(tui::cell_at(f, 0, 1).style.fg == tui::get_style(f.theme, "info").fg);
    assert(tui::cell_at(f, 0, 2).style.fg == tui::get_style(f.theme, "error").fg);
    assert(tui::cell_at(f, 0, 2).style.underline == 1);
}

fn test_horizontal_clipping() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    var opts = tui::Options { scrolloff: 0, line_numbers: false, .. };
    opts.whitespace = true;
    opts.rulers = [5];
    opts.revision = 8162;
    opts.tab_width = 4;
    tui::begin_frame(f, 13, 6, "default");
    tui::set_style(f.theme, "ui.virtual.ruler", tui::Style {});
    tui::draw_view(f, f.bounds, vp, "abcdefghijkl\tmore\n", [hx::point(12)], 0, "", editor::Mode.Normal, false, true, opts);
    assert(vp.left == 0 && f.cursor.x == 12);
    assert(tui::cell_at(f, 4, 0).style.bg == tui::cell_at(f, 3, 0).style.bg);
    tui::snapshot(f, tui::rect(12, 0, 1, 1), out);
    assert(out == "→" && tui::source_byte(f, 12, 0) == 12);
    opts.revision += 1;
    tui::begin_frame(f, 13, 6, "default");
    tui::draw_view(f, f.bounds, vp, "abcdefghijkl界more\n", [hx::point(12)], 0, "", editor::Mode.Normal, false, true, opts);
    assert(vp.left == 0 && f.cursor.x == 12);
    assert(tui::source_byte(f, 12, 0) == 12 && tui::cell_at(f, 12, 0).style == tui::cell_at(f, 12, 2).style);

    // Whitespace-only lines inherit their predecessor's indentation.
    // A clipped source line contributes a guide only at complete levels.
    let rows = "    x\n\t\t\t\t\t\n             x\n                x\n";
    opts.indent_guides = true;
    opts.indent_width = 4;
    opts.revision += 1;
    tui::begin_frame(f, 13, 7, "default");
    tui::draw_view(f, f.bounds, vp, rows, [hx::point(0)], 0, "", editor::Mode.Normal, false, true, opts);
    out.clear();
    tui::snapshot(f, tui::rect(0, 1, 13, 3), out);
    assert(out == "│   →   →   →\n│···│···│····\n│···│···│···│");
    opts.soft_wrap = true;
    tui::begin_frame(f, 13, 8, "default");
    tui::draw_view(f, f.bounds, vp, rows, [hx::point(0)], 0, "", editor::Mode.Normal, false, true, opts);
    out.clear();
    tui::snapshot(f, tui::rect(0, 1, 13, 1), out);
    assert(out == "│   →   →   →");
}

fn test_guides_and_split_resize() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    let source = "    abcde abcdefgh ijklmno\n\n       \nx\n";
    var opts = tui::Options { scrolloff: 0, line_numbers: false, soft_wrap: true,
                              indent_guides: true, indent_width: 4, .. };
    tui::begin_frame(f, 16, 9, "default");
    tui::draw_view(f, f.bounds, vp, source, [hx::point(0)], 0, "a", editor::Mode.Normal, false, true, opts);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "│   abcde") == 0 && find(out, "│   ↪ ") >= 0);
    // Empty and whitespace-only rows inherit the last visible level.
    let blank = find(source, "\n\n")+1;
    var saw = false;
    for y in 1..7 {
        if tui::source_byte(f, 0, y) == blank {
            out.clear();
            tui::snapshot(f, tui::rect(0, y, 1, 2), out);
            assert(out == "│\n│");
            saw = true;
        }
    }
    assert(saw);

    let lines = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n";
    let cursor = [hx::point(12)];
    opts.soft_wrap = false;
    opts.follow_cursor = false;
    opts.scrolloff = 1;
    vp = tui::Viewport { width: 16, height: 8, .. };
    // A non-focused pane keeps its manual scroll offset until resized.
    tui::draw_view(f, f.bounds, vp, lines, cursor, 0, "a", editor::Mode.Normal, false, false, opts);
    assert(vp.top == 0);
    tui::draw_view(f, tui::rect(0, 0, 16, 5), vp, lines, cursor, 0, "a", editor::Mode.Normal, false, false, opts);
    assert(vp.top == 4 && vp.height == 4);
    // Swapping into a wider inactive split preserves the offset even if
    // soft wrap becomes available. Closing a sibling refreshes every view.
    opts.soft_wrap = true;
    vp = tui::Viewport { top: 0, left: 3, refresh: tui::ViewRefresh.Preserve, width: 7, height: 4, .. };
    tui::draw_view(f, tui::rect(0, 0, 16, 5), vp, lines, cursor, 0, "a", editor::Mode.Normal, false, false, opts);
    assert(vp.top == 0 && vp.left == 3 && vp.refresh == tui::ViewRefresh.Automatic);
    vp.refresh = tui::ViewRefresh.Ensure;
    tui::draw_view(f, tui::rect(0, 0, 16, 5), vp, lines, cursor, 0, "a", editor::Mode.Normal, false, false, opts);
    assert(vp.top == 4 && vp.left == 0);
}

fn test_document() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    let text: const u8[:] = "a\t中é\r\n(next)\n";
    var ranges = [hx::range(0, 5), hx::point(10)];
    var opts = tui::Options { revision: 1, .. };
    tui::begin_frame(f, 50, 8, "default");
    tui::diagnostic(f, 1, 10, 12, 1);
    tui::hunk(f, 1, 1, "delete");
    tui::highlight(f, 0, 1, "keyword");
    tui::inlay(f, 10, "abc ");
    tui::draw_view(f, tui::screen(50, 8), vp, text, ranges, 0, "file.txt", editor::Mode.Normal, false, true, opts);
    assert(vp.gutter == 7 && vp.width == 43 && vp.height == 6);
    assert(f.cursor.x == 11 && f.cursor.y == 0 && f.cursor.kind == tui::CursorShape.Hidden);
    assert(tui::source_byte(f, 12, 0) == 2);
    assert(tui::source_byte(f, 14, 0) == 8);
    assert(tui::cell_at(f, 7, 0).style.bg == 0x540099);
    assert((tui::cell_at(f, 11, 0).style.add & tui::REVERSED) != 0);
    tui::snapshot(f, tui::rect(0, 0, 15, 3), out);
    assert(out == "    1  a   中é \n●   2 ▔abc (nex\n    ~          ");
    assert(f.highlights.len == 0 && f.diagnostics.len == 0 && f.inlays.len == 0);
    out.clear();
    tui::end_frame(f, out);
    assert(find(out, " NOR   file.txt") >= 0);
    assert(find(out, "1/2 sels  1:3") >= 0);
    tui::begin_frame(f, 50, 8, "default");
    opts.cursor_insert = tui::CursorShape.Bar;
    tui::draw_view(f, tui::screen(50, 8), vp, text, ranges, 1, "file.txt", editor::Mode.Insert, true, true, opts);
    assert(f.cursor.x == 7 && f.cursor.y == 1 && f.cursor.kind == tui::CursorShape.Bar);
    assert(vp.cache.row == 1 && vp.cache.raw_column == 0);
    // Lexical colors do not know which brackets belong together.
    assert(tui::cell_at(f, 12, 1).style.bg == f.base.bg);
    tui::begin_frame(f, 50, 8, "default");
    tui::draw_view(f, tui::screen(50, 8), vp, text, ranges, 1, "file.goose", editor::Mode.Insert, true, true, opts);
    assert(tui::cell_at(f, 12, 1).style.bg == f.base.bg);
    tui::begin_frame(f, 8, 2, "default");
    tui::draw_view(f, tui::screen(8, 2), vp, text, ranges, 0, "", editor::Mode.Normal, false, true, opts);
    assert(vp.height == 0);
    tui::begin_frame(f, 5, 4, "default");
    ranges[0] = hx::point(8);
    tui::draw_view(f, tui::screen(5, 4), vp, text, ranges, 0, "", editor::Mode.Normal, false, true, opts);
    assert(vp.gutter == 0 && f.cursor.x < 5 && vp.cache.row == 0 && vp.cache.raw_column == 4);
    tui::begin_frame(f, 0, 0, "default");
    tui::draw_view(f, tui::screen(0, 0), vp, text, ranges, 0, "", editor::Mode.Normal, false, true, opts);
}

// Every cell of a row must have the styles of all layers that cover it.
fn test_random_layers() {
    var seed = rng { s: 20270204 };
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    let scopes: const u8[:][5] = ["keyword", "string", "ui.selection", "ui.virtual.ruler", "comment"];
    let pieces: const u8[:][10] = ["word", "x", "  ", " ", "\t", "é", "界", "e\xcc\x81", "{", "~"];
    var opts = tui::Options { cursorline: false, .. };
    for round in 400 {
        var text: u8[>..] = [];
        for _ in 30 { text.append(pieces[rand_int(seed, pieces.len)]); }
        text.push('\n');
        opts.revision = round;
        tui::begin_frame(f, 120, 4, "default");
        var spans: i64[3][>..] = [];
        for _ in rand_int(seed, 8) {
            let start = rand_int(seed, text.len-1);
            let end = start+1+rand_int(seed, text.len-1-start);
            let scope = rand_int(seed, scopes.len);
            spans.push([start, end, scope]);
            tui::highlight(f, start, end, scopes[scope]);
        }
        var selected = hx::range(rand_int(seed, text.len-1), rand_int(seed, text.len-1));
        selected = hx::range(hx::floor_grapheme(text, hx::lo(selected)), hx::floor_grapheme(text, hx::hi(selected)));
        let paint = tui::document_paint(f, opts, editor::Mode.Normal);
        let base = f.background;
        tui::draw_view(f, tui::screen(120, 4), vp, text, [selected], 0, "a.txt", editor::Mode.Normal, false, true, opts);
        let cursor = hx::cursor(text, selected, true);
        for x in vp.gutter..120 {
            let cell = tui::cell_at(f, x, 0);
            let pos = cell.source as i64;
            if pos >= text.len-1 { break; }
            if pos == cursor || cell.width == 0 { continue; }
            var style = tui::patch(base, paint.text);
            if text[pos] == ' ' || text[pos] == '\t' { style = tui::patch(style, paint.whitespace); }
            for span in spans {
                if pos >= span[0] && pos < span[1] { style = tui::patch(style, tui::get_style(f.theme, scopes[span[2]])); }
            }
            if hx::lo(selected) <= pos && pos < hx::hi(selected) { style = tui::patch(style, paint.primary_selection); }
            assert(cell.style == style);
            if text[pos] < 128 && text[pos] >= 32 && text[pos+1] < 128 { assert(cell.glyph == text[pos]); }
        }
    }
}

fn test_cursor_styles() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    let text = "a bcd\nxwxyz\n12345\n";
    let ranges = [hx::point(1), hx::point(9)];
    var opts = tui::Options { cursorline: true, cursorcolumn: true, .. };
    tui::begin_frame(f, 48, 9, "default");
    let custom = "'ui.cursorline.primary' = { bg = '#123456' }\n'ui.cursorline.secondary' = { bg = '#456789' }\n'ui.virtual.whitespace' = '#abcabc'";
    assert(tui::load_theme_source(f.theme, "cursor-test", custom));
    tui::draw_view(f, f.bounds, vp, text, ranges, 0, "", editor::Mode.Normal, false, true, opts);
    // The line reaches the left edge. Without an explicit cursorcolumn
    // style, primary and secondary columns inherit their line styles.
    assert(tui::cell_at(f, 0, 0).style.bg == 0x123456);
    assert(tui::cell_at(f, 0, 1).style.bg == 0x456789);
    assert(tui::cell_at(f, vp.gutter+1, 2).style.bg == 0x123456);
    assert(tui::cell_at(f, vp.gutter+3, 2).style.bg == 0x456789);
    assert(tui::cell_at(f, vp.gutter+1, 0).style.fg == 0xabcabc);
    tui::begin_frame(f, 19, 9, "default");
    opts.cursorline = false;
    opts.soft_wrap = true;
    let wrapped = "0123456789abCDE\n123456789\n";
    let single = [hx::point(13)];
    tui::set_style(f.theme, "ui.cursorcolumn", tui::Style { bg: 0x012345, .. });
    tui::draw_view(f, f.bounds, vp, wrapped, single, 0, "", editor::Mode.Normal, false, true, opts);
    assert(f.cursor.x == vp.gutter+3 && tui::cell_at(f, f.cursor.x, 2).style.bg == 0x012345);

    // Equal columns on nonadjacent lines: a later secondary must patch
    // the primary again. Tabs and wide characters have visual width.
    tui::begin_frame(f, 48, 10, "default");
    let columns = "'ui.cursorcolumn.primary' = { bg = '#123456' }\n'ui.cursorcolumn.secondary' = { bg = '#456789' }";
    assert(tui::load_theme_source(f.theme, "column-test", columns));
    opts.soft_wrap = false;
    let tabbed = "a\t界x\n界xy\n  a\n\t  b\n";
    let many = [hx::point(1), hx::point(2), hx::point(5), hx::point(10),
                hx::point(11), hx::point(15), hx::point(20)];
    tui::draw_view(f, f.bounds, vp, tabbed, many, 2, "", editor::Mode.Normal, false, true, opts);
    for col in [1, 2, 3, 4, 6] { assert(tui::cell_at(f, vp.gutter+col, 4).style.bg == 0x456789); }

    // Text overlays a cursorline's foreground. A tab still observes
    // each underlying column, down through the status row's modifiers.
    opts.cursorline = true;
    opts.diagnostic_view = 48;
    opts.revision = 992001;
    var columns_frame = tui::Frame {};
    for pass in 2 {
        tui::begin_frame(columns_frame, 46, 6, "default");
        tui::set_style(columns_frame.theme, "ui.cursorline.primary", tui::Style { fg: 0x223344, .. });
        tui::set_style(columns_frame.theme, "ui.cursorcolumn.primary", tui::Style { bg: 0x112233, add: tui::ITALIC, .. });
        tui::draw_view(columns_frame, columns_frame.bounds, vp, "abc\n\tword\n", [hx::point(2)], 0, "a.txt", editor::Mode.Normal, false, true, opts);
        assert(tui::cell_at(columns_frame, vp.gutter, 0).style.fg == columns_frame.base.fg);
        assert(tui::cell_at(columns_frame, vp.gutter+1, 1).style.bg == columns_frame.base.bg);
        assert(tui::cell_at(columns_frame, vp.gutter+2, 1).style.bg == 0x112233);
        assert((tui::cell_at(columns_frame, vp.gutter+2, 5).style.add & tui::ITALIC) != 0);
        assert(columns_frame.render_hits == pass);
    }
}

fn selected_bg(text: const u8[:], ranges: const hx::Range[:], primary: i64, at: i64&, pos: i64,
               is_insert: bool, terminal_focused: bool, paint: const tui::Paint&) -> i64 {
    let style, end = tui::selection_at(text, ranges, primary, at, pos, is_insert, terminal_focused, paint);
    assert(end > pos);
    style.bg
}

fn test_selection_cursor_spans() {
    var f = tui::Frame {};
    var opts = tui::Options {};
    tui::begin_frame(f, 48, 9, "default");
    let theme = "'ui.selection'={bg='#112233'}\n'ui.selection.primary'={bg='#445566'}\n'ui.cursor.insert'={bg='#778899'}";
    assert(tui::load_theme_source(f.theme, "cursor-fallback", theme));
    let paint = tui::document_paint(f, opts, editor::Mode.Insert);
    assert(paint.cursor.bg == 0x778899 && paint.primary_cursor.bg == 0x112233);
    tui::set_style(f.theme, "ui.cursor.primary", tui::Style {});
    assert(tui::document_paint(f, opts, editor::Mode.Insert).primary_cursor.bg == tui::INHERIT);
    tui::set_style(f.theme, "ui.cursor.primary.insert", tui::Style { bg: 0xabcdef, .. });
    assert(tui::document_paint(f, opts, editor::Mode.Insert).primary_cursor.bg == 0xabcdef);

    // The leading grapheme is included in a backward insert selection
    // only when it spans more than one grapheme, regardless of byte width.
    let text = "é界";
    let end = text.len;
    for kind in [tui::CursorShape.Bar, tui::CursorShape.Underline, tui::CursorShape.Hidden] {
        opts.cursor_insert = kind;
        var index = 0;
        let visible = tui::document_paint(f, opts, editor::Mode.Insert);
        assert(selected_bg(text, [hx::range(end, 0)], 0, index, 0, true, true, visible) == 0x445566);
        assert(selected_bg(text, [hx::range(3, 0)], 0, index, 0, true, true, visible) == tui::INHERIT);
        assert(selected_bg(text, [hx::range(0, end)], 0, index, 3, true, true, visible) == tui::INHERIT);
        assert(selected_bg(text, [hx::point(end)], 0, index, end, false, true, visible) == tui::INHERIT);
        assert(selected_bg(text, [hx::point(0)], 0, index, 0, false, true, visible) == 0x445566);
        assert(selected_bg(text, [hx::point(0), hx::point(end)], 1, index, 0, true, true, visible) == 0x778899);
    }
}

fn test_selection_window() {
    // EditorView::selection_window_retains_crossing_ranges_primary_identity_and_eof
    let test = [hx::point(0), hx::range(2, 102), hx::point(104), hx::point(108), hx::point(200)];
    let first, past = tui::visible_selection_indices(test, 100, 106, 200);
    assert(first == 1 && past == 3);
    let eof, last = tui::visible_selection_indices(test, 200, 200, 200);
    assert(eof == 4 && last == 5);
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var text: u8[>..] = [];
    var ranges: hx::Range[>..] = [];
    for i in 2000 {
        ranges.push(hx::range(text.len, text.len+3));
        text.append("abc de\n");
    }
    let revision = 837023;
    hx::index_lines(text, revision);
    var opts = tui::Options { diagnostic_view: 35, revision: revision, .. };
    var primary = ranges.len-2;
    for step in 8 {
        let hits = f.render_hits;
        if step == 2 { ranges[0] = hx::point(0); }
        if step == 3 { ranges[primary+1] = hx::point(text.len-7); }
        if step == 4 { primary = 1; }
        if step == 5 { ranges[primary] = hx::point(11); }
        if step == 6 { opts.cursorcolumn = true; }
        if step == 7 { ranges[ranges.len-1] = hx::point(text.len-2); }
        tui::begin_frame(f, 52, 10, "default");
        tui::draw_view(f, f.bounds, vp, text, ranges, primary, "", editor::Mode.Normal, false, true, opts);
        assert(vp.top == 0 || step < 4);
        if step < 4 { assert(vp.top >= 1990); }
        if step < 6 { assert(f.render_bytes.len < 4096); }
        if step == 1 || step == 2 { assert(f.render_hits == hits+1); }
        else { assert(f.render_hits == hits); }
        if step == 5 { assert(f.cursor.x == vp.gutter+4 && f.cursor.y == 1); }
    }
    hx::index_lines("", -1);
}

// Compare every cursor column against the uncached source-order walk.
// Forward and backward ranges may share a head but use different cells.
// Also exercise overlapping primary and secondary style modifiers.
fn test_cursor_column_cache() {
    var text: u8[>..] = [];
    var ranges: hx::Range[>..] = [];
    for i in 512 {
        let start = text.len;
        text.append("\tfoo\t界é wide words: more text and words before the last column\r\n");
        let p = hx::offset_graphemes(text, start, i%8, true);
        let q = hx::next_grapheme(text, p, true);
        ranges.push(if i%3 == 0 { hx::range(q, p) } else { hx::range(p, q) });
    }
    var cached = tui::Frame {};
    var fresh = tui::Frame {};
    var vp = tui::Viewport {};
    var plain = tui::Viewport {};
    var opts = tui::Options { cursorcolumn: true, diagnostic_view: 36, revision: 837026, .. };
    hx::index_lines(text, opts.revision);
    for step in 24 {
        let width = if step < 8 { 48 } else { 23 };
        let primary = if step < 5 { 3 } else if step < 14 { 508 } else { 256+step%3 };
        if step == 1 { ranges[0] = hx::point(1); }
        if step == 2 { ranges[0] = hx::range(0, 1); }
        if step == 3 { ranges[0] = hx::range(2, 1); }
        if step == 4 { ranges[ranges.len-1] = hx::point(text.len); }
        if step == 6 { opts.tab_width = 8; }
        if step == 9 { ranges[primary] = hx::point(hx::line_end(text, ranges[primary].head)); }
        if step == 11 { ranges[primary] = hx::point(hx::line_start(text, ranges[primary].head)); }
        if step == 12 {
            text[0] = ' ';
            opts.revision += 1;
            hx::index_lines(text, opts.revision);
        }
        opts.soft_wrap = step == 18;
        for tick in 2 {
            let hits = cached.render_hits;
            tui::begin_frame(cached, width, 9, "default");
            tui::begin_frame(fresh, width, 9, "default");
            for f in [&cached, &fresh] {
                tui::set_style(f.theme, "ui.cursorcolumn.primary", tui::Style { bg: 0x123456, add: tui::ITALIC, .. });
                tui::set_style(f.theme, "ui.cursorcolumn.secondary", tui::Style { bg: 0x456789, add: tui::BOLD, .. });
                if step == 16 { tui::inlay(f, hx::line_start(text, ranges[primary].head), "hint"); }
                if step == 17 { tui::document_color(f, 1, 4, 0.3, 0.6, 1.0, 1.0); }
            }
            let focused = step != 22;
            tui::draw_view(cached, cached.bounds, vp, text, ranges, primary, "", editor::Mode.Normal, false, focused, opts);
            var baseline = opts;
            baseline.revision = -1;
            tui::draw_view(fresh, fresh.bounds, plain, text, ranges, primary, "", editor::Mode.Normal, false, focused, baseline);
            assert(cached.cells == fresh.cells && cached.glyphs == fresh.glyphs);
            assert(cached.cursor == fresh.cursor && vp.left == plain.left && vp.top == plain.top);
            if tick == 1 { assert(cached.render_hits > hits); }
        }
        if step < 16 { assert(cached.render_bytes.len < 4096); }
    }
    hx::index_lines("", -1);
}

fn test_cursor_column_walk() {
    var text: u8[>..] = [];
    text.append("\tfirst line\r\n短い\n");
    let start = text.len;
    let word = "alpha 界 beta\t";
    for i in 560 { text.append(word); }
    text.append("\n\nend\n");
    for wrapped in [true, false] {
        for hints in [true, false] {
            var f = tui::Frame {};
            tui::begin_frame(f, 50, 12, "default");
            let width = 25;
            let left = if wrapped { 0 } else { 6 };
            let opts = tui::Options { soft_wrap: wrapped, revision: 837026, .. };
            hx::index_lines(text, opts.revision);
            if hints {
                tui::inlay(f, 0, "prefix\n");
                tui::inlay(f, start, "\tlong multiline inlay\n  second line");
                for j in 35 { tui::inlay(f, start+word.len*j*11, ": tuple<usize, usize> "); }
                tui::inlay(f, text.len, "hint");
                tui::prepare_annotations(f, wrapped);
            }
            var walk = tui::CursorColumns {};
            var rows: tui::VisualLine[>..] = [];
            var line = hx::LineCursor {};
            var p = 0;
            loop {
                if hx::seek_line(text, line, p, opts.revision) {
                    rows.clear();
                    tui::format_line(rows, text, 0, line.start, line.end, width, opts, f.inlays);
                }
                let row = tui::selected_row(rows, -1, p);
                let expected = tui::column_in_row(text, row, p, opts.tab_width, f.inlays);
                let col = tui::next_cursor_column(walk, text, p, width, left, opts, f.inlays);
                assert(min(expected, left+width) == min(col, left+width));
                if p == text.len { break; }
                let advance = if p >= start && p+30 < text.len { 9 } else { 1 };
                for i in advance { p = hx::next_grapheme(text, p, true); }
            }
        }
    }
    hx::index_lines("", -1);
}

fn test_widgets() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    var chunks: tui::Rect[>..] = [];
    let parts: tui::Constraint[2] = [tui::Constraint.Ratio { numerator: 1, denominator: 3 },
        tui::Constraint.Min { cells: 2 }];
    tui::split_area(tui::rect(0, 0, 9, 2), true, parts, chunks);
    assert(chunks[0].width == 3 && chunks[1].width == 6);
    tui::begin_frame(f, 24, 7, "default");
    let a = tui::bordered(f, tui::rect(0, 0, 24, 7), "Menu", f.base, f.base);
    var rows: tui::TextLine[>..] = [];
    let text: const u8[:] = "aa\tone\nb\ttwo\n中\tthree";
    tui::item_lines(text, rows);
    tui::table(f, a, text, rows, 2, "", true);
    assert(tui::item_at(f, 2, 3) == 2 && tui::item_at(f, 2, 4) == -1);
    tui::snapshot(f, tui::rect(1, 3, 11, 1), out);
    assert(out == " > 中 three");
    let body: const u8[:] = "alpha βeta\n\n0123456789";
    assert(tui::wrap_text(body, 5, false, rows) == 5 && rows.len == 5);
    let spans: tui::Highlight[0] = [];
    tui::paragraph(f, a, body, rows, 0, f.base, spans);
    out.clear();
    tui::snapshot(f, tui::rect(1, 4, 5, 2), out);
    assert(out == "01234\n56789");
}

fn test_picker() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    tui::begin_frame(f, 92, 16, "default");
    tui::picker(f, pick::Table.Files, "src", "src/main.goose\nsrc/lib.goose", 1, 12, -1, "fn main() {}", "main.goose");
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "2/12") >= 0);
    assert(find(out, " > src/lib.goose") >= 0);
    assert(find(out, "fn main() {}") >= 0);
    assert(tui::item_at(f, 2, 4) == 1 && tui::item_at(f, 52, 4) < 0);
    assert(f.cursor.x == 5 && f.cursor.y == 1);
    out.clear();
    tui::begin_frame(f, 80, 40, "default");
    tui::key_info(f, editor::Mode.Select, "g");
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "Goto") >= 0 && find(out, "Extend to") >= 0);
    assert(tui::spinner(80) == "⣽" && tui::spinner(-1) == " ");
}

fn test_popup() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    tui::begin_frame(f, 80, 24, "default");
    tui::set_cursor(f, 10, 4, tui::CursorShape.Bar);
    tui::completion(f, "foo\tfn\nbar\tvar\nbaz\tfn", 1, "# Type\nUses **bar** and `foo`");
    assert(tui::item_at(f, 11, 6) == 1);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "bar var") >= 0 && find(out, "Uses bar and foo") >= 0);
    out.clear();
    let styled_items = "alpha\tfolder\nbeta\tfile\nred\tcolor\ncyan\tcolor\nobj\tcolor";
    let styles = [-1, -2, 0xee1234, 0x100ccff, -1];
    tui::completion(f, styled_items, -1, "", styles);
    assert(f.list_area.width == 15);
    let menu = tui::themed(f, "ui.menu");
    let directory = tui::patch(menu, tui::get_style(f.theme, "ui.text.directory"));
    assert(tui::cell_at(f, 11, 5).style == directory);
    assert((tui::cell_at(f, 11, 6).style.add & tui::CROSSED_OUT) != 0);
    assert((tui::cell_at(f, 17, 6).style.add & tui::CROSSED_OUT) == 0);
    assert(tui::cell_at(f, 23, 7).style.fg == 0xee1234);
    assert(tui::cell_at(f, 23, 8).style.fg == 0x00ccff);
    assert((tui::cell_at(f, 11, 8).style.add & tui::CROSSED_OUT) != 0);
    tui::snapshot(f, tui::rect(11, 7, 13, 3), out);
    assert(out == "red   color ■\ncyan  color ■\nobj   color  ");
    tui::completion(f, styled_items, -1);
    assert(f.list_area.width == 14);
    out.clear();
    tui::set_cursor(f, 70, 21, tui::CursorShape.Bar);
    let a = tui::popup_area(f, 100, 10, false);
    assert(tui::bottom(a) == 21 && tui::right(a) <= 80);
    tui::hover(f, "cat\n- one\n- two\n[link](https://example.com)\n***\n```goose\nfn main()\n```");
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "• one") >= 0);
    assert(find(out, "link") >= 0 && find(out, "example.com") < 0);
    assert(find(out, "fn main()") >= 0);
    tui::begin_frame(f, 40, 14, "default");
    tui::set_cursor(f, 7, 0, tui::CursorShape.Bar);
    let room = tui::popup_area(f, 120, 26, false);
    assert(tui::bottom(room) == 14 && room.width == 38);
    assert(tui::popup_scroll(f, 28, 21, 5) == 7 && f.popup_pages == 1);
    assert(tui::popup_scroll(f, 28, 21, f.popup_pages-1) == 0 && f.popup_pages == 0);
    assert(tui::popup_scroll(f, 32, 19, 4) == 13 && f.popup_pages == 2);
    assert(tui::popup_scroll(f, 32, 19, f.popup_pages-1) == 9 && f.popup_pages == 1);
    let previous = tui::protocol.popup_border;
    tui::protocol.popup_border = tui::PopupBorder.All;
    var text: u8[>..] = [];
    for i in 12 { format(text, i+1, ". paragraph\n\n"); }
    tui::hover(f, text);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "▌") >= 0 && find(out, "▐") < 0);
    assert(f.popup_rows.len == 24);
    tui::protocol.popup_border = previous;
    tui::begin_frame(f, 70, 14, "default");
    tui::set_cursor(f, 52, 10, tui::CursorShape.Bar);
    tui::shell_popup(f, "  a\tb\n**literal**\n$HOME", 0);
    out.clear();
    tui::snapshot(f, f.popup_area, out);
    assert(f.popup_area.x == 2 && tui::bottom(f.popup_area) == 10);
    assert(f.cursor.x == 52 && f.cursor.y == 10);
    assert(find(out, "  a    b") >= 0 && find(out, "**literal**") >= 0);
    assert(find(out, "shell") < 0 && find(out, "$HOME") >= 0);
    for y, i in [10, 9, 9] {
        tui::begin_frame(f, 70, 14, "default");
        tui::set_cursor(f, 15+i, y, tui::CursorShape.Bar);
        tui::shell_popup(f, "  a\tb\n**literal**\n$HOME", 0);
        assert(f.popup_area.x == (if i == 0 { 2 } else { 16 }));
    }
    tui::begin_frame(f, 30, 9, "default");
    tui::set_cursor(f, 15, 0, tui::CursorShape.Bar);
    tui::shell_popup(f, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine", 3);
    out.clear();
    tui::snapshot(f, f.popup_area, out);
    assert(f.popup_scrollable && f.popup_pages == 1 && f.popup_area.y == 1);
    assert(find(out, "one") < 0 && find(out, "nine") >= 0);
    for width in 0..15 {
        for height in 0..10 {
            tui::begin_frame(f, width, height, "default");
            tui::hover(f, "A long message\nwith lots of lines\nand words.");
            tui::shell_popup(f, "raw\tspaces\nand words.", 0);
            tui::picker(f, pick::Table.Menu, "ab", "a\nb\nc", 0);
            tui::completion(f, "abc\nxyz", 1, "docs");
            tui::hover(f, "hi");
            tui::signature_help(f, "f()\n\nmore", "", "".len, 1, 1, 3);
            tui::prompt_suggestions(f, "quit\nwrite", 0, "doc");
            tui::info(f, "Help", "viewport limits");
            tui::workspace_trust(f, 1);
        }
    }
}

fn test_queries() {
    var idx = captures::Index {};
    let rust = captures::compile(idx, "rust");
    assert(captures::scope(idx, rust, "fn") == "keyword.function");
    assert(captures::scope(idx, rust, "mut") == "keyword.storage.modifier.mut");
    assert(captures::scope(idx, rust, "if") == "keyword.control.conditional");
    let py = captures::compile(idx, "python");
    assert(captures::scope(idx, py, "len") == "function.builtin");
    let js = captures::compile(idx, "typescript");
    assert(captures::scope(idx, js, "return") == "keyword.control.return");
    let go = captures::compile(idx, "go");
    assert(captures::scope(idx, go, "uint64") == "type.builtin");
    for name in bundle::names("runtime/queries/", "/highlights.scm") { assert(captures::compile(idx, name) >= 0); }
    assert(captures::compile(idx, "no such language") == -1 && captures::compile(idx, "no such language") == -1);
    assert(idx.rules.len > 5000);
    print("Literal captures: ", idx.rules.len);
}

fn dump_injection_aliases() {
    var labels: u8[>..] = [];
    var names: u8[>..] = [];
    read_stdin(labels);
    let config, body, found = split_once(labels, 30);
    assert(found);
    if config.len > 0 {
        var profiles = syntax::Profiles {};
        var err: u8[>..] = [];
        assert(syntax::load_profiles(profiles, config, err));
        syntax::install_profiles(profiles);
    }
    for label in split(body, 31) {
        if label.len == 0 { continue; }
        let id = ts::injection_language(label);
        names.append(if id < 0 { "?" } else { syntax::language_name(id) });
        names.push('\n');
    }
    write_stdout(names);
}

fn test_injection_aliases() {
    assert(syntax::language_name(ts::injection_language("zmarkdown.inline")) == "markdown.inline");
    assert(syntax::language_name(ts::injection_language("zjsonc")) == "jsonc");
    assert(syntax::language_name(ts::injection_language("ck")) == "chuck");
    assert(syntax::language_name(ts::injection_language("ck-x")) == "c");
    for _ in 2 {
        let hit = ts::injection_match("rust python");
        assert(hit.language == syntax::language_id("python") && hit.start == 5 && hit.length == 6);
    }
    var label: u8[>..] = [];
    for _ in 128 { label.push('z'); }
    label.append(" rust");
    let tail = ts::injection_match(label);
    assert(tail.language == syntax::language_id("rust") && tail.start == 129 && tail.length == 4);
    for i in 550 {
        label.clear();
        format(label, "zzz", i);
        assert(ts::injection_language(label) == -1);
    }
    assert(ts::labels.aliases.len == 512);
    // All bundled expressions fit one trie. The custom expressions
    // below need Unicode case folding and use the general matcher.
    assert(ts::labels.regexes.len == 0 && ts::labels.outputs.len > 0);
    assert(ts::injection_language("XYZZ") == -1);
    var profiles = syntax::Profiles {};
    var err: u8[>..] = [];
    assert(syntax::load_profiles(profiles,
        "[[language]]\nname='rust'\ninjection-regex='(?i)börk|xyzz|æ'\n[[language]]\nname='go'\ninjection-regex='(?i)börke|xyzz'\n", err));
    syntax::install_profiles(profiles);
    // The first equally long match wins. Direct IDs take priority, and
    // a reload must discard cached misses and the previous regex plans.
    assert(syntax::language_name(ts::injection_language("XYZZ")) == "rust");
    assert(syntax::language_name(ts::injection_language("BÖRKE")) == "go");
    assert(syntax::language_name(ts::injection_language("Æ")) == "rust");
    assert(ts::labels.regexes.len >= 2);
    assert(syntax::language_name(ts::injection_language("rust")) == "rust");
    let defaults = syntax::Profiles {};
    syntax::install_profiles(defaults);
    assert(ts::injection_language("XYZZ") == -1);
}

fn test_highlighting() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    let opts = tui::Options { scrolloff: 0, line_numbers: false, revision: 1, .. };
    let text: const u8[:] = "fn main() {\n  let value = 42; /* hello\n  comment */\n}\n";
    var ranges = [hx::point(2)];
    tui::begin_frame(f, 50, 5, "default");
    tui::draw_view(f, tui::screen(50, 5), vp, text, ranges, 0, "sample.rs", editor::Mode.Normal, false, true, opts);
    assert(tui::cell_at(f, 0, 0).style.fg == tui::get_style(f.theme, "keyword").fg);
    assert(tui::cell_at(f, 3, 0).style.fg == tui::get_style(f.theme, "function").fg);
    assert(tui::cell_at(f, 14, 1).style.fg == tui::get_style(f.theme, "constant.numeric").fg);
    assert(tui::cell_at(f, 5, 2).style.fg == tui::get_style(f.theme, "comment").fg);
    ranges[0] = hx::point(text.len);
    tui::begin_frame(f, 50, 5, "default");
    tui::draw_view(f, tui::screen(50, 5), vp, text, ranges, 0, "sample.rs", editor::Mode.Normal, false, true, opts);
    assert(vp.top == 2 && tui::cell_at(f, 5, 0).style.fg == tui::get_style(f.theme, "comment").fg);
}

fn test_language_text_width() {
    var config = editor::Config {};
    config.text_width = 22;
    config.view.soft_wrap = true;
    config.view.wrap_at_text_width = true;
    var doc = editor::Document {};
    var err: u8[>..] = [];
    for width in [0, 12, 100000, -1] {
        var profiles = syntax::Profiles {};
        if width >= 0 {
            var source: u8[>..] = [];
            format(source, "[[language]]\nname='rust'\ntext-width=", width, "\nindent=[8,'abc']");
            assert(syntax::load_profiles(profiles, source, err));
        }
        syntax::install_profiles(profiles);
        editor::set_language(doc, syntax::language_id("rust"));
        let opts = editor::display_options(config, doc);
        let expected = if width < 0 { 22 } else { width };
        assert(opts.text_width == expected && tui::wraps(40, opts) == (expected > 10));
        var preview = config.view;
        preview.text_width = config.text_width;
        tui::disk_preview_options(preview, "/example.rs", "abc");
        assert(preview.text_width == expected);
        if width >= 0 { assert(opts.indent_width == 8 && preview.indent_width == 8); }
    }
}

fn test_language_rulers() {
    var f = tui::Frame {};
    var data: u8[>..] = [];
    var err: u8[>..] = [];
    var config = tui::Options {};
    assert(tui::view_option(config, data, tui::Setting.GuttersLayout, tui::Access.Set, "[]", err));
    assert(tui::view_option(config, data, tui::Setting.Rulers, tui::Access.Set, "[7]", err));
    let language = syntax::language_id("rust");
    let primary = [hx::point(0)];
    for pass in 3 {
        var source: u8[>..] = [];
        var profiles = syntax::Profiles {};
        if pass < 2 {
            source.append("[[language]]\nname='rust'\nrulers=[");
            if pass == 0 {
                for _ in 300 { source.append("65535,"); }
                source.append("0x10,0x101");
            }
            source.push(']');
            assert(syntax::load_profiles(profiles, source, err));
        }
        syntax::install_profiles(profiles);
        var opts = config;
        editor::language_options(opts, language, data);
        var view = tui::Viewport {};
        tui::begin_frame(f, 280, 6, "default");
        tui::draw_view(f, f.bounds, view, "text", primary, 0, "a", editor::Mode.Normal, false, true, opts);
        let style = tui::patch(f.background, tui::get_style(f.theme, "ui.virtual.ruler"));
        assert((tui::cell_at(f, 15, 2).style == style) == (pass == 0));
        assert((tui::cell_at(f, 256, 2).style == style) == (pass == 0));
        // Explicit [] hides the editor's ruler. Removing the override
        // altogether during a reload restores it.
        assert((tui::cell_at(f, 6, 2).style == style) == (pass == 2));
    }
}

fn test_large_indicator() {
    var data: u8[>..] = [];
    var f = tui::Frame {};
    var config = tui::Options { soft_wrap: true, .. };
    var out: u8[>..] = [];
    var global: u8[>..] = [];
    var text: u8[>..] = [];
    for _ in 66 { global.push('G'); }
    global.append("END");
    for _ in 128 { text.push('x'); }
    text.append("tail");

    assert(tui::view_option(config, data, tui::Setting.GuttersLayout, tui::Access.Set, "[]", out));
    assert(tui::view_option(config, data, tui::Setting.SoftWrapWrapIndicator, tui::Access.Set, global, out));
    assert(tui::view_option(config, data, tui::Setting.SoftWrapWrapIndicator, tui::Access.Get, "", out));
    assert(out == global);
    tui::frame_layout(f, config.layout, data);
    let primary = [hx::point(0)];
    let rust = syntax::language_id("rust");
    var local: u8[>..] = [];
    for _ in 68 { local.push('L'); }
    for i in 4 {
        var opts = config;
        var view = tui::Viewport {};
        var profiles = syntax::Profiles {};
        var err: u8[>..] = [];
        var source: u8[>..] = [];
        if i == 1 || i == 2 {
            format(source, "[[language]]\nname='rust'\nsoft-wrap.wrap-indicator='", local, "'\n");
            assert(syntax::load_profiles(profiles, source, err));
        }
        syntax::install_profiles(profiles);
        editor::language_options(opts, rust, data);
        let marker = if i == 1 || i == 2 { local[..] } else { global[..] };
        assert(tui::marker_width(opts, 0) == marker.len);
        tui::begin_frame(f, 128, 6, "default");
        tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
        out.clear();
        tui::snapshot(f, tui::rect(0, 1, 128, 1), out);
        assert(starts_with(out, marker) && find(out, "tail") == marker.len);
        if i == 1 { local.clear(); local.append("->"); }
    }
}

fn test_large_layout() {
    var data: u8[>..] = [];
    var f = tui::Frame {};
    var opts = tui::Options {};
    var out: u8[>..] = [];
    var left: u8[>..] = ['['];
    var gutters: u8[>..] = ['['];
    var rulers: u8[>..] = [];
    var normal: u8[>..] = [];
    for _ in 70 {
        left.append("'register',");
        gutters.append("'spacer',");
        rulers.append("500,");
        normal.push('N');
    }
    left.append("'mode']");
    gutters.append("'line-numbers']");
    rulers.append("13");
    normal.append("END");
    // Install in reverse offset order to exercise the neighboring spans.
    assert(tui::view_option(opts, data, tui::Setting.Rulers, tui::Access.Set, rulers, out));
    assert(tui::view_option(opts, data, tui::Setting.GuttersLayout, tui::Access.Set, gutters, out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineModeNormal, tui::Access.Set, normal, out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineLeft, tui::Access.Set, left, out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineRight, tui::Access.Set, "[]", out));
    assert(tui::gutter_width(8, false, 80, opts) == 73);
    assert(tui::gutter_width(8, false, 70, opts) == 0);
    for pass in 3 {
        tui::frame_layout(f, opts.layout, data);
        tui::begin_frame(f, 140, 6, "default");
        var view = tui::Viewport {};
        let primary = [hx::point(0)];
        tui::draw_view(f, f.bounds, view, "First\nSecond", primary, 0, "a", editor::Mode.Normal, false, true, opts);
        out.clear();
        tui::snapshot(f, tui::rect(0, 0, 140, 1), out);
        assert(find(out, "First") == 73);
        out.clear();
        tui::snapshot(f, tui::rect(0, 5, 140, 1), out);
        if pass < 2 { assert(find(out, "END") == 71); }
        else { assert(starts_with(out, " NOR ")); }
        let style = tui::patch(f.background, tui::get_style(f.theme, "ui.virtual.ruler"));
        assert(tui::cell_at(f, 85, 3).style == style);
        if pass == 1 {
            assert(tui::view_option(opts, data, tui::Setting.StatuslineLeft, tui::Access.Set, "['mode']", out));
            assert(tui::view_option(opts, data, tui::Setting.StatuslineModeNormal, tui::Access.Set, "NOR", out));
        }
    }
    assert(tui::view_option(opts, data, tui::Setting.Rulers, tui::Access.Set, "[]", out));
    assert(tui::view_option(opts, data, tui::Setting.GuttersLayout, tui::Access.Set, "[]", out));
    tui::frame_layout(f, opts.layout, data);
    assert(data.len == 0 && f.layout_bytes.len == 0);
}

fn test_selection_length() {
    var seed = rng { s: 74043 };
    var text: u8[>..] = [];
    var gaps: i64[>..] = [0];
    for _ in 300 {
        for piece in ["密", "é", "a", "𐐷", "e", "́", "👩", "‍", "💻", "\r", "\n", "\t"] {
            text.append(piece);
            gaps.push(text.len);
        }
    }
    var length = tui::SelectionLength {};
    for _ in 1000 {
        let first = rand_int(seed, gaps.len);
        let last = first + rand_int(seed, gaps.len-first);
        assert(tui::selected_length(length, text, gaps[first], gaps[last]) == last-first);
        if last+1 < gaps.len {
            assert(tui::selected_length(length, text, gaps[first], gaps[last+1]) == last-first+1);
        }
        if first > 0 {
            assert(tui::selected_length(length, text, gaps[first-1], gaps[last]) == last-first+1);
        }
    }

    // Same-size edits, reversed selections, repeated elements within a
    // frame, and an unversioned redraw with different content.
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var opts = tui::Options {};
    opts.status.left = [14, 14];
    opts.status.right = [];
    var out: u8[>..] = [];
    for sample, i in ["猫a", "abcd", "éé", "😀"] {
        opts.revision = if i < 2 { 83000+i } else { -1 };
        let r = if i%2 == 0 { hx::range(0, 4) } else { hx::range(4, 0) };
        tui::begin_frame(f, 50, 5, "default");
        tui::draw_view(f, f.bounds, vp, sample, [r], 0, "", editor::Mode.Normal, false, true, opts);
        out.clear();
        tui::snapshot(f, tui::rect(0, 4, 50, 1), out);
        if i == 1 { assert(starts_with(out, " 4 chars  4 chars ")); }
        else if i == 3 { assert(starts_with(out, " 1 char  1 char ")); }
        else { assert(starts_with(out, " 2 chars  2 chars ")); }
    }
}

fn test_status_config() {
    var length = tui::SelectionLength {};
    var data: u8[>..] = [];
    var f = tui::Frame {};
    var opts = tui::Options { branch: "main", encoding: "UTF-16", crlf: true, language: syntax::language_id("rust"), .. };
    var out: u8[>..] = [];
    assert(tui::view_option(opts, data, tui::Setting.StatuslineLeft, tui::Access.Get, "", out));
    assert(out == "[\"mode\", \"spinner\", \"file-name\", \"read-only-indicator\", \"file-modification-indicator\"]");
    out.clear();
    assert(tui::view_option(opts, data, tui::Setting.StatuslineLeft, tui::Access.Set, "['mode','file-base-name','separator','version-control']", out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineSeparator, tui::Access.Set, "╎", out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineModeNormal, tui::Access.Set, "NORMAL", out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineRight, tui::Access.Set, "['file-line-ending','file-type','file-encoding','position-percentage']", out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineCenter, tui::Access.Set, "['primary-selection-length']", out));
    assert(!tui::view_option(opts, data, tui::Setting.StatuslineRight, tui::Access.Set, "['invalid']", out));
    assert(tui::view_option(opts, data, tui::Setting.StatuslineLeft, tui::Access.Get, "", out));
    assert(out == "[\"mode\", \"file-base-name\", \"separator\", \"version-control\"]");
    out.clear();
    tui::begin_frame(f, 90, 3, "default");
    tui::statusline(f, length, tui::rect(0, 0, 90, 1),
                    tui::StatusContext { "src/lib.rs", editor::Mode.Normal, false, true, 2, 4, 1, 0, 6, "猫a", 0, 4, .. }, opts);
    tui::snapshot(f, tui::rect(0, 0, 90, 1), out);
    assert(starts_with(out, " NORMAL  lib.rs ╎main"));
    assert(find(out, "2 chars") > 30 && ends_with(out, " CRLF  rust  UTF-16 50%"));
    out.clear();
    tui::statusline(f, length, tui::rect(0, 1, 35, 1),
                    tui::StatusContext { "src/lib.rs", editor::Mode.Normal, false, false, 2, 4, 1, 0, 6, "猫a", 0, 4, .. }, opts);
    tui::snapshot(f, tui::rect(0, 1, 35, 1), out);
    assert(find(out, "2 chars") < 0 && find(out, "NORMAL") < 0 && ends_with(out, " UTF-16 50%"));
    out.clear();
    assert(tui::view_option(opts, data, tui::Setting.StatuslineLeft, tui::Access.Set, "['file-modification-indicator','version-control','spacer','spinner']", out));
    opts.encoding = "utf-16le";
    opts.spinner_ms = 80;
    tui::statusline(f, length, tui::rect(0, 2, 90, 1),
                    tui::StatusContext { "src/lib.rs", editor::Mode.Normal, true, true, 2, 4, 1, 0, 6, "猫a", 0, 4, .. }, opts);
    tui::snapshot(f, tui::rect(0, 2, 90, 1), out);
    assert(starts_with(out, "[+]main ⣽") && ends_with(out, " UTF-16LE 50%"));

    // Visible diagnostics can be a short slice of a much larger report.
    // The following pane, with no supplied counts, must count its own.
    out.clear();
    assert(tui::view_option(opts, data, tui::Setting.StatuslineLeft, tui::Access.Set, "['diagnostics']", out));
    tui::begin_frame(f, 90, 3, "default");
    tui::diagnostic(f, 0, 0, 1, 1);
    tui::diagnostic_counts(f, [416, 32, 8, 2]);
    tui::statusline(f, length, tui::rect(0, 0, 90, 1), tui::StatusContext { "a", editor::Mode.Normal, false, true, 0, 0, .. }, opts);
    tui::snapshot(f, tui::rect(0, 0, 90, 1), out);
    assert(starts_with(out, "● 32 ● 416 "));
    out.clear();
    tui::begin_frame(f, 90, 3, "default");
    tui::diagnostic(f, 0, 0, 1, 2);
    tui::statusline(f, length, tui::rect(0, 0, 90, 1), tui::StatusContext { "b", editor::Mode.Normal, false, false, 0, 0, .. }, opts);
    tui::snapshot(f, tui::rect(0, 0, 90, 1), out);
    assert(starts_with(out, "● 1    "));
}

fn test_highlight_cache() {
    var f = tui::Frame {};
    tui::begin_frame(f, 90, 25, "default");
    var marks: tui::Highlight[>..] = [];
    var out: tui::Highlight[>..] = [];
    for i in 200 {
        marks.clear();
        // Include valid empty entries and differently sized overlapping moves.
        for j in i%7 { marks.push(tui::Highlight { start: j, end: i+j, style: f.base, .. }); }
        tui::cache_highlights(f.native_cache, i, syntax::language_id("rust"), 100, 200, false, marks);
        for older in max(0, i-3)..i+1 {
            out.clear();
            assert(tui::cached_highlights(f.native_cache, older, syntax::language_id("rust"), 100, 200, false, out));
            assert(out.len == older%7);
            for span, j in out { assert(span.start == j && span.end == older+j); }
        }
        assert(!tui::cached_highlights(f.native_cache, i, syntax::language_id("rust"), 100, 200, true, out));
        assert(!tui::cached_highlights(f.native_cache, i, syntax::language_id("go"), 100, 200, false, out));
        assert(!tui::cached_highlights(f.native_cache, i, syntax::language_id("rust"), 100, 201, false, out));
        out.clear();
        assert(tui::cached_highlights(f.native_cache, i, syntax::language_id("rust"), 102, 150, false, out));
        assert(out.len == clamp(i+i%7-103, 0, i%7));
        assert(!tui::cached_highlights(f.native_cache, i-4, syntax::language_id("rust"), 100, 200, false, out));
    }
    assert(tui::cached_highlights(f.native_cache, 196, syntax::language_id("rust"), 100, 200, false, out));
    tui::cache_highlights(f.native_cache, 200, syntax::language_id("rust"), 100, 200, false, marks);
    assert(!tui::cached_highlights(f.native_cache, 197, syntax::language_id("rust"), 100, 200, false, out));
    assert(tui::cached_highlights(f.native_cache, 196, syntax::language_id("rust"), 100, 200, false, out));
    tui::begin_frame(f, 90, 25, "base16_default");
    assert(f.native_cache.spans.len == 0 && f.native_cache.clock == 0);
}

fn test_long_lines() {
    var f = tui::Frame {};
    var text: u8[>..] = [];
    text.append("\"wide\t界");
    for _ in 5000 { text.append("=2+"); }
    let at = text.len;
    text.append("界!\"\r\nnext\n");
    let opts = tui::Options { language: tui::GOOSE_LANGUAGE, revision: 600, .. };
    hx::index_lines(text, opts.revision);
    var view = tui::Viewport {};
    for offset in [0, -5, 0, -3000, 0] {
        let pos = at+offset;
        let selection: hx::Range[1] = [hx::range(pos, pos)];
        tui::begin_frame(f, 80, 8, "default");
        tui::draw_view(f, f.bounds, view, text, selection, 0, "giant.goose", editor::Mode.Normal, false, true, opts);
        assert(view.cache.horizontal.byte > 0 && view.cache.end == at+5);
        assert(view.cache.visual_column == hx::visual_col(text, pos, 4));
        assert(view.cache.raw_column == hx::raw_col(text, pos));
        assert(tui::source_byte(f, f.cursor.x, f.cursor.y) == pos);
        assert(tui::cell_at(f, f.cursor.x-1, f.cursor.y).style == tui::themed(f, "string"));
        assert(f.native_cache.spans.len < 50);
    }
    text.clear();
    text.append("/*\n");
    for _ in 3000 { text.append("const a = 1;\n"); }
    text.append("*/\n");
    for i in 8 {
        if i > 0 && i < 7 {
            let at = if i == 6 { 0 } else { text.len-2 };
            text[at] = if i == 6 { ' ' } else { 'a'+(i as u8) };
            ts::advance_document(699+i, 700+i, text.len, text.len, at, text.len-at-1);
        }
        // An untracked replacement invalidates the whole checkpoint list.
        if i == 7 { text[0] = '/'; }
        let first = hx::line_pos(text, 2900-100*i);
        var cache = tui::LineCache {};
        let config = tui::Options { language: tui::GOOSE_LANGUAGE, revision: 700+i, .. };
        tui::begin_frame(f, 80, 8, "default");
        tui::highlight_document(f, "a.goose", text, first, first+12, cache, config, false);
        assert(f.lexical_points.len > 0 && f.syntax_spans.len > 0);
        let comment = tui::get_style(f.theme, "comment.block");
        assert((f.syntax_spans[0].style == comment) == (i != 6));
    }
}

fn test_lexical_edits() {
    var f = tui::Frame {};
    var state = tui::LexicalState {};
    var pos = 0;
    let size = 160*1024*1024;
    var at = tui::lexical_restore(f, size, syntax::language_id("rust"), 800, size, pos, state);
    while at < size {
        at = tui::lexical_record(f, at, tui::LexicalState { bracket_depth: at, .. });
    }
    assert(f.lexical_points.len <= tui::LEXICAL_POINTS);
    assert(f.lexical_stride > tui::LEXICAL_STRIDE);
    let last = f.lexical_points[f.lexical_points.len-1].byte;
    assert(last > size-2*f.lexical_stride);

    // Skip several redraws and an edit in another document. The
    // earliest modified byte is exactly on a checkpoint.
    let first = f.lexical_points[f.lexical_points.len/2].byte;
    ts::advance_document(800, 801, size, size+1, last, size-last);
    ts::advance_document(750, 802, 900, 896, 8, 2);
    ts::advance_document(801, 803, size+1, size+5, first, size+1-first);
    ts::advance_document(803, 804, size+5, size+2, last, 0);
    assert(ts::unchanged_prefix(800, 804, size, size+2) == first);
    assert(ts::unchanged_prefix(800, 804, size-1, size+2) < 0);
    assert(ts::unchanged_prefix(800, 804, size, size+1) < 0);
    assert(ts::unchanged_prefix(750, 804, 900, size+2) < 0);
    let _ = tui::lexical_restore(f, size+2, syntax::language_id("rust"), 804, size, pos, state);
    assert(pos == first && state.bracket_depth == first);
    assert(f.lexical_points[f.lexical_points.len-1].byte == first);
    // Expired links and changes of language must never leak old state.
    for i in ts::RECENT_EDITS+1 { ts::advance_document(804+i, 805+i, size+2, size+2, last, 0); }
    pos = 0;
    let _ = tui::lexical_restore(f, size+2, syntax::language_id("rust"), 805+ts::RECENT_EDITS, size, pos, state);
    assert(pos == 0 && f.lexical_points.len == 0 && f.lexical_stride == tui::LEXICAL_STRIDE);
    let _ = tui::lexical_record(f, first, state);
    let _ = tui::lexical_restore(f, size+2, syntax::language_id("python"), 805+ts::RECENT_EDITS, size, pos, state);
    assert(pos == 0 && f.lexical_points.len == 0);
    ts::invalidate();
    assert(ts::edit_count == 0);
}

fn test_markdown_syntax() {
    var f = tui::Frame {};
    tui::begin_frame(f, 90, 30, "default");
    var doc = tui::Markdown {};
    tui::render_markdown(f, doc, "# Sample\n~~~rust,no_run\nfn sample() {}\n~~~\nEnd");
    assert(doc.code.len == 1 && doc.text == "Sample\n\nfn sample() {}\n\nEnd");
    let at = find(doc.text, "sample");
    var cursor = tui::OverlayCursor {};
    let style = tui::overlay_at(cursor, doc.spans, at);
    assert(style.fg == tui::get_style(f.theme, "function").fg);
    assert(f.syntax_spans.len == 0);
    tui::render_markdown(f, doc, "~~~goose\nfn sample() {}\n~~~\n~~~python\ndef x(): pass\n~~~");
    assert(doc.code.len == 2 && doc.spans.len > 4);
    // A second example must not change the first one's syntax colors
    // or evict the editor's visible document highlights.
    var single = tui::Markdown {};
    tui::render_markdown(f, single, "~~~rust\nfn a(x: usize) -> usize { x * 2 }\n~~~");
    let before = f.native_cache.clock;
    tui::render_markdown(f, doc, "~~~rust\nfn a(x: usize) -> usize { x * 2 }\n~~~\n~~~python\ndef x(): pass\n~~~");
    assert(starts_with(doc.text, single.text) && before == f.native_cache.clock);
    var standalone = tui::OverlayCursor {};
    var combined = tui::OverlayCursor {};
    for pos in single.text.len {
        assert(tui::overlay_at(standalone, single.spans, pos) == tui::overlay_at(combined, doc.spans, pos));
    }
    // This palette colors unparsed code green. Native code uses the
    // ordinary text color for punctuation with no themed capture.
    tui::begin_frame(f, 90, 30, "base16_terminal");
    tui::render_markdown(f, doc, "~~~rust\nfn sample() {}\n~~~");
    var code_cursor = tui::OverlayCursor {};
    let paren = tui::overlay_at(code_cursor, doc.spans, find(doc.text, "("));
    let scope = if ts::available("rust") { "ui.text" } else { "markup.raw.inline" };
    assert(paren.fg == tui::get_style(f.theme, scope).fg);
    // The full unescaped label controls syntax. Color previews consult
    // only the first whitespace-delimited word, retaining punctuation.
    tui::parse_markdown(doc, f.theme, "~~~r&#117;st,no_run\nx\n~~~\n~~~js\nx\n~~~\n~~~RUST\nx\n~~~\n~~~rust python\nx\n~~~");
    assert(doc.code.len == 4);
    assert(doc.code[0].language_id == syntax::language_id("rust"));
    assert(doc.code[1].language_id == syntax::language_id("javascript"));
    assert(doc.code[2].language_id == (if ts::available("r") { syntax::language_id("r") } else { -1 }));
    assert(doc.code[3].language_id == (if ts::available("python") { syntax::language_id("python") } else { -1 }));
    tui::parse_markdown(doc, f.theme, "~~~Css options\nx { color: #abc }\n~~~\n~~~css,options\ny { color: #abc }\n~~~", true, false);
    assert(doc.text == "x { color: ■ #abc }\n\ny { color: #abc }");
}

fn test_example_pressure() {
    if !ts::available("python") || !ts::available("rust") { return; }
    ts::shutdown();
    defer { ts::shutdown(); }
    // Five active buffers leave one slot for both example languages.
    // Each new example may replace the previous transient tree.
    let source = "def x(): pass\n";
    var marks: ts::Mark[>..] = [];
    for i in ts::MAX_PARSERS-1 {
        let revision = 71000+i;
        ts::bind_document(i, revision);
        assert(ts::highlights("python", source, 0, source.len, revision, 0, marks));
    }
    var f = tui::Frame {};
    tui::begin_frame(f, 90, 25, "default");
    var page = tui::Markdown {};
    tui::render_markdown(f, page, "~~~rust\nfn sample() {}\n~~~\n~~~python\ndef x(): pass\n~~~");
    var active = 0;
    var preview = 0;
    for &p in ts::parsers {
        if p.handle <= 0 { continue; }
        if p.role == ts::DOCUMENT && p.document >= 0 { active += 1; }
        if p.role == ts::TRANSIENT { preview += 1; }
    }
    assert(active == ts::MAX_PARSERS-1 && preview == 1);
}

fn test_diagnostic_options() {
    var layout: u8[>..] = [];
    var opts = tui::Options {};
    var out: u8[>..] = [];
    assert(tui::view_option(opts, layout, tui::Setting.InlineDiagnosticsCursorLine, tui::Access.Get, "", out));
    assert(out == "warning");
    out.clear();
    assert(tui::view_option(opts, layout, tui::Setting.InlineDiagnosticsOtherLines, tui::Access.Get, "", out));
    assert(out == "disable");
    assert(tui::view_option(opts, layout, tui::Setting.InlineDiagnosticsMinDiagnosticWidth, tui::Access.Set, "8", out));
    assert(tui::view_option(opts, layout, tui::Setting.InlineDiagnosticsMaxWrap, tui::Access.Set, "7", out));
    opts.diagnostics.max_diagnostics = 4;
    assert(tui::view_option(opts, layout, tui::Setting.InlineDiagnosticsPrefixLen, tui::Access.Set, "3", out));
    assert(tui::view_option(opts, layout, tui::Setting.EndOfLineDiagnostics, tui::Access.Set, "info", out));
    assert(!tui::view_option(opts, layout, tui::Setting.InlineDiagnosticsCursorLine, tui::Access.Set, "note", out));
    assert(opts.diagnostics.end_of_line == 3 && opts.diagnostics.min_diagnostic_width == 8);
    assert(opts.diagnostics.max_wrap == 7 && opts.diagnostics.max_diagnostics == 4);
    assert(opts.diagnostics.prefix_len == 3 && opts.diagnostics.cursor_line == 2);
}

fn test_diagnostic_delay() {
    var f = tui::Frame {};
    var view = tui::Viewport {};
    assert(!tui::cursor_diagnostics(f, view, 10, 2, 100));
    assert(!tui::cursor_diagnostics(f, view, 10, 2, 350000099));
    assert(tui::cursor_diagnostics(f, view, 10, 2, 350000100));
    assert(!tui::cursor_diagnostics(f, view, 10, 3, 400000000));
    assert(!tui::cursor_diagnostics(f, view, 20, 3, 800000000));
    assert(tui::diagnostic_timeout(f) == -1);
    var out: u8[>..] = [];
    let opts = tui::Options { line_numbers: false, diagnostic_view: 21, revision: 621, .. };
    let text = "a\nZ";
    let primary = [hx::point(0)];
    for pass in 4 {
        tui::begin_frame(f, 70, 12, "default");
        tui::diagnostic(f, 0, 0, 1, 2, "warning");
        tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
        out.clear();
        tui::snapshot(f, f.bounds, out);
        assert(f.render_hits == (pass+1)/2);
        if pass < 2 {
            assert(find(out, "a  warning") == 0 && find(out, "└─") < 0);
            assert(f.diagnostic_tick == f.diagnostic_due && f.diagnostic_due >= 0);
            if pass == 1 { view.diagnostic.due = 0; }
        } else {
            assert(find(out, "└─warning") > 0 && tui::diagnostic_timeout(f) == -1);
        }
    }
}

fn test_split_diagnostic_delay() {
    let text = "a\nZ";
    let primary = [hx::point(0)];
    var f = tui::Frame {};
    var left = tui::Viewport {};
    var right = tui::Viewport {};
    var opts = tui::Options { line_numbers: false, revision: 620, .. };
    let first = clock_ns()+5000000000;
    let second = first+1000000000;
    left.diagnostic = tui::DiagnosticClock { view: 10, line: 0, due: first, .. };
    right.diagnostic = tui::DiagnosticClock { view: 20, line: 0, due: second, .. };
    for pass in 5 {
        tui::begin_frame(f, 126, 8, "default");
        if pass == 2 { left.diagnostic.due = 0; }
        if pass == 4 { tui::show_diagnostic_now(right, 20, 0, 0); }
        opts.diagnostic_pause = pass == 3;
        opts.diagnostic_view = 10;
        tui::diagnostic(f, 0, 0, 1, 2, "left report");
        tui::draw_view(f, tui::rect(0, 0, 62, 8), left, text, primary, 0, "a", editor::Mode.Normal, false, false, opts);
        opts.diagnostic_view = 20;
        tui::diagnostic(f, 0, 0, 1, 2, "right report");
        tui::draw_view(f, tui::rect(63, 0, 63, 8), right, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
        // A replayed inactive pane must also contribute its own deadline.
        if pass == 1 { assert(f.render_hits == 2); }
        assert(f.diagnostic_tick == (if pass < 2 { first } else if pass == 2 { second } else { -1 }));
        assert(tui::virtual_row(f, 1, 1) == (pass == 2 || pass == 4));
        assert(tui::virtual_row(f, 64, 1) == (pass == 4));
    }
    // Insert mode pauses only display. A movement made in Insert is
    // observed on the first frame after leaving it.
    assert(!tui::cursor_diagnostics(f, right, 20, 1, second, true));
    assert(right.diagnostic.line == 0 && f.diagnostic_due == -1);
    assert(!tui::cursor_diagnostics(f, right, 20, 1, second+12));
    assert(right.diagnostic.due == second+350000012);
    assert(!tui::cursor_diagnostics(f, right, 20, 1, second+123, false, 1));
    assert(right.diagnostic.due == second+350000123);
    assert(tui::cursor_diagnostics(f, right, 20, 1, second+400000000, false, 2));
    assert(right.diagnostic.due == second+350000123);
}

fn test_annotated_motion() {
    let text = "a\nb\nc\nd\ne\n";
    let bytes = [0, 1, 2, 4, 5, 5, 6, 7, 8, 10];
    let offsets = [0, 1, 0, 0, 1, 2, 0, 1, 0, 0];
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var opts = tui::Options { scrolloff: 1, line_numbers: false, revision: 625, .. };
    opts.diagnostics.min_diagnostic_width = 8;
    opts.diagnostics.other_lines = 2;
    tui::begin_frame(f, 50, 7, "default");
    tui::diagnostic(f, 0, 0, 1, 1, "first");
    tui::diagnostic(f, 2, 4, 5, 2, "second\ncontinued");
    tui::diagnostic(f, 3, 6, 7, 1, "last");
    tui::draw_view(f, f.bounds, vp, text, [hx::point(0)], 0, "a", editor::Mode.Normal, false, true, opts);
    assert(tui::has_annotations(vp, opts));
    for byte, i in bytes {
        var top = vp;
        tui::scroll_rows(text, top, opts, i);
        assert(top.virtual_offset == offsets[i]);
        assert(tui::viewport_line(text, top, opts, 0, 0) == byte);
        for expected, j in bytes {
            let target = tui::visual_offset(text, top, opts, j-i);
            assert(target.byte == expected && target.moved == j-i);
            assert(target.virtual_offset == offsets[j]);
        }
    }
    assert(tui::scroll_boundary(text, vp, opts, 1, true) == 2);
    assert(tui::scroll_boundary(text, vp, opts, 1, false) == 1);
    // Visual cursor motion ignores all-virtual rows, while positioning
    // the viewport preserves offsets even within a multiline annotation.
    let moved = tui::move_visual(text, hx::point(0), 3, false, vp, opts);
    assert(hx::cursor(text, moved) == 6);
    tui::align_view(text, vp, opts, 8, 3);
    assert(vp.top == 2 && vp.virtual_offset == 2);
    assert(tui::follow_annotations(text, vp, opts, 8, 4));
    assert(vp.top == 2 && vp.virtual_offset == 2);
    opts.revision += 1;
    assert(!tui::has_annotations(vp, opts));
    assert(!tui::follow_annotations(text, vp, opts, 8, 4));
}

fn test_annotated_splits() {
    let text = "abcd\nefgh\nijkl\nmnop\n";
    let primary = [hx::point(0)];
    var f = tui::Frame {};
    var left = tui::Viewport {};
    var right = tui::Viewport {};
    var opts = tui::Options { scrolloff: 0, line_numbers: false, revision: 434, .. };
    opts.diagnostics.min_diagnostic_width = 8;
    opts.diagnostics.cursor_line = 2;
    opts.diagnostics.other_lines = 2;
    for pass in 3 {
        tui::begin_frame(f, 80, 8, "default");
        opts.diagnostic_view = 1;
        opts.follow_cursor = false;
        tui::diagnostic(f, 0, 0, 1, 1, "first");
        tui::inlay(f, 1, if pass < 2 { "label:" } else { "x" });
        tui::draw_view(f, tui::rect(0, 0, 39, 8), left, text, primary, 0, "a", editor::Mode.Normal, false, false, opts);
        opts.diagnostic_view = 2;
        opts.follow_cursor = true;
        tui::diagnostic(f, 1, 5, 6, 1, "second\ncontinued");
        tui::inlay(f, 2, "type");
        tui::draw_view(f, tui::rect(40, 0, 40, 8), right, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
        if pass == 1 { assert(f.render_hits == 2); }
        // The panes share a revision but have different hints and reports.
        // Batched drag and release events resolve without a fresh frame.
        assert(!tui::has_annotations(left, opts));
        opts.diagnostic_view = -1;
        assert(tui::has_annotations(left, opts) && tui::has_annotations(right, opts));
        assert(tui::viewport_line(text, left, opts, 1, 2, [], false, true) == -1);
        assert(tui::viewport_line(text, right, opts, 1, 2, [], false, true) == 7);
        assert(tui::viewport_line(text, left, opts, 0, 3) == (if pass < 2 { 0 } else { 2 }));
        assert(tui::viewport_line(text, right, opts, 0, 3) == 1);
        var moved = left;
        tui::scroll_rows(text, moved, opts, 3);
        assert(moved.top == 2 && moved.virtual_offset == 0);
        moved = right;
        tui::scroll_rows(text, moved, opts, 3);
        assert(moved.top == 1 && moved.virtual_offset == 2);
    }
    // Keep using one pane while older entries cycle out of the cache.
    for i in 20 {
        var transient = tui::Viewport { width: 40, height: 7, .. };
        opts.diagnostic_view = 3+i;
        tui::begin_frame(f, 40, 8, "default");
        tui::diagnostic(f, 0, 0, 1, 2, "temporary");
        tui::inlay(f, 3, "hint");
        tui::bind_annotations(f, transient, opts, 0, true);
        tui::touch_annotations(right, 0, true);
    }
    opts.diagnostic_view = -1;
    assert(!tui::has_annotations(left, opts) && tui::has_annotations(right, opts));
    assert(tui::viewport_line(text, right, opts, 0, 3) == 1);
    assert(tui::viewport_line(text, right, opts, 3, 2, [], false, true) == -1);
}

fn test_jump_labels() {
    let text = "os hi 日本 end done";
    let targets = [hx::range(3, 5), hx::range(6, 12)];
    let alphabet: i64[2] = [0x7532, 0x4e59];
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    var opts = tui::Options { scrolloff: 0, line_numbers: false, .. };
    opts.revision = 8161;
    tui::begin_frame(f, 50, 5, "default");
    tui::set_style(f.theme, "ui.virtual.jump-label", tui::Style { fg: 0xaaffdd, .. });
    tui::set_style(f.theme, "ui.selection.primary", tui::Style { bg: 0x112233, .. });
    tui::jump_labels(f, text, targets, alphabet);
    // Both inline hints and labels exist at byte 3. The label replaces
    // the original grapheme, after all ordinary hints at that byte.
    tui::inlay(f, 3, "+");
    tui::draw_view(f, f.bounds, vp, text, [hx::range(3, 14)], 0, "", editor::Mode.Normal, false, true, opts);
    tui::snapshot(f, tui::rect(0, 0, 17, 1), out);
    assert(out == "os +甲甲 甲乙 end");
    assert(tui::cell_at(f, 4, 0).style.fg == 0xaaffdd);
    assert(tui::cell_at(f, 4, 0).style.bg == 0x112233);
    assert(tui::source_byte(f, 3, 0) == 2 && tui::source_byte(f, 5, 0) == 3);
    assert(tui::source_byte(f, 6, 0) == 4 && tui::source_byte(f, 12, 0) == 9);
    assert(f.cursor.x == 14 && tui::viewport_line(text, vp, opts, 0, 14) == 13);
    assert(tui::viewport_line(text, vp, opts, 0, 5) == 3);
    tui::remove_jump_labels(vp);
    assert(tui::viewport_line(text, vp, opts, 0, 5) == 4);
    assert(tui::viewport_line(text, vp, opts, 0, 12) == 13);

    // Narrow labels shrink the line before soft wrapping. After the
    // second key the source widths must be restored on the same revision.
    let wide = "aa 日本 cc dd";
    opts.revision += 1;
    opts.soft_wrap = true;
    vp = tui::Viewport {};
    for pass in 2 {
        tui::begin_frame(f, 12, 6, "default");
        if pass == 0 { tui::jump_labels(f, wide, [hx::range(3, 9)], ['q']); }
        tui::draw_view(f, f.bounds, vp, wide, [hx::point(14)], 0, "", editor::Mode.Normal, false, true, opts);
        assert(f.cursor.y == pass);
        if pass == 0 {
            out.clear();
            tui::snapshot(f, tui::rect(0, 0, 11, 1), out);
            assert(out == "aa qq cc dd");
            assert(f.cursor.x == 10 && tui::source_byte(f, 4, 0) == 6);
            tui::remove_jump_labels(vp);
            assert(!tui::has_annotations(vp, opts));
        }
    }
}

fn test_inline_hints() {
    var f = tui::Frame {};
    var view = tui::Viewport {};
    var out: u8[>..] = [];
    var opts = tui::Options { scrolloff: 0, line_numbers: false, .. };
    opts.revision = 816;
    let text = "abcdEF\nZ";
    let primary = [hx::point(4)];
    tui::begin_frame(f, 50, 5, "default");
    tui::set_style(f.theme, "ui.virtual.inlay-hint.type", tui::Style { fg: 0x00eeff, .. });
    tui::set_style(f.theme, "ui.virtual.inlay-hint.parameter", tui::Style { fg: 0xfedcba, .. });
    tui::set_style(f.theme, "ui.virtual.inlay-hint", tui::Style { fg: 0x99cc33, .. });
    tui::inlay(f, 4, " ", tui::INHERIT, -1);
    tui::inlay(f, 4, "Ty", tui::INHERIT, 1);
    tui::inlay(f, 4, "arg:", tui::INHERIT, 2);
    tui::inlay(f, 4, "etc");
    tui::draw_view(f, f.bounds, view, text, primary, 0, "", editor::Mode.Normal, false, true, opts);
    tui::snapshot(f, tui::rect(0, 0, 16, 1), out);
    assert(out == "abcd Tyarg:etcEF");
    assert(tui::cell_at(f, 5, 0).style.fg == 0x00eeff);
    assert(tui::cell_at(f, 7, 0).style.fg == 0xfedcba);
    assert(tui::cell_at(f, 11, 0).style.fg == 0x99cc33);
    for x in 4..14 { assert(tui::source_byte(f, x, 0) == 3); }
    assert(f.cursor.x == 14 && tui::source_byte(f, 14, 0) == 4);
    assert(tui::viewport_line(text, view, opts, 0, 13) == 3);
    assert(tui::viewport_line(text, view, opts, 0, 14) == 4);
    tui::begin_frame(f, 36, 7, "default");
    tui::inlay(f, 4, "first\nsecond");
    tui::draw_view(f, f.bounds, view, text, primary, 0, "", editor::Mode.Normal, false, true, opts);
    assert(f.cursor.x == 6 && f.cursor.y == 1);
    assert(tui::viewport_line(text, view, opts, 1, 0) == 4);
    assert(tui::viewport_line(text, view, opts, 2, 0) == 7);
    opts.soft_wrap = true;
    opts.max_wrap = 0;
    tui::begin_frame(f, 11, 7, "default");
    tui::inlay(f, 4, "12345678901234567890");
    tui::draw_view(f, f.bounds, view, text, primary, 0, "", editor::Mode.Normal, false, true, opts);
    assert(f.cursor.x == 6 && f.cursor.y == 2);
    assert(tui::virtual_row(f, 4, 1) && !tui::virtual_row(f, 4, 2));
    assert(tui::source_byte(f, 4, 0) == 3 && tui::source_byte(f, 4, 2) == 4);
    out.clear();
    tui::snapshot(f, tui::rect(0, 0, 11, 3), out);
    assert(out == "abcd1234567\n↪ 890123456\n↪ 7890EF   ");
    let up = tui::move_visual(text, hx::point(4), -1, false, view, opts);
    assert(hx::cursor(text, up) == 3);
    let down = tui::move_visual(text, hx::point(3), 1, false, view, opts);
    assert(hx::cursor(text, down) == 4);
    var remembered = hx::point(7);
    remembered.old_row = 1;
    remembered.old_col = 0;
    let logical = tui::move_logical(text, remembered, -1, false, view, opts);
    assert(hx::cursor(text, logical) == 3 && logical.old_row == 1);

    // Scrolling into a whole line of virtual text anchors to the last
    // actual grapheme. Scrolling back restores the original source row.
    let lines = "a\nb\nc\nd\ne\nf\ng\n";
    let label = "1234567890123456789012345";
    view = tui::Viewport {};
    opts.revision += 1;
    tui::begin_frame(f, 11, 7, "default");
    tui::inlay(f, 2, label);
    tui::draw_view(f, f.bounds, view, lines, [hx::point(2)], 0, "", editor::Mode.Normal, false, true, opts);
    assert(f.cursor.x == 7 && f.cursor.y == 3);
    assert(tui::viewport_line(lines, view, opts, 1) == 1);
    assert(tui::scroll_boundary(lines, view, opts, 1, true) == 2);
    tui::scroll_rows(lines, view, opts, 1);
    assert(view.top == 0 && view.wrap_offset == 0 && view.virtual_offset == 1);
    tui::scroll_rows(lines, view, opts, -1);
    assert(view.top == 0 && view.wrap_offset == 0 && view.virtual_offset == 0);

    // A block starting with virtual lines has no earlier document
    // grapheme of its own. Its first real byte now anchors the viewport.
    tui::align_view(lines, view, opts, 2, 1);
    assert(view.top == 1 && view.wrap_offset == 2 && view.virtual_offset == 1);
    opts.follow_cursor = false;
    tui::begin_frame(f, 11, 7, "default");
    tui::inlay(f, 2, label);
    tui::draw_view(f, f.bounds, view, lines, [hx::point(4)], 0, "", editor::Mode.Normal, false, true, opts);
    assert(f.cursor.x == 0 && f.cursor.y == 0);
    assert(tui::source_byte(f, 0, 0) == 4 && tui::source_byte(f, 0, 4) == 12);

    // The leading virtual rows of an inlay follow all of the diagnostic
    // rows attached to the preceding physical line.
    view = tui::Viewport {};
    opts.diagnostics.min_diagnostic_width = 5;
    opts.diagnostics.other_lines = 2;
    opts.revision += 1;
    tui::begin_frame(f, 11, 8, "default");
    tui::inlay(f, 2, label);
    tui::diagnostic(f, 0, 0, 1, 1, "a");
    tui::draw_view(f, f.bounds, view, lines, [hx::point(2)], 0, "", editor::Mode.Normal, false, true, opts);
    let note = tui::visual_offset(lines, view, opts, 1);
    assert(note.byte == 1 && note.virtual_offset == 1);
    let leading = tui::visual_offset(lines, view, opts, 2);
    assert(leading.byte == 1 && leading.virtual_offset == 2);
    let actual = tui::visual_offset(lines, view, opts, 4);
    assert(actual.byte == 2 && actual.virtual_offset == 0);
}

fn test_diagnostic_tags() {
    var f = tui::Frame {};
    tui::begin_frame(f, 64, 12, "default");
    tui::set_style(f.theme, "diagnostic", tui::Style { fg: 0x010101, .. });
    tui::set_style(f.theme, "diagnostic.info", tui::Style { fg: 0x323232, .. });
    tui::set_style(f.theme, "diagnostic.hint", tui::Style { fg: 0x343434, .. });
    tui::set_style(f.theme, "diagnostic.warning", tui::Style { fg: 0x646464, .. });
    tui::set_style(f.theme, "diagnostic.error", tui::Style { fg: 0x999999, .. });
    tui::set_style(f.theme, "diagnostic.unnecessary", tui::Style { add: tui::ITALIC, .. });
    tui::set_style(f.theme, "diagnostic.deprecated", tui::Style { add: tui::CROSSED_OUT, .. });
    tui::diagnostic(f, 0, 0, 5, 3, "unused", true);
    tui::diagnostic(f, 0, 5, 10, 4, "old", false, true);
    tui::diagnostic(f, 0, 8, 14, 2, "old", false, true);
    tui::diagnostic(f, 0, 11, 15, 1, "bad", true);
    tui::diagnostic(f, 0, 15, 18, 2, "unknown", false, false, false);
    tui::diagnostic(f, 0, 19, 24, 3, "info");
    tui::diagnostic(f, 0, 21, 25, 4, "hint");
    // A point diagnostic still produces a message and a gutter marker,
    // but does not underline the following character.
    tui::diagnostic(f, 0, 25, 25, 1, "point");
    tui::prepare_annotations(f);
    tui::visible_overlays(f, true, 26, 0, 26);
    // The overlapping deprecated ranges become one highlight span.
    assert(f.highlights.len == 8);
    var at = tui::OverlayCursor {};
    let unused = tui::overlay_at(at, f.highlights, 1);
    assert(unused.fg == tui::INHERIT && unused.add == tui::ITALIC);
    let old = tui::overlay_at(at, f.highlights, 6);
    assert(old.fg == tui::INHERIT && old.add == tui::CROSSED_OUT);
    let warning = tui::overlay_at(at, f.highlights, 9);
    assert(warning.fg == 0x646464 && warning.add == tui::CROSSED_OUT);
    let error = tui::overlay_at(at, f.highlights, 12);
    assert(error.fg == 0x999999 && error.add == (tui::CROSSED_OUT | tui::ITALIC));
    assert(tui::overlay_at(at, f.highlights, 16).fg == 0x010101);
    assert(tui::overlay_at(at, f.highlights, 20).fg == 0x323232);
    assert(tui::overlay_at(at, f.highlights, 22).fg == 0x343434);
    assert(tui::overlay_at(at, f.highlights, 25).fg == tui::INHERIT);
    let opts = tui::Options { revision: 9749, .. };
    tui::render_preview(f, f.bounds, "a.txt", "abcdefghijklmnopqrstuvwxyz", 0, opts);
    assert(tui::cell_at(f, 14, 1).style.fg == 0x999999);
    assert((tui::cell_at(f, 14, 1).style.add & tui::CROSSED_OUT) != 0);
    assert(tui::cell_at(f, 24, 1).style.fg == 0x343434);
}

fn test_visible_overlays() {
    var f = tui::Frame {};
    tui::begin_frame(f, 64, 12, "default");
    tui::set_style(f.theme, "markup.link.url", tui::Style { fg: 1, add: tui::ITALIC, .. });
    tui::set_style(f.theme, "diagnostic.error", tui::Style { fg: 2, add: tui::BOLD, .. });
    tui::set_style(f.theme, "diagnostic.warning", tui::Style { fg: 3, .. });
    tui::set_style(f.theme, "ui.highlight", tui::Style { fg: 4, .. });
    tui::diagnostic(f, 1, 2, 20001, 1, "crossing");
    for i in 10000 {
        tui::diagnostic(f, i, 2*i, 2*i+1, 2, "line");
        tui::highlight(f, 2*i, 2*i+1, "markup.link.url");
    }
    tui::highlight(f, 19992, 19993, "ui.highlight");
    tui::prepare_annotations(f);
    tui::visible_overlays(f, true, 20002, 19990, 19994);
    assert(f.highlights.len == 6);
    var at = tui::OverlayCursor {};
    let first = tui::overlay_at(at, f.highlights, 19990);
    assert(first.fg == 2 && first.add == (tui::ITALIC | tui::BOLD));
    assert(tui::overlay_at(at, f.highlights, 19991).fg == 2);
    assert(tui::overlay_at(at, f.highlights, 19992).fg == 4);
    assert(tui::overlay_at(at, f.highlights, 19994) == tui::Style {});
}

fn test_overlay_order() {
    var f = tui::Frame {};
    for focused in [false, true] {
        tui::begin_frame(f, 64, 12, "default");
        tui::set_style(f.theme, "markup.link.url", tui::Style { fg: 1, add: tui::ITALIC, .. });
        tui::set_style(f.theme, "diagnostic.error", tui::Style { fg: 2, add: tui::BOLD, .. });
        tui::set_style(f.theme, "ui.highlight", tui::Style { fg: 3, bg: 4, .. });
        tui::set_style(f.theme, "tabstop", tui::Style { fg: 5, .. });
        tui::highlight(f, 0, 8, "markup.link.url");
        tui::highlight(f, 3, 7, "ui.highlight");
        tui::highlight(f, 5, 7, "tabstop");
        tui::highlight_style(f, 1, 6, tui::Style { fg: 6, bg: 7, .. });
        tui::diagnostic(f, 0, 2, 7, 1);
        tui::prepare_annotations(f);
        tui::visible_overlays(f, focused, 8, 0, 8);
        var overlay = tui::OverlayCursor {};
        assert(tui::overlay_at(overlay, f.highlights, 0).fg == 1);
        assert(tui::overlay_at(overlay, f.highlights, 1).fg == 6);
        assert(tui::overlay_at(overlay, f.highlights, 2).fg == 2);
        let overlap = tui::overlay_at(overlay, f.highlights, 3);
        assert(overlap.fg == (if focused { 3 } else { 2 }));
        assert(overlap.bg == (if focused { 4 } else { 7 }));
        assert(overlap.add == (tui::ITALIC | tui::BOLD));
        assert(tui::overlay_at(overlay, f.highlights, 5).fg == (if focused { 5 } else { 2 }));
        assert(tui::overlay_at(overlay, f.highlights, 7).fg == 1);
    }

    // Missing service-specific scopes have explicit fallbacks. A generic
    // markup style must not turn every detected URL into a highlighted link.
    var plain = tui::Frame {};
    tui::set_style(plain.theme, "markup", tui::Style { fg: 1, .. });
    tui::set_style(plain.theme, "ui.cursor", tui::Style { fg: 2, .. });
    tui::highlight(plain, 0, 2, "markup.link.url");
    tui::highlight(plain, 0, 2, "tabstop");
    assert(plain.highlights.len == 0);
    tui::highlight(plain, 0, 2, "ui.highlight");
    assert(plain.highlights.len == 1 && plain.highlights[0].style.fg == 2);
}

fn test_diagnostic_panel() {
    var f = tui::Frame {};
    tui::begin_frame(f, 40, 22, "default");
    let body = tui::rect(0, 0, 34, 21);
    let disabled = tui::InlineDiagnostics { cursor_line: 0, other_lines: 0, end_of_line: 0, .. };
    tui::diagnostic(f, 0, 1, 3, 2, " first\nsec\tond  ", false, false, true, "E543");
    tui::diagnostic(f, 0, 3, 3, 1, "point");
    for _ in 16 { tui::diagnostic(f, 0, 3, 8, 2, "more"); }
    // The usual inline messages suppress this panel. The separate panel
    // starts one row down, includes end positions and respects pane edges.
    tui::diagnostic_panel(f, body, 3, tui::InlineDiagnostics {});
    assert(tui::cell_at(f, 33, 1).glyph == ' ');
    tui::put(f, 28, 1, "!", 1, f.base);
    tui::diagnostic_panel(f, body, 3, disabled);
    var out: u8[>..] = [];
    tui::snapshot(f, tui::rect(28, 1, 6, 5), out);
    assert(out == "!first\nsecond\n(E543)\n point\n  more");
    assert(tui::cell_at(f, 33, 15).glyph == 'e');
    assert(tui::cell_at(f, 33, 16).glyph == ' ');
    assert(tui::cell_at(f, 34, 2).glyph == ' ');
}

fn test_inline_diagnostics() {
    var f = tui::Frame {};
    var view = tui::Viewport {};
    var out: u8[>..] = [];
    let text = "abcdefghijx\nZ";
    var primary = [hx::point(0)];
    var opts = tui::Options { scrolloff: 0, line_numbers: false, .. };
    opts.diagnostics.min_diagnostic_width = 7;
    opts.diagnostics.other_lines = 2;
    opts.max_wrap = 0;
    opts.follow_cursor = false;
    // TextFormatter keeps punctuation, continuation spaces and hard
    // breaks while measuring each diagnostic from its own column.
    let diagnostic = "This is a very detailed diagnostic. Could not parse `expected -> type` correctly.";
    var lines: tui::TextLine[>..] = [];
    assert(tui::diagnostic_lines(lines, diagnostic, 20, 20) == 5);
    assert(diagnostic[lines[0].start..lines[0].end] == "This is a very ");
    assert(diagnostic[lines[1].start..lines[1].end] == "detailed diagnostic.");
    assert(diagnostic[lines[2].start..lines[2].end] == " Could not parse `");
    assert(tui::diagnostic_lines(lines, diagnostic, 22, 20, true) == 4 && lines.len == 5);
    lines.clear();
    assert(tui::diagnostic_lines(lines, "中文汉字 漢字。\r\nsecond\tline\ttext", 16, 20) == 3);
    assert(lines[1].start == 24);
    // Port of virtual_swatch_does_not_consume_a_diagnostic_anchor.
    for wrapped in [false, true] {
        opts.soft_wrap = wrapped;
        view.left = if wrapped { 0 } else { 11 };
        tui::begin_frame(f, 11, 8, "default");
        tui::inlay(f, 10, "■");
        tui::diagnostic(f, 0, 10, 11, 2, "!");
        tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
        let source_y = if wrapped { 1 } else { 0 };
        // The swatch fits at the physical right edge. Its source byte and
        // diagnostic anchor start on the next row after the wrap prefix.
        let col = if wrapped { 2 } else { 0 };
        if wrapped { assert(tui::source_byte(f, 10, 0) == 9); }
        assert(tui::cell_at(f, col, source_y).glyph == 'x');
        assert(tui::cell_at(f, col+2, source_y+1).glyph == '!');
        assert(tui::source_byte(f, col+2, source_y+1) == 10);
        assert(tui::virtual_row(f, col+2, source_y+1) && !tui::virtual_row(f, col, source_y));
        assert(!tui::virtual_row(f, 0, source_y+2));
        if wrapped { assert(tui::cell_at(f, 0, source_y+2).glyph == 'Z'); } else { assert(tui::source_byte(f, 0, source_y+2) == 13); }
    }
    opts.soft_wrap = false;
    opts.follow_cursor = true;
    opts.diagnostics = tui::InlineDiagnostics {};
    tui::begin_frame(f, 70, 12, "default");
    tui::diagnostic(f, 0, 4, 5, 4, "lower\nhint");
    tui::diagnostic(f, 0, 1, 2, 2, "warning");
    tui::diagnostic(f, 0, 1, 2, 1, "failure");
    tui::diagnostic(f, 1, 12, 13, 1, "below");
    tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "lower  hint") >= 0);
    assert(find(out, "├─") >= 0 && find(out, "└─") >= 0);
    assert(find(out, "warning") >= 0 && find(out, "failure") >= 0);
    assert(find(out, "Z  below") >= 0 && tui::source_byte(f, 4, 3) == 13);
    out.clear();
    tui::begin_frame(f, 18, 8, "default");
    opts.diagnostics.min_diagnostic_width = 11;
    tui::diagnostic(f, 0, 9, 10, 1, "branch");
    tui::diagnostic(f, 0, 10, 11, 2, "second");
    tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "┌──┴┘") >= 0 && find(out, "branch") >= 0 && find(out, "second") >= 0);
    for row in 1..4 {
        for col in f.bounds.width { assert(tui::virtual_row(f, col, row)); }
    }
    assert(!tui::virtual_row(f, 0, 4));
    assert(tui::cell_at(f, 0, 4).glyph == 'Z');
    // Clipped diagnostic stacks preserve the document cursor and following row.
    primary[0] = hx::point(12);
    opts.diagnostics.other_lines = 2;
    tui::begin_frame(f, 18, 5, "default");
    tui::diagnostic(f, 0, 1, 2, 1, "first\nsecond\nthird\nfourth\nfifth\nlast");
    tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Insert, false, true, opts);
    assert(f.cursor.x == 0 && f.cursor.y == 3 && tui::cell_at(f, 0, 3).glyph == 'Z');
    assert(tui::source_byte(f, 5, 0) == 1);
    for row in 3 { assert(tui::virtual_row(f, 0, row)); }
    // Diagnostics are clipped against the pane, even when it is narrower
    // than a message, when the anchor is hidden, or when wrapping is on.
    for width in 1..36 {
        tui::begin_frame(f, 45, 9, "default");
        tui::diagnostic(f, 0, 4, 5, 1, "界\nlong detail\nseveral lines");
        tui::diagnostic(f, 0, 9, 10, 3, "a rather long end-of-line message");
        tui::draw_view(f, tui::rect(2, 0, width, 9), view, text, primary, 0, "a", editor::Mode.Insert, false, true, opts);
        assert(tui::cell_at(f, 3+width, 1).glyph == ' ');
    }
}

fn test_display_options() {
    var layout: u8[>..] = [];
    var data: u8[>..] = [];
    var opts = tui::Options {};
    var out: u8[>..] = [];
    var f = tui::Frame {};
    var view = tui::Viewport {};
    let primary = [hx::point(0)];
    let text = "a\tb   c\n        d";
    assert(tui::view_option(opts, data, tui::Setting.GuttersLayout, tui::Access.Set, "['diff', 'diagnostics', 'code-action-hint']", out));
    assert(tui::gutter_width(200, false, 40, opts) == 3);
    assert(!tui::view_option(opts, data, tui::Setting.GuttersLayout, tui::Access.Set, "['unsupported']", out));
    assert(tui::view_option(opts, data, tui::Setting.Rulers, tui::Access.Set, "[5, 12]", out));
    assert(tui::view_option(opts, data, tui::Setting.Rulers, tui::Access.Get, "", out) && out == "[5, 12]");
    assert(!tui::view_option(opts, data, tui::Setting.Rulers, tui::Access.Set, "[4, -2]", out));
    assert(tui::view_option(opts, layout, tui::Setting.WhitespaceRender, tui::Access.Set, "all", out));
    assert(tui::view_option(opts, layout, tui::Setting.WhitespaceRenderOne { 0 }, tui::Access.Set, "none", out));
    assert(tui::view_option(opts, layout, tui::Setting.WhitespaceCharacter { 5 }, tui::Access.Set, "界", out));
    assert(tui::view_option(opts, layout, tui::Setting.WhitespaceCharacter { 5 }, tui::Access.Set, "·", out));
    assert(tui::view_option(opts, layout, tui::Setting.WhitespaceCharacter { 4 }, tui::Access.Set, "$", out));
    assert(!tui::view_option(opts, layout, tui::Setting.WhitespaceCharacter { 5 }, tui::Access.Set, "é", out));
    assert(tui::view_option(opts, layout, tui::Setting.WhitespaceRenderOne { 1 }, tui::Access.Set, "all", out));
    assert(tui::view_option(opts, layout, tui::Setting.IndentGuidesCharacter, tui::Access.Set, ":", out));
    assert(tui::view_option(opts, layout, tui::Setting.IndentGuidesSkipLevels, tui::Access.Set, "1", out));
    opts.indent_guides = true;
    opts.code_action_hint = true;
    tui::begin_frame(f, 50, 12, "default");
    tui::diagnostic(f, 0, 1, 2, 2);
    tui::hunk(f, 0, 1, "add");
    tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "▍●⋮a→··b ⍽␣c$") == 0);
    assert(find(out, "    :   d") >= 0);
    let ruler = tui::patch(f.background, tui::get_style(f.theme, "ui.virtual.ruler"));
    assert(tui::cell_at(f, 7, 5).style == ruler);
    assert(tui::cell_at(f, 14, 5).style == ruler);
    for marker in ["界", "́"] {
        assert(tui::view_option(opts, layout, tui::Setting.IndentGuidesCharacter, tui::Access.Set, marker, out));
        tui::begin_frame(f, 50, 12, "default");
        tui::draw_view(f, f.bounds, view, text, primary, 0, "a", editor::Mode.Normal, false, true, opts);
        if marker == "界" {
            assert(tui::cell_at(f, 7, 1).width == 2 && tui::cell_at(f, 8, 1).width == 0);
        } else {
            assert(tui::cell_at(f, 7, 1).glyph == 32 && tui::cell_at(f, 8, 1).width == 1);
        }
    }
    assert(tui::view_option(opts, data, tui::Setting.GuttersLayout, tui::Access.Set, "[]", out));
    assert(tui::gutter_width(200, false, 40, opts) == 0);
    assert(tui::view_option(opts, data, tui::Setting.SoftWrapWrapIndicator, tui::Access.Set, "→", out));
    assert(tui::view_option(opts, layout, tui::Setting.SoftWrapWrapAtTextWidth, tui::Access.Set, "true", out));
    opts.soft_wrap = true;
    opts.text_width = 12;
    tui::begin_frame(f, 50, 12, "default");
    tui::draw_view(f, f.bounds, view, "0123456789abcdefgh", primary, 0, "a", editor::Mode.Normal, false, true, opts);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "0123456789ab") == 0 && find(out, "→cdefgh") > 0);
}

fn test_wrap_windows() {
    var text: u8[>..] = [];
    text.append("\t");
    for _ in 12000 { text.append("split a long line 界é\ty "); }
    var all: tui::VisualLine[>..] = [];
    var nearby: tui::VisualLine[>..] = [];
    let no_hints: tui::Inlay[0] = [];
    let opts = tui::Options { soft_wrap: true, revision: 1000, .. };
    for width in [44, 12, 120, 44] {
        all.clear();
        tui::format_line(all, text, 0, 0, text.len, width, opts, no_hints);
        assert(all.len > 1000);
        for at in [all.len-1, all.len/3, all.len/2, 0, 100, all.len-10] {
            for by_part in [false, true] {
                nearby.clear();
                let target = if by_part { -1 } else { all[at].start };
                let part = if by_part { at } else { -1 };
                tui::format_line(nearby, text, 0, 0, text.len, width, opts, no_hints, target, part, 13);
                let first = max(0, at-13);
                assert(nearby.len <= 27 && nearby.len >= 14);
                for row, i in nearby { assert(row == all[first+i]); }
            }
        }
        var viewport = tui::Viewport { width: width, height: 6, .. };
        let far = all.len-20;
        tui::scroll_rows(text, viewport, opts, far);
        assert(viewport.wrap_offset == far && tui::viewport_line(text, viewport, opts, 3) == all[far+3].start);
        tui::scroll_rows(text, viewport, opts, -far+3);
        assert(viewport.wrap_offset == 3 && tui::viewport_line(text, viewport, opts, -1) == all[2].start);
        tui::align_view(text, viewport, opts, text.len, 2);
        assert(tui::last_visual_line(text, viewport, opts) == 2);
        let jumped = tui::move_visual(text, hx::point(0), far, false, viewport, opts);
        assert(jumped.head == all[far].start);
        let back = tui::move_visual(text, jumped, -far, false, viewport, opts);
        assert(back.head == 0);
        let overshot = tui::move_visual(text, jumped, 1000000000, false, viewport, opts);
        assert(overshot.head == text.len);
        let here = all[all.len-20].start;
        let next = tui::move_visual(text, hx::point(here), 7, false, tui::Viewport { width: width, .. }, opts);
        assert(next.head == all[all.len-13].start);
    }
    var view = tui::Viewport { width: 44, height: 12, .. };
    hx::index_lines(text, opts.revision);
    tui::measure_document(text, view.cache, text.len, opts);
    nearby.clear();
    let top = tui::visible_rows(nearby, text, view, opts, text.len, 0, 1, no_hints);
    assert(nearby.len <= 25 && view.wrap_offset == nearby[top].part && view.wrap_offset > 1000);
    assert(tui::in_row(nearby[nearby.len-1], text.len));
    test_recent_wraps();
    test_annotated_wrap_windows();
    test_wrap_indentation();
}

// After several compactions, scroll near the end and across both ends
// of the recent ring. Check both byte- and part-based seeks against a
// full reflow, including an edit at the last checkpoint's lookahead.
fn test_recent_wraps() {
    var opts = tui::Options { soft_wrap: true, revision: 39001, .. };
    var text: u8[>..] = [];
    for _ in 65536 { text.append("漢字α🙂\t + "); }
    var all: tui::VisualLine[>..] = [];
    var nearby: tui::VisualLine[>..] = [];
    let width = 87;
    tui::format_line(all, text, 0, 0, text.len, width, opts, []);
    let last = all.len-1;
    let slot = tui::wrap_index(opts.revision, 0, text.len, tui::wrap_geometry(width, opts, 0), 0);
    for step in [0, 1, 7, 60, 101, 410, 580, last/2, last/2+7, last-1, 100, 0] {
        // The first complete traversal fills the ring. After long
        // jumps it contains only the rows since the coarse checkpoint.
        if step == 1 { assert(tui::wrap_entries[slot].recent == tui::RECENT_POINTS); }
        let target = last-step;
        for radius in [1, 26, 63] {
            for by_part in [false, true] {
                nearby.clear();
                let byte = if by_part { -1 } else { all[target].start };
                let part = if by_part { target } else { -1 };
                tui::format_line(nearby, text, 0, 0, text.len, width, opts, [], byte, part, radius);
                let first = max(0, target-radius);
                assert(nearby.len == min(last, target+radius)-first+1);
                for row, i in nearby { assert(row == all[first+i]); }
            }
        }
    }
    let entry = tui::wrap_entries[slot];
    assert(entry.interval > tui::WRAP_INTERVAL && entry.recent > 0);
    let at = tui::wrap_start(slot, text.len, -1, 26);
    assert(last-at.part >= 26 && last-at.part < 40);
    let tail = tui::recent_wraps[tui::recent_slot(slot, entry.recent-1)];
    let cut = hx::prev_grapheme(text, tail.through, true);
    tui::advance_wraps(cut, opts.revision, opts.revision+1);
    opts.revision++;
    text.pop_n(text.len-cut);
    text.append("́end");
    assert(tui::wrap_entries[slot].recent < entry.recent);
    all.clear();
    nearby.clear();
    tui::format_line(all, text, 0, 0, text.len, width, opts, []);
    tui::format_line(nearby, text, 0, 0, text.len, width, opts, [], text.len, -1, 26);
    assert(nearby.len == 27);
    for row, i in nearby { assert(row == all[all.len-nearby.len+i]); }
}

fn test_wrap_indentation() {
    let text = "　 123456789012345678901234567890";
    var opts = tui::Options { soft_wrap: true, wrap_indicator: "\t>", .. };
    var f = tui::Frame {};
    var rows: tui::VisualLine[>..] = [];
    // The fullwidth space and plain space take three columns. A tab
    // from column three takes a single column, followed by the arrow.
    tui::format_line(rows, text, 0, 0, text.len, 13, opts, f.inlays);
    assert(rows.len > 2 && rows[1].prefix == 5 && rows[1].marker == 2);
    var vp = tui::Viewport {};
    let cursor = [hx::point(0)];
    tui::begin_frame(f, 20, 10, "default");
    tui::draw_view(f, f.bounds, vp, text, cursor, 0, "a", editor::Mode.Normal, false, true, opts);
    var out: u8[>..] = [];
    tui::snapshot(f, tui::rect(vp.gutter, 1, vp.width, 1), out);
    assert(starts_with(out, "    >"));
    // Once the hint introduces a hard break, use the new indentation.
    rows.clear();
    tui::begin_frame(f, 20, 10, "default");
    tui::inlay(f, 4, "x\n  z");
    tui::prepare_annotations(f, true);
    tui::format_line(rows, text, 0, 0, text.len, 13, opts, f.inlays);
    assert(rows.len > 2 && rows[1].prefix == 0 && rows[1].marker == 0);
    assert(rows[2].prefix == 5 && rows[2].marker == 3);
    // A wide grapheme crossing the right edge must still leave the
    // rest of the document accessible, even with no word lookahead.
    let wide = "aaaaaaaaa 漢字 tail";
    tui::clear_decorations(f);
    opts.wrap_indicator = "↪ ";
    for limit in [0, 1, 2] {
        rows.clear();
        opts.max_wrap = limit;
        tui::format_line(rows, wide, 0, 0, wide.len, 11, opts, f.inlays);
        assert(rows.len == 3 && rows[1].start == 10 && rows[2].end == wide.len+1);
    }
}

fn test_annotated_wrap_windows() {
    var opts = tui::Options { soft_wrap: true, revision: 1975, .. };
    var text: u8[>..] = [];
    for i in 2000 { text.append("alpha+"); }
    var label: u8[>..] = [];
    var frame = tui::Frame {};
    var vp = tui::Viewport { width: 21, height: 7, .. };
    var all: tui::VisualLine[>..] = [];
    var nearby: tui::VisualLine[>..] = [];
    let byte = 5100;
    var generation = 0;
    // The source is unchanged. Several successive checkpoints lie inside
    // one virtual label and must retain both its source gap and hint index.
    for piece, i in ["alpha ", "alpha ", "a bcd ", "b\t\né", "\n   b", "\n   b", "\n   b", ""] {
        label.clear();
        for j in 1280 { label.append(piece); }
        opts.wrap_indicator = if i == 4 { "...." } else if i > 4 { "\t" } else { "↪ " };
        opts.max_indent_retain = if i == 6 { 0 } else { 40 };
        tui::begin_frame(frame, 40, 9, "default");
        tui::inlay(frame, byte, label);
        tui::prepare_annotations(frame, true);
        tui::bind_annotations(frame, vp, opts, text.len, true);
        assert((generation == tui::view_annotations(vp).hint_layout) == (i == 1 || i == 5 || i == 6));
        generation = tui::view_annotations(vp).hint_layout;
        all.clear();
        tui::format_line(all, text, 0, 0, text.len, vp.width, opts, frame.inlays);
        for at in [all.len-1, all.len/2, all.len/3, 0, all.len-10] {
            nearby.clear();
            tui::format_line(nearby, text, 0, 0, text.len, vp.width, opts, frame.inlays, -1, at, 7);
            assert(nearby.len > 0 && nearby.len <= 15);
            for row, k in nearby { assert(row == all[max(0, at-7)+k]); }
        }
        let target = tui::seek_part(text, 0, 0, text.len, vp.width, opts, frame.inlays, -1, byte);
        assert(tui::in_row(target, byte) && target == all[target.part]);
    }
}

// A viewport in a long paragraph must not also lay out every paragraph
// above and below it. Compare each bounded frame with an unbounded pass.
fn test_wrapped_frame_limits() {
    var text: u8[>..] = [];
    for i in 12 {
        let n = if i%3 == 0 { 350 } else if i%2 == 0 { 6 } else { 1 };
        for _ in n { text.append("words \tword 界é "); }
        text.append(if i%2 == 0 { "\r\n" } else { "\n" });
    }
    let opts = tui::Options { scrolloff: 2, soft_wrap: true, revision: 1791, .. };
    hx::index_lines(text, opts.revision);
    let count = hx::line_count(text, opts.revision);
    let hints = [tui::Inlay { pos: 10, start: 0, end: 4, columns: 4, .. }];
    var all: tui::VisualLine[>..] = [];
    var rows: tui::VisualLine[>..] = [];
    for width in [11, 39, 85] {
        all.clear();
        for line in count {
            let start = hx::line_pos(text, line, opts.revision);
            tui::format_line(all, text, line, start, hx::line_end(text, start), width, opts, hints);
        }
        var view = tui::Viewport { width: width, height: 7, .. };
        var at = 0;
        for i in [0, 9, all.len/2, all.len-1, all.len/3, all.len/3+1, 2, all.len-3, 0] {
            let cursor = all[i];
            at = tui::scroll_to(at, i, view.height, opts.scrolloff);
            rows.clear();
            let first = tui::visible_rows(rows, text, view, opts, cursor.start, cursor.line, count, hints);
            let visible = min(view.height, all.len-at);
            assert(rows.len <= view.height*3+1 && rows.len-first >= visible);
            for j in visible { assert(rows[first+j] == all[at+j]); }
        }
    }
}

fn test_disjoint_views() {
    var text: u8[>..] = [];
    let line = "x+2+";
    for i in 6 {
        for _ in 5000 { text.append(line); }
        text.append(if i%2 == 0 { "\r\n" } else { "\n" });
    }
    var frame = tui::Frame {};
    var opts = tui::Options { line_numbers: false, language: tui::GOOSE_LANGUAGE, revision: 1500, .. };
    hx::index_lines(text, opts.revision);
    var view = tui::Viewport {};
    var first = [hx::point(2)];
    tui::begin_frame(frame, 90, 16, "default");
    tui::draw_view(frame, frame.bounds, view, text, first, 0, "min.goose", editor::Mode.Normal, false, true, opts);
    assert(frame.native_cache.entries[0].left == 0);
    assert(frame.native_cache.spans.len < 16000);
    for i in 6 {
        assert(tui::source_byte(frame, 0, i) == hx::line_pos(text, i, 1500));
        assert(tui::cell_at(frame, 2, i).glyph == '2');
    }
    let initial = frame.native_cache.clock;
    tui::begin_frame(frame, 90, 16, "default");
    tui::draw_view(frame, frame.bounds, view, text, first, 0, "min.goose", editor::Mode.Normal, false, true, opts);
    assert(frame.native_cache.clock == initial+1);
    first[0] = hx::point(19802);
    tui::begin_frame(frame, 90, 16, "default");
    tui::draw_view(frame, frame.bounds, view, text, first, 0, "min.goose", editor::Mode.Normal, false, true, opts);
    assert(frame.native_cache.entries[1].left > 0);
    for i in 6 {
        assert(tui::source_byte(frame, frame.cursor.x, i) == hx::line_pos(text, i, 1500)+19802);
        assert(tui::cell_at(frame, frame.cursor.x, i).glyph == '2');
    }
    // A real four-way layout should preserve the content and styles of
    // all panes across a frame and an explicit language configuration reset.
    var panes = [tui::Viewport {};4];
    var docs = ["fn a() {}", "fn b() {}", "fn c() {}", "fn d() {}"];
    first[0] = hx::point(3);
    for j in 3 {
        if j == 2 { ts::shutdown(); }
        tui::begin_frame(frame, 96, 18, "default");
        for doc, i in docs {
            opts.revision = 1700+i;
            let x = i%2*48;
            let y = i/2*9;
            tui::draw_view(frame, tui::rect(x, y, 47, 9), panes[i], doc, first, 0, "x.goose", editor::Mode.Normal, false, i==3, opts);
            assert(tui::cell_at(frame, x+3, y).glyph == doc[3]);
            assert(tui::cell_at(frame, x, y).style != frame.base);
        }
        assert(frame.cursor.x == 51 && frame.cursor.y == 9);
        if j == 2 { assert(frame.native_cache.clock == 4); }
        for entry in frame.native_cache.entries { assert(entry.revision >= 1700 && entry.revision < 1704); }
    }
}

// Machine-readable output for tests/tui_themes.py. Exclude local overrides
// so the comparison against the bundled TOML files is reproducible.
fn dump_themes() {
    var theme = tui::Theme {};
    let none: tui::ThemeDirectory[0] = [];
    var warnings: u8[>..] = [];
    var err: u8[>..] = [];
    for name in tui::bundled_themes() {
        assert(tui::resolve_theme(theme, name, "", false, none, warnings, err));
        assert(warnings.len == 0);
        for &entry in theme.entries {
            let style = entry.style;
            print(name, "|", entry.name, "|", style.fg, "|", style.bg, "|",
                  style.underline_color, "|", style.underline, "|", style.add);
        }
    }
}

fn test_protocol() {
    var layout: u8[>..] = [];
    var v = tui::Options {};
    var out: u8[>..] = [];
    var theme: u8[>..] = [];
    var f = tui::Frame {};
    var a = tui::AdaptiveTheme {};
    assert(tui::adaptive_name(a, "light", "base16_default"));
    assert(tui::adaptive_name(a, "dark", "default"));
    tui::use_adaptive(v, a, theme);
    assert(theme == "default");
    assert(tui::adaptive_name(a, "fallback", "ayu_dark"));
    tui::use_adaptive(v, a, theme);
    assert(theme == "ayu_dark");
    tui::enter(out, false);
    assert(find(out, "\x1b[?996n") >= 0 && find(out, "\x1b[?u") >= 0);
    assert(find(out, "\x1bP$qm\x1b\\") >= 0 && find(out, "\x1b[>5u") < 0);
    // Control the detected values to make the same assertions in CI,
    // a bare PTY, and a local terminal with COLORTERM=truecolor.
    tui::protocol.rgb = false;
    tui::protocol.underlines = false;
    tui::protocol.dynamic_background = true;
    tui::terminal_options(v);
    tui::begin_frame(f, 8, 2, theme);
    assert(f.theme.name == "base16_default" && tui::is_16_color(f.theme));
    assert(tui::active_theme(theme) == "base16_default" && tui::requested_theme(theme) == theme);
    assert(tui::nearest_index(0) == 16 && tui::nearest_index(0xffffff) == 231);
    assert(tui::nearest_index(0x808080) == 244 && tui::nearest_index(0xff0000) == 196);
    let style = tui::Style { fg: tui::INDEXED+9, bg: 0xff0000,
                             underline_color: 0x123456, underline: 3, .. };
    out.clear();
    tui::ansi_style(out, style);
    assert(out == "\x1b[4m\x1b[91;48;5;196m");
    assert(tui::view_option(v, layout, tui::Setting.TrueColor, tui::Access.Set, "true", out));
    assert(tui::view_option(v, layout, tui::Setting.Undercurl, tui::Access.Set, "true", out));
    assert(!tui::view_option(v, layout, tui::Setting.KittyKeyboardProtocol, tui::Access.Set, "unknown", out));
    tui::terminal_options(v);
    assert(tui::true_color() && tui::extended_underlines());
    tui::begin_frame(f, 8, 2, theme);
    assert(f.theme.name == theme && !tui::is_16_color(f.theme));
    out.clear();
    tui::ansi_style(out, style);
    assert(out == "\x1b[58:2::18:52:86m\x1b[4:3m\x1b[91;48;2;255;0;0m");
    out.clear();
    tui::ansi_style(out, style, style);
    assert(out.len == 0);
    var changed = style;
    changed.fg = 0xff00ff;
    tui::ansi_style(out, changed, style);
    assert(out == "\x1b[38;2;255;0;255m");
    out.clear();
    tui::ansi_style(out, tui::base_style(), style);
    assert(out == "\x1b[59m\x1b[24m\x1b[39;49m");
    out.clear();
    let all = tui::Style { add: tui::BOLD | tui::DIM | tui::ITALIC | tui::SLOW_BLINK |
                       tui::RAPID_BLINK | tui::REVERSED | tui::HIDDEN | tui::CROSSED_OUT, .. };
    let partial = tui::Style { add: tui::BOLD | tui::SLOW_BLINK, .. };
    tui::ansi_style(out, partial, all);
    assert(out == "\x1b[22;23;25;27;28;29m");
    out.clear();
    tui::ansi_style(out, tui::Style { add: tui::DIM | tui::RAPID_BLINK, .. }, all);
    assert(out == "\x1b[22;23;25;27;28;29;2m");
    out.clear();
    tui::ansi_style(out, tui::Style {}, tui::base_style());
    assert(out.len == 0);
    let plain = tui::Options {};
    tui::terminal_options(plain);
    assert(!tui::true_color() && !tui::extended_underlines());
    check_key("\x1b]", "A-]");
    check_key("\x1bP", "A-P");
    check_key("\x1b_", "A-_");
    check_key("\x1b]11;rgb:0/abcd/0\na\x07", "");
    assert(tui::protocol.original_background.len == 0);
    for report in ["\x1b]11;rgb:0/f06B/AAAA\x1b\\", "\x1bP1$r0;48:2::59:34:76;58;2;59;34;76m\x1b\\",
                   "\x1b_Gi=1234;OK\x1b\\", "\x1b[?997;2n", "\x1b[?0u"] {
        var key: u8[>..] = [];
        for i in report.len { assert(tui::decode(report[..i], false, key) == 0); }
        check_key(report, "");
    }
    assert(tui::true_color() && tui::extended_underlines());
    assert(tui::protocol.original_background == "rgb:0/f06B/AAAA");
    tui::terminal_options(v);
    tui::begin_frame(f, 8, 2, theme);
    assert(f.theme.name == "base16_default");
    out.clear();
    tui::end_frame(f, out);
    assert(find(out, "\x1b[>5u\x1b[?u") >= 0 && find(out, "\x1b[?2031h") >= 0);
    check_key("\x1b[?1u", "");
    check_key("\x1b[?997;1n", "");
    tui::begin_frame(f, 8, 2, theme);
    assert(f.theme.name == "default");
    out.clear();
    tui::end_frame(f, out);
    assert(find(out, "\x1b[<u") >= 0 && find(out, "\x1b]11;#") >= 0);
    assert(tui::view_option(v, layout, tui::Setting.KittyKeyboardProtocol, tui::Access.Set, "enabled", out));
    tui::terminal_options(v);
    out.clear();
    tui::update_protocol(out, f.base.bg);
    assert(out == "\x1b[>5u");
    tui::constant_theme(v);
    tui::terminal_options(v);
    assert(tui::requested_theme(theme) == theme);
    out.clear();
    tui::leave(out);
    assert(find(out, "\x1b[?2031l") >= 0 && find(out, "\x1b[<u") >= 0);
    assert(find(out, "\x1b]11;rgb:0/f06B/AAAA\x1b\\") >= 0);
    assert(!tui::protocol.active && tui::active_theme(theme) == theme);
    for keyboard in [tui::KeyboardProtocol.Disabled, tui::KeyboardProtocol.Enabled] {
        out.clear();
        tui::enter(out, false, keyboard);
        assert(find(out, "\x1b[?u") < 0 && find(out, "\x1b[?1000h") < 0);
        tui::protocol.dynamic_background = true;
        out.clear();
        check_key("\x1b[?1;2c", "");
        assert(tui::protocol.device_reported && !tui::protocol.synchronized_output);
        check_key("\x1b[?2026;2$y", "");
        assert(tui::protocol.synchronized_output);
        tui::update_protocol(out, 0x896745);
        assert(find(out, "\x1b]11;#896745\x1b\\") >= 0);
        assert((find(out, "\x1b[>5u") >= 0) == (keyboard == tui::KeyboardProtocol.Enabled));
        out.clear();
        tui::leave(out);
        assert(find(out, "\x1b]111\x1b\\") >= 0 && find(out, "\x1b[?1000l") < 0);
        assert((find(out, "\x1b[<u") >= 0) == (keyboard == tui::KeyboardProtocol.Enabled));
    }
}

fn test_lsp_popups() {
    var layout: u8[>..] = [];
    var f = tui::Frame {};
    var opts = tui::Options {};
    var out: u8[>..] = [];
    assert(!tui::view_option(opts, layout, tui::Setting.PopupBorder, tui::Access.Set, "rounded", out));
    assert(tui::view_option(opts, layout, tui::Setting.PopupBorder, tui::Access.Get, "", out) && out == "none");
    out.clear();
    for mode in ["none", "all", "menu", "popup"] {
        assert(tui::view_option(opts, layout, tui::Setting.PopupBorder, tui::Access.Set, mode, out));
        tui::terminal_options(opts);
        let popup = mode == "all" || mode == "popup";
        let menu = mode == "all" || mode == "menu";
        assert(tui::popup_border() == popup && tui::menu_border() == menu);
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 5, 14, tui::CursorShape.Bar);
        tui::signature_help(f, "fn hello(π: i32)\n\n**Example** here", "rust", 9, 16, 1, 3);
        tui::snapshot(f, f.bounds, out);
        assert(find(out, "fn hello(π: i32)") >= 0);
        assert(find(out, "(2/3)") >= 0 && find(out, "Example here") >= 0);
        assert(find(out, "─────") >= 0 && (find(out, "┌") >= 0) == popup);
        let x = if popup { 16 } else { 15 };
        let y = if popup { 9 } else { 10 };
        assert(tui::cell_at(f, x, y+1).style.fg == tui::RESET);
        assert(tui::cell_at(f, x, y).style.bg == tui::get_style(f.theme, "ui.selection").bg);
        assert(tui::cell_at(f, x+5, y).style.bg == tui::get_style(f.theme, "ui.selection").bg);
        assert(tui::cell_at(f, x+6, y).style.bg != tui::get_style(f.theme, "ui.selection").bg);
        out.clear();
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 3, 2, tui::CursorShape.Bar);
        tui::hover(f, "**Hello** world");
        tui::snapshot(f, f.bounds, out);
        assert(!f.popup_scrollable && tui::inside(f.popup_area, 3, 3));
        assert(!tui::inside(f.popup_area, 3, 2));
        assert(find(out, "Hello world") >= 0 && (find(out, "┌") >= 0) == popup);
        assert(find(out, "Hover") < 0);
        out.clear();
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 3, 2, tui::CursorShape.Bar);
        tui::hover(f, "Another response", 0, "analyzer", 1, 2);
        tui::snapshot(f, f.bounds, out);
        assert(find(out, "[2/2] analyzer") >= 0 && find(out, "Another response") >= 0);
        assert(find(out, "────────────────") >= 0);
        out.clear();
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 3, 2, tui::CursorShape.Bar);
        tui::text_popup(f, "▸ Locals\nfoo: text = **literal**\nbar = 42", tui::PopupKind.Variables);
        tui::snapshot(f, f.bounds, out);
        assert(find(out, "▸ Locals") >= 0 && find(out, "foo: text = **literal**") >= 0);
        assert(find(out, "bar = 42") >= 0 && find(out, "Variables") < 0);
        assert((find(out, "┌") >= 0) == popup);
        let x0 = if popup { 4 } else { 3 };
        let scope = tui::cell_at(f, x0, x0).style;
        assert(scope == tui::patch(tui::themed(f, "ui.popup"), tui::get_style(f.theme, "ui.linenr.selected")));
        out.clear();
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 5, 3, tui::CursorShape.Bar);
        tui::text_popup(f, "error parsing pattern 0", tui::PopupKind.InvalidRegex);
        tui::snapshot(f, f.bounds, out);
        assert(find(out, "error parsing pattern 0") >= 0 && find(out, "Invalid regex") < 0);
        assert(f.popup_area.x == 5 && f.popup_area.y == 4 && f.popup_area.height == (if popup { 3 } else { 1 }));
        out.clear();
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 3, 2, tui::CursorShape.Bar);
        tui::completion(f, "one\ntwo", 0, "**hello**");
        assert(tui::area(f.popup_area) == 0 && !f.popup_scrollable);
        assert(tui::item_at(f, 4, if menu { 4 } else { 3 }) == 0);
        let first = f.list_area.x;
        // Near the top, both panels would open below the cursor.
        tui::signature_help(f, "calculate(a, b)", "");
        assert(!f.popup_attached && tui::area(f.popup_area) == 0);
        tui::snapshot(f, f.bounds, out);
        assert(find(out, "hello") >= 0 && find(out, "two") >= 0 && find(out, "calculate") < 0);
        out.clear();
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 15, 2, tui::CursorShape.Bar);
        tui::completion(f, "one\ntwo", 1);
        assert(first == f.list_area.x && f.cursor.x == 15);
        // Away from the edge the signature fits above the menu.
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 3, 12, tui::CursorShape.Bar);
        tui::completion(f, "one\ntwo", 1);
        tui::signature_help(f, "calculate(a, b)", "");
        assert(f.popup_attached && !tui::intersects(f.popup_area, f.completion_area));
        tui::snapshot(f, f.bounds, out);
        assert(find(out, "calculate(a, b)") >= 0 && find(out, "two") >= 0);
        out.clear();
    }
    assert(tui::view_option(opts, layout, tui::Setting.PopupBorder, tui::Access.Set, "none", out));
    tui::terminal_options(opts);
    tui::begin_frame(f, 30, 10, "default");
    tui::set_cursor(f, 0, 0, tui::CursorShape.Bar);
    tui::signature_help(f, "f()\n\none\ntwo\nthree\nfour\nfive\nsix\nseven", "", 0, 1, 0, 1, 999);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "f()") < 0 && find(out, "seven") >= 0 && f.popup_scrollable);
    assert(tui::inside(f.popup_area, 0, 1) && f.popup_pages == 1);
    tui::begin_frame(f, 30, 10, "default");
    tui::set_cursor(f, 2, 1, tui::CursorShape.Bar);
    tui::hover(f, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine", 1);
    assert(f.popup_scrollable && tui::inside(f.popup_area, 2, 2) && f.popup_pages == 1);
    // Hover measures at least ten columns even when the visible paragraph
    // only has six. Preserve the measured height and reflow at six.
    tui::begin_frame(f, 10, 12, "default");
    tui::set_cursor(f, 7, 0, tui::CursorShape.Bar);
    tui::hover(f, "a short example of text over two lines");
    assert(f.popup_area == tui::rect(0, 1, 8, 6) && !f.popup_scrollable);
    out.clear();
    tui::snapshot(f, f.popup_area, out);
    assert(find(out, " exampl ") >= 0 && find(out, " e of ") >= 0);
    // With just two rows below the cursor the signature's padding fills
    // the card. Only the scrollbar remains visible.
    tui::begin_frame(f, 24, 8, "default");
    tui::set_cursor(f, 7, 5, tui::CursorShape.Bar);
    tui::signature_help(f, "fn name(x: i32)\n\nDocumentation", "rust");
    assert(f.popup_area.y == 6 && f.popup_area.height == 2 && f.popup_scrollable);
    out.clear();
    tui::snapshot(f, f.popup_area, out);
    assert(find(out, "fn") < 0 && find(out, "▐") >= 0);
}

fn test_signature_layout() {
    var f = tui::Frame {};
    let words = "f(x: i32)\n\nOverlapping counterexample. Reading std values is an important thing to regularly measure; underlying buffers are dynamic.";
    tui::begin_frame(f, 52, 22, "default");
    tui::set_cursor(f, 7, 11, tui::CursorShape.Bar);
    tui::signature_help(f, words, "rust");
    // The fork sizes this card from the widest wrapped row, 46 columns.
    assert(f.popup_area == tui::rect(2, 4, 48, 7));
    let tabbed = "fn\tf(x: i32)\n\n\x60\x60\x60rust\nlet\tx = 3;\n\x60\x60\x60";
    let completion = "**Other** documentation";
    for pass in 3 {
        tui::begin_frame(f, 90, 25, "default");
        tui::set_cursor(f, 7, 12, tui::CursorShape.Bar);
        tui::completion(f, "one\ntwo", 0, completion);
        tui::signature_help(f, tabbed, "rust", if pass == 2 { -1 } else { 5 }, 11);
        assert(f.popup_source == completion);
        assert(f.signature.source_len == tabbed.len && f.signature.width == 15);
        assert(f.signature.bytes[..tabbed.len] == tabbed);
        var out: u8[>..] = [];
        tui::snapshot(f, f.popup_area, out);
        assert(find(out, "fn    f(x: i32)") >= 0 && find(out, "let    x = 3;") >= 0);
        let selected = tui::get_style(f.theme, "ui.selection").bg;
        let x = f.popup_area.x+1;
        let y = f.popup_area.y+1;
        assert(tui::cell_at(f, x+7, y).style.bg != selected);
        assert((tui::cell_at(f, x+8, y).style.bg == selected) == (pass < 2));
        assert(tui::cell_at(f, x+14, y).style.bg != selected);
    }
    f.syntax_generation -= 1;
    tui::ensure_syntax_generation(f);
    assert(f.signature.bytes.len == 0 && f.popup_source.len == 0);
    tui::signature_help(f, tabbed, "rust");
    assert(f.signature.bytes.len > 0);
    tui::begin_frame(f, 90, 25, "base16_terminal");
    assert(f.signature.bytes.len == 0);
}

fn test_command_suggestions() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    tui::begin_frame(f, 96, 16, "default");
    tui::prompt(f, ":", "w", 1);
    tui::prompt_suggestions(f, "write\nwrite-all\nwrite!\nwrite-quit", 2, "Write to disk\nAliases: w");
    assert(f.cursor.x == 2 && f.cursor.y == 15);
    tui::snapshot(f, tui::rect(0, 13, 96, 3), out);
    assert(starts_with(out, "write") && find(out, "write!") == 32 && find(out, "write-all") == 97);
    assert(find(out, ":w") >= 0);
    out.clear();
    tui::snapshot(f, tui::rect(0, 0, 96, 13), out);
    assert(find(out, "Write to disk") >= 0 && find(out, "Aliases: w") >= 0);
    out.clear();
    tui::begin_frame(f, 40, 4, "default");
    tui::prompt(f, ":", "", 0);
    tui::prompt_suggestions(f, "aa\nbb\ncc\ndd\nee\nff", 4);
    tui::snapshot(f, f.bounds, out);
    assert(starts_with(out, "dd") && find(out, "ee") >= 0 && find(out, "aa") < 0);

    tui::begin_frame(f, 96, 8, "default");
    tui::set_style(f.theme, "ui.menu.selected", tui::Style { fg: 0xab01cd, .. });
    tui::set_style(f.theme, "ui.text.directory", tui::Style { fg: 0xfee100, .. });
    tui::set_style(f.theme, "ui.text.symlink", tui::Style { fg: 0x00eeff, .. });
    let kinds = [walk::EntryKind.Directory, walk::EntryKind.Symlink, walk::EntryKind.Directory];
    tui::prompt_suggestions(f, "src/\nlink/\nselected/", 2, "", kinds);
    assert(tui::cell_at(f, 0, 6).style.fg == 0xfee100);
    assert(tui::cell_at(f, 32, 6).style.fg == 0x00eeff);
    assert(tui::cell_at(f, 64, 6).style.fg == 0xab01cd);

    // On a very short terminal the prompt overwrites the documentation
    // border, leaving the last description line visible directly above it.
    tui::begin_frame(f, 28, 4, "default");
    tui::prompt_suggestions(f, "write", 0, "Write to disk\nAliases: w");
    tui::prompt(f, ":", "w", 1);
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "Aliases: w") >= 0 && find(out, ":w") >= 0);
}

fn test_bufferline() {
    var layout: u8[>..] = [];
    var docs = [editor::Document {}, editor::Document {}, editor::Document {}];
    var opts = tui::Options {};
    var f = tui::Frame {};
    var out: u8[>..] = [];
    docs[0].path.append("/work/abc.goose");
    docs[1].active = false;
    docs[2].branch.pending = true;
    tui::begin_frame(f, 90, 10, "default");
    assert(tui::view_option(opts, layout, tui::Setting.Bufferline, tui::Access.Get, "", out) && out == "never");
    out.clear();
    assert(tui::bufferline(f, docs, 2, opts.bufferline) == tui::screen(90, 10));
    assert(tui::view_option(opts, layout, tui::Setting.Bufferline, tui::Access.Set, "multiple", out));
    assert(tui::bufferline(f, docs[..2], 0, opts.bufferline) == tui::screen(90, 10));
    assert(tui::bufferline(f, docs, 2, opts.bufferline) == tui::rect(0, 1, 90, 8));
    tui::snapshot(f, tui::rect(0, 0, 90, 1), out);
    assert(starts_with(out, " abc.goose  [scratch][+] "));
    assert(tui::view_option(opts, layout, tui::Setting.Bufferline, tui::Access.Set, "always", out));
    assert(tui::bufferline(f, docs[..2], 0, opts.bufferline) == tui::rect(0, 1, 90, 8));
}

fn test_completion_preview() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    let original = vp;
    let opts = tui::Options { scrolloff: 0, line_numbers: false, revision: 602, .. };
    let text = "prin\nx = p\n";
    let ranges = [hx::point(4), hx::point(10)];
    let edits = [svc::Edit { start: 0, end: 4, a: 0, b: 7 }, svc::Edit { start: 9, end: 10, a: 0, b: 7 }];
    var out: u8[>..] = [];
    tui::begin_frame(f, 40, 9, "default");
    tui::highlight_style(f, 5, 6, tui::Style { bg: 0x123456, .. });
    tui::draw_completion_view(f, tui::screen(40, 9), vp, text, ranges, 1, "", editor::Mode.Insert, true, true, opts,
                              edits, "println");
    assert(vp == original && ranges[1].head == 10);
    assert(tui::cell_at(f, 0, 1).style.bg == 0x123456);
    assert(tui::source_byte(f, 0, 1) == 5 && tui::source_byte(f, 9, 1) == 9);
    tui::snapshot(f, f.bounds, out);
    assert(starts_with(out, "println") && find(out, "x = println") >= 0);
    assert(f.cursor.x == 11 && f.cursor.y == 1);
    tui::begin_frame(f, 40, 9, "default");
    let snippet = [svc::Edit { start: 0, end: 4, a: 0, b: 8 }];
    let active = [hx::range(6, 7)];
    tui::draw_completion_view(f, tui::screen(40, 9), vp, text, ranges[..1], 0, "", editor::Mode.Insert, true, true,
                              opts, snippet, "fn\nfoo()", active, 0);
    assert(f.cursor.x == 3 && f.cursor.y == 1 && tui::source_byte(f, 0, 2) == 5);
    tui::begin_frame(f, 40, 9, "default");
    let stale = [svc::Edit { start: 9, end: 88, a: 0, b: 6 }];
    tui::draw_completion_view(f, tui::screen(40, 9), vp, text, ranges, 1, "", editor::Mode.Insert, true, true, opts,
                              stale, "stale!");
    out.clear();
    tui::snapshot(f, f.bounds, out);
    assert(starts_with(out, "prin ") && find(out, "stale!") < 0);
}

fn test_preview_revisions() {
    let row = "pr + more\r\n";
    var text: u8[>..] = [];
    for i in 3000 { text.append(row); }
    var opts = tui::Options { soft_wrap: true, syntax: false, revision: 6209, .. };
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var expected: u8[>..] = [];
    var last = -1;
    for indexed in [true, false] {
        opts.revision += 1;
        if indexed { hx::index_lines(text, opts.revision); }
        else { hx::invalidate_lines(); }
        for label, i in ["print!", "print!", "pre\nse", "proper", "proper", "書", "a\nb\nc", ""] {
            let first = row.len*(if i < 5 { 1000 } else { 22 });
            let second = row.len*(if i == 6 { 1904 } else { 2970 });
            let ranges = [hx::point(first+2), hx::point(second+2)];
            let edits = [svc::Edit { start: first, end: first+2, a: 0, b: label.len },
                         svc::Edit { start: second, end: second+2, a: 0, b: label.len }];
            expected.clear();
            expected.append(text[..first]);
            expected.append(label);
            expected.append(text[first+2..second]);
            expected.append(label);
            expected.append(text[second+2..]);
            tui::begin_frame(f, 50, 12, "default");
            tui::draw_completion_view(f, f.bounds, vp, text, ranges, 1, "a", editor::Mode.Insert, true, true, opts, edits, label);
            assert((last == f.provisional_snapshot) == (i == 1 || i == 4));
            last = f.provisional_snapshot;
            assert(f.provisional_text == expected);
            let cache = f.provisional_view.cache;
            let cursor = hx::cursor(expected, f.provisional_ranges[1]);
            assert(cache.cursor == cursor && cache.revision == last);
            assert(cache.row == hx::line_number(expected, cursor));
            assert(cache.start == hx::line_start(expected, cursor) && cache.end == hx::line_end(expected, cursor));
            assert(cache.lines == hx::line_count(expected));
            assert(hx::lines_indexed(text.len, opts.revision) == indexed);
        }
        text[0] = 'x';
    }
}

fn test_markdown_layout() {
    var f = tui::Frame {};
    var doc = tui::Markdown {};
    var rows: tui::TextLine[>..] = [];
    tui::begin_frame(f, 80, 24, "default");
    let measured, estimated = tui::text_required_size("0123456789\nshort\n", 5);
    assert(measured == 5 && estimated == 4);
    let _ = tui::layout_markdown(f, doc, "0123456789", 5, rows);
    assert(doc.measured_rows == 3 && rows.len == 2);
    let source = "# Heading\nParagraph &amp; &#x1f642; **bold** *em* ~~old~~\n\n3. one\n   - nested\n3. two\n\n---\n[`link`](https://example.com/a_(b))";
    let width = tui::layout_markdown(f, doc, source, 75, rows);
    assert(doc.text == "Heading\n\nParagraph & 🙂 bold em old\n\n3. one\n  • nested\n4. two\n\n───\n\nlink");
    assert(width > 20 && rows.len == 11);
    var cursor = tui::OverlayCursor {};
    let strong = tui::overlay_at(cursor, doc.spans, find(doc.text, "bold"));
    let emphasis = tui::overlay_at(cursor, doc.spans, find(doc.text, "em"));
    let struck = tui::overlay_at(cursor, doc.spans, find(doc.text, " old")+1);
    assert((struck.add & tui::CROSSED_OUT) != 0);
    assert((strong.add & tui::BOLD) != 0 && (emphasis.add & tui::ITALIC) != 0);
    assert(f.popup_source == source && f.popup_rows.len == 11);
    let same = tui::layout_markdown(f, doc, source, 75, rows);
    assert(same == width && rows.len == 11);
    let narrow = tui::layout_markdown(f, doc, source, 10, rows);
    assert(narrow <= 10 && rows.len > 11);
    f.syntax_generation -= 1;
    tui::ensure_syntax_generation(f);
    assert(f.popup_source.len == 0);
    f.color_swatches = false;
    f.color_values = false;
    let color = "`#abc`";
    let _ = tui::layout_markdown(f, doc, color, 30, rows, true);
    assert(doc.text == "#abc");
    f.color_swatches = true;
    let _ = tui::layout_markdown(f, doc, color, 30, rows, true);
    assert(doc.text == "■ #abc");
    // Only a hover shows the colors that its text names.
    let _ = tui::layout_markdown(f, doc, color, 30, rows);
    assert(doc.text == "#abc");
    tui::begin_frame(f, 80, 24, "base16_default");
    assert(f.popup_source.len == 0);
    tui::parse_markdown(doc, f.theme, "\\* literal \\* x_y_z ` code ` <code>A_B</code> <https://helix-editor.com>");
    assert(doc.text == "* literal * x_y_z code A_B https://helix-editor.com");
    tui::parse_markdown(doc, f.theme, "[One][tWO], ![alt](url), [two][], [missing]\n\n[two]: /page");
    assert(doc.text == "One, alt, two, [missing]");
    tui::parse_markdown(doc, f.theme, "[One][tWO]\n\n~~~\n[two]: /page\n~~~");
    assert(doc.text == "[One][tWO]\n\n[two]: /page");
    tui::parse_markdown(doc, f.theme, "Header\n===\n\nOther\n---\n\n---\n\n<b>****Name****</b>");
    assert(doc.text == "Header\n\nOther\n\n───\n\nName");
    tui::parse_markdown(doc, f.theme, "&eacute; &#x200D; &#39; &fjlig; &NotEqualTilde; &unknown;");
    assert(doc.text == "é  ' fj ≂̸ &unknown;");
    // Code, HTML and links isolate their punctuation from outer emphasis.
    tui::parse_markdown(doc, f.theme, "**outer *inner*** and ~removed~.\n\n`a\n   b` <b>name</b>");
    assert(doc.text == "outer inner and removed.\n\na    b name");
    cursor = tui::OverlayCursor {};
    assert((tui::overlay_at(cursor, doc.spans, 0).add & tui::BOLD) != 0);
    let inner = tui::overlay_at(cursor, doc.spans, 6).add;
    assert((inner & tui::ITALIC) != 0 && (inner & tui::BOLD) == 0);
    assert((tui::overlay_at(cursor, doc.spans, 16).add & tui::CROSSED_OUT) != 0);
    tui::parse_markdown(doc, f.theme, "[One][FoO bar] ![alt](a(b)) [bad](a b)\n\n[foo\n  bar]:\n<my url>\n  'title'");
    assert(doc.text == "One alt [bad](a b)");
    tui::parse_markdown(doc, f.theme, "[outer [inner](url)](url)\n\n<https://helix-editor.com>");
    assert(doc.text == "[outer inner](url)\n\nhttps://helix-editor.com");
    tui::parse_markdown(doc, f.theme, "1. Alpha\n   - nested\n2. Two\n\n   More info\n\n3. Three");
    assert(doc.text == "1. Alpha\n\n  • nested\n2. Two\n\nMore info\n\n3. Three\n");
    tui::parse_markdown(doc, f.theme, "> ## Header\n>\n> - A\n>   - B\n\n    a\tb\n    c");
    assert(doc.text == "Header\n\n• A\n  • B\n\na    b\nc");
    tui::parse_markdown(doc, f.theme, "<div>\n<strong>body</strong>\n</div>\n\nNext");
    assert(doc.text == "<div><strong>body</strong></div>Next");
    tui::parse_markdown(doc, f.theme, "<code>\n\n**#abc**\n\n~~~rust\na\nb\n~~~", true, true);
    assert(doc.text == "■ #abc\n\nab" && doc.code.len == 0);
    tui::parse_markdown(doc, f.theme, "<code>**#abc**</code>", true, true);
    assert(doc.text == "#abc");
    var unmatched: u8[>..] = [];
    for _ in 12000 { unmatched.push('<'); }
    unmatched.push('>');
    tui::parse_markdown(doc, f.theme, unmatched);
    assert(doc.text == unmatched);
    f.color_values = true;
    tui::render_markdown(f, doc, "~~~css\n.foo {\tcolor: red;\tbackground: #00f; }\n~~~", true);
    assert(doc.text == ".foo {    color: ■ red;    background: ■ #00f; }");
    assert(doc.offsets.len == 2 && doc.code.len == 1);
    assert(doc.tabs.len == 2 && doc.raw == ".foo {\tcolor: red;\tbackground: #00f; }");
    var overlay = tui::OverlayCursor {};
    for c in ["red", "#00f"] {
        let start = find(doc.text, c);
        let style = tui::overlay_at(overlay, doc.spans, start);
        assert(style.bg == (if c == "red" { 0xff0000 } else { 0x0000ff }));
    }
}

fn test_modal_select() {
    var f = tui::Frame {};
    var out: u8[>..] = [];
    tui::begin_frame(f, 96, 24, "default");
    tui::workspace_trust(f, 1);
    tui::snapshot(f, f.bounds, out);
    assert(find(out, "Trust this workspace?") >= 0);
    assert(find(out, "execute arbitrary code") >= 0);
    assert(find(out, "`.helix/*`") >= 0);
    assert(f.list_count == 2 && f.list_area.height == 2 && f.list_area.width == 80);
    let at = f.list_area;
    assert(tui::item_at(f, at.x+1, at.y+1) == 1);
    let selected = tui::cell_at(f, at.x+1, at.y+1);
    assert(selected.style.bg == tui::get_style(f.theme, "ui.menu.selected").bg);
    let choices = "A\nB\nC\nD\nE\nF\nG\nH\nI\nJ\nK\nL\nM";
    for i in [0, 10, 11, 12, 11, 10, 9, 3, 2, 1, 0] {
        tui::begin_frame(f, 96, 24, "default");
        tui::select_dialog(f, "Select action", choices, i);
        assert(f.list_count == 13 && f.list_area.height == 10);
        if i >= 3 && i <= 9 { assert(f.list_offset == 3); }
        if i <= 2 { assert(f.list_offset == i); }
    }
    assert(f.menu_source == choices && f.menu_items.len == 13 && f.menu_columns.len == 1);
    tui::begin_frame(f, 96, 24, "default");
    tui::set_cursor(f, 15, 2, tui::CursorShape.Block);
    let _ = tui::menu(f, "Apply changes\nExtract function", 1);
    assert(f.list_count == 2 && f.list_area == tui::rect(15, 3, 18, 2));
    assert(tui::item_at(f, 16, 4) == 1 && tui::cell_at(f, 16, 4).glyph == 'E');
    assert(tui::cell_at(f, 16, 4).style.bg == selected.style.bg);
}

fn test_completion_pages() {
    var full = tui::Frame {};
    var page = tui::Frame {};
    var items: u8[>..] = [];
    var offsets: i64[>..] = [];
    var styles: i64[>..] = [];
    for i in 127 {
        offsets.push(items.len);
        format(items, "entry🪿", i, "\tmethod\n");
        styles.push(if i%3 == 0 { 0xff5566 } else if i%5 == 0 { -2 } else { -1 });
    }
    offsets.push(items.len);
    var rev = 0;
    for total in [127, 51, 9, 127] {
        rev++;
        for height in [24, 9, 14, 5, 24] {
            for selected in [-1, 0, 1, total-1, total-2, 3, 7, 8, 2, 1, 0] {
                tui::begin_frame(full, 93, height, "default");
                tui::begin_frame(page, 93, height, "default");
                tui::set_cursor(full, 5, 1, tui::CursorShape.Block);
                tui::set_cursor(page, 5, 1, tui::CursorShape.Block);
                let first, end = tui::menu_page(page, total, selected);
                let visible = items[offsets[first]..offsets[end]-1];
                tui::completion(full, items[..offsets[total]-1], selected, "help", styles[..total], [25, 10], rev);
                tui::completion(page, visible, selected, "help", styles[first..end], [25, 10], rev, first, total);
                assert(page.menu_items.len <= 10 && page.menu_total == total);
                assert(page.cells == full.cells && page.glyphs == full.glyphs);
                assert(page.list_count == full.list_count && page.list_area == full.list_area);
                assert(page.list_offset == full.list_offset && page.menu_scroll == full.menu_scroll);
            }
        }
    }
}

fn test_menu_metrics() {
    var f = tui::Frame {};
    var items: u8[>..] = [];
    for i in 2500 {
        if i > 0 { items.push('\n'); }
        format(items, "entry", i, "\tmethod");
    }
    // An option hidden by the fuzzy query determines both column widths.
    // Moving the cursor should only reformat the ten displayed entries.
    for selected in [0, 2499, 2498, 1] {
        tui::begin_frame(f, 92, 24, "default");
        tui::set_cursor(f, 5, 0, tui::CursorShape.Block);
        tui::completion(f, items, selected, "", [], [26, 10], 100);
        assert(f.list_count == 2500 && f.list_area.width == 40 && f.list_area.height == 10);
        assert(f.menu_source.len == 0 && f.menu_revision == 100);
        let line = f.list_area.y+selected-f.list_offset;
        assert(tui::cell_at(f, f.list_area.x+28, line).glyph == 'm');
        assert(tui::item_at(f, 6, line) == selected);
    }
    // A replacement from the server invalidates the original offsets.
    // Completion items with no reported kind retain an empty second cell.
    tui::begin_frame(f, 92, 24, "default");
    tui::set_cursor(f, 5, 0, tui::CursorShape.Block);
    tui::completion(f, "foo\nfood", 1, "", [], [0;2], 101);
    assert(f.list_count == 2 && f.list_area.width == 7 && f.list_offset == 0);
    assert(tui::item_at(f, 6, 2) == 1 && tui::cell_at(f, 9, 2).glyph == 'd');
}

fn check_visual_offsets(text: const u8[:], hints: const tui::Inlay[:], opts: const tui::Options&,
                        width: i64, height: i64) {
    var rows: tui::VisualLine[>..] = [];
    let line_count = hx::line_count(text);
    for line in line_count {
        let start = hx::line_pos(text, line);
        let end = hx::line_end(text, start);
        tui::format_line(rows, text, line, start, end, width, opts, hints);
    }
    for source, i in rows {
        let vp = tui::Viewport { top: source.line, wrap_offset: source.part,
                                 width: width, height: height, .. };
        if tui::wraps(width, opts) {
            for dest, j in rows {
                var view = vp;
                tui::follow_wrapped(text, view, opts, dest.start, dest.line, hints);
                let expected = rows[tui::scroll_to(i, j, height, opts.scrolloff)];
                assert(view.top == expected.line && view.wrap_offset == expected.part);
            }
        }
        assert(tui::last_visual_line(text, vp, opts, hints) == min(height-1, rows.len-i-1));
        for delta in [-100000, -3, -1, 0, 1, 2, 5, 100000] {
            let at = clamp(i+delta, 0, rows.len-1);
            let dst = rows[at];
            let seen = tui::visual_offset(text, vp, opts, delta, hints);
            assert(seen.moved == at-i && seen.line == dst.line && seen.part == dst.part);
            assert(seen.byte == dst.start);
            let expected = if i+delta >= rows.len { text.len } else { dst.start };
            assert(tui::viewport_line(text, vp, opts, delta, -1, hints) == expected);
            var view = vp;
            tui::scroll_rows(text, view, opts, delta, hints);
            assert(view.top == dst.line && view.wrap_offset == dst.part);
        }
        var view = tui::Viewport { width: width, height: height, .. };
        tui::align_view(text, view, opts, source.start, height/2, hints);
        let target = rows[max(0, i-height/2)];
        assert(view.top == target.line && view.wrap_offset == target.part);
    }
}

fn test_visual_offsets() {
    let source = "    a\tb界cd long words é ff\r\n\r\nabc\ndefghijklmnopqrstuv\n";
    let hints = [tui::Inlay { pos: 4, start: 0, end: 4, columns: 4, .. }];
    let no_hints: tui::Inlay[0] = [];
    for wrap in [false, true] {
        let opts = tui::Options { soft_wrap: wrap, revision: 1201, .. };
        hx::index_lines(source, opts.revision);
        for width in [8, 11, 14, 24, 90] {
            check_visual_offsets(source, no_hints, opts, width, 5);
            check_visual_offsets(source, hints, opts, width, 8);
        }
    }
    let opts = tui::Options {};
    for distance in [0, 1, 2, 7] {
        let wrapped = tui::Options { scrolloff: distance, soft_wrap: true, .. };
        for height in [1, 2, 3, 6, 9, 24] {
            check_visual_offsets(source, hints, wrapped, 11, height);
        }
    }
    var vp = tui::Viewport { left: 3, .. };
    tui::measure_viewport(source, vp, opts, tui::rect(0, 0, 80, 24));
    assert(vp.gutter == 7 && vp.width == 73 && vp.height == 23);
    assert(tui::viewport_line(source, vp, opts, 0) == 3);
    assert(tui::viewport_line(source, vp, opts, 0, 0) == 0);
    assert(tui::viewport_line(source, vp, opts, 0, 5, hints) == 3);
    assert(tui::viewport_line(source, vp, opts, 0, 8, hints) == 4);
    assert(tui::viewport_line(source, vp, opts, 0, 9, hints) == 5);
    assert(tui::viewport_line(source, vp, opts, 1) == hx::line_pos(source, 1));
    check_visual_offsets("", no_hints, opts, 8, 2);
    var narrow = tui::Options { soft_wrap: true, .. };
    narrow.wrap_at_text_width = true;
    narrow.text_width = 12;
    let exact = "abcdefghijkl";
    var display: tui::VisualLine[>..] = [];
    tui::format_line(display, exact, 0, 0, exact.len, 30, narrow, no_hints);
    assert(display.len == 1 && display[0].end == exact.len+1);
    display.clear();
    tui::format_line(display, exact, 0, 0, exact.len, 12, narrow, no_hints);
    assert(display.len == 2 && display[1].start == exact.len);
}

// Port of ui/editor/render_cache/tests.rs. Repaint the same set of panes
// from scratch and compare every cell, including wide glyph tails, source
// offsets and overlays. Change a preceding pane to shift UTF-8 byte offsets.
fn cache_scene(f: tui::Frame&, vp: tui::Viewport&, step: i64, tick: i64, fresh: bool) {
    tui::begin_frame(f, 114, 15, if step < 15 { "default" } else { "gruvbox" });
    if fresh {
        f.render_entries.clear();
        f.render_cells.clear();
        f.render_bytes.clear();
    }
    f.terminal_focused = step != 12;
    var left = tui::Viewport {};
    let defaults = tui::Options {};
    let other = if tick == 0 { "🚦" } else { "新しいテキスト" };
    tui::draw_view(f, tui::rect(0, 0, 38, 14), left, other, [hx::point(0)], 0,
                   "side", editor::Mode.Normal, false, false, defaults);
    let text = if step < 8 { "alpha 界 beta\n\tbar()\nlast\n" }
               else { "alpha 界 BETA\n\tbar()\nlast\n" };
    var opts = tui::Options { diagnostic_view: 23, soft_wrap: true,
                              color_values: true, revision: if step < 8 { 9000 } else { 9001 }, .. };
    opts.spinner_ms = tick*100;
    opts.register = if tick == 0 { 0 } else { 'y' };
    opts.status.right = [21, 16];
    if step >= 1 { tui::inlay(f, 6, if step < 2 { "● x" } else { "● y" }); }
    if step >= 3 { tui::highlight(f, 6, 9, if step == 3 { "ui.highlight" } else { "ui.selection" }); }
    if step >= 5 { tui::document_color(f, 10, 14, 1.0, if step < 6 { 0.1 } else { 0.9 }, 0.2, 1.0); }
    if step >= 7 { tui::hunk(f, 0, 1, "add"); }
    if step >= 9 { opts.whitespace = true; }
    if step >= 10 { opts.cursorcolumn = true; }
    if step == 14 { tui::breakpoint(f, 1, true, true); }
    if step >= 16 { opts.cursor_smear = true; opts.cell_width = 10; opts.cell_height = 20; }
    if step >= 17 { opts.follow_cursor = false; vp.top = 1; }
    if step >= 18 { opts.code_action_hint = true; opts.gutters = [0, 4, 1, 2, 1, 3]; }
    if step >= 19 { opts.cursor_normal = tui::CursorShape.Bar; }
    let ranges = [hx::point(0), hx::range(6, if step < 11 { 9 } else { 14 })];
    let path = if step == 13 { "file.txt" } else { "file.goose" };
    tui::draw_view(f, tui::rect(39, 0, if step == 20 { 60 } else { 75 }, 14),
                   vp, text, ranges, if step >= 21 { 0 } else { 1 }, path,
                   if step == 22 { editor::Mode.Insert } else { editor::Mode.Normal }, tick > 0, step != 23, opts);
}

fn test_render_cache() {
    var cached = tui::Frame {};
    var fresh = tui::Frame {};
    var vp = tui::Viewport {};
    var plain = tui::Viewport {};
    for step in 25 {
        let before = cached.render_hits;
        for tick in 2 {
            cache_scene(cached, vp, step, tick, false);
            cache_scene(fresh, plain, step, tick, true);
            assert(cached.cells == fresh.cells);
            assert(cached.glyphs == fresh.glyphs);
            assert(cached.cursor == fresh.cursor && cached.cursor_target == fresh.cursor_target);
            assert(vp.top == plain.top && vp.left == plain.left && vp.wrap_offset == plain.wrap_offset);
            // Simulate overlapping popups, which must not enter the cache.
            tui::fill(cached, tui::rect(60, 0, 10, 5), cached.base);
        }
        if step == 14 { assert(cached.render_hits == before); }
        else { assert(cached.render_hits > before); }
        assert(cached.render_entries.len == 1);
    }
    // More distinct pane identities than slots, sharing one arena. Touch
    // the oldest pane before eviction so its next draw is still a hit.
    for view in [0, 1, 2, 3, 4, 5, 6, 7, 0, 8, 0] {
        let opts = tui::Options { diagnostic_view: view, revision: 9999, .. };
        tui::begin_frame(cached, 42, 8, "default");
        tui::draw_view(cached, cached.bounds, vp, "αβ", [hx::point(0)], 0, "a", editor::Mode.Normal, false, true, opts);
        assert(cached.render_entries.len <= 8);
        assert(cached.render_cells.len == cached.render_entries.len*42*7);
    }
    assert(cached.render_entries.len == 8);
    for &entry in cached.render_entries { assert(entry.key.options.diagnostic_view != 1); }
    // Force eviction by byte cost before the slot limit, then verify that
    // an oversized window can be drawn without discarding the other panes.
    for view in 10..14 {
        let opts = tui::Options { diagnostic_view: view, revision: 9999, .. };
        tui::begin_frame(cached, 800, 100, "default");
        tui::draw_view(cached, cached.bounds, vp, "αβ", [hx::point(0)], 0, "a", editor::Mode.Normal, false, true, opts);
    }
    assert(cached.render_entries.len == 3);
    let oversize = tui::Options { diagnostic_view: 16, revision: 9999, .. };
    tui::begin_frame(cached, 1300, 210, "default");
    tui::draw_view(cached, cached.bounds, vp, "αβ", [hx::point(0)], 0, "a", editor::Mode.Normal, false, true, oversize);
    assert(cached.render_entries.len == 3);
    assert(bytes_of(cached.render_cells).len+cached.render_bytes.len <= 8*1024*1024);
}
