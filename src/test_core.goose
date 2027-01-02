import core.helix_vectors;
import core.wrap;
import core.increment.date_time;
import core.increment;
import core.increment.integer;
import core.object;
import core.syntax.textobject_cache;
import core.syntax.predicates;
import std;
import core.search.matcher;
import core.search.compiler;
import core.search.parser;
import core.search.classes;
import core.indent;
import core.comment;
import core.comment.tokens;
import stdx.token_list;
import core.comment.dispatch;
import core.transaction;
import core.auto_pairs;
import core.case_conversion;
import core.match_brackets;
import core.search;
import core.search.preview;
import core.surround;
import core.textobject;
import core.movement;
import core.selection;
import core.position;
import core.graphemes;
import core.unicode_tests;
import core.chars;
import core.line_ending;

fn utf8_offset_tests() {
    var text: u8[>..] = [];
    assert(hx::utf8_length(text) == 0 && hx::utf8_offset(text, 0) == 0);
    for s in ["abcdefgh", "ββββ", "漢字人", "🍎🐻🙂", "é🇧🇪🥳x👩‍💻"] {
        text.clear();
        for _ in 120 { text.append(s); }
        var byte = 0;
        var count = 0;
        while byte < text.len {
            assert(hx::utf8_length(text[..byte]) == count);
            assert(hx::utf8_offset(text, count) == byte);
            byte = hx::next_char(text, byte);
            count += 1;
        }
        assert(hx::utf8_length(text) == count);
        assert(hx::utf8_offset(text, count) == text.len);
        assert(hx::utf8_offset(text, count+1) == -1);
    }
}

fn main() {
    utf8_offset_tests();
    display_cells();
    upstream_vectors();
    wrap_tests();
    date_tests();
    increment_tests();
    capture_cache_tests();
    reverse_tests();
    reverse_window_tests();
    motion_scan_tests();
    search_tests();
    find_tests();
    motion_tests();
    object_batch_tests();
    pattern_tests();
    literal_tests();
    literal_probe_tests();
    branched_search_tests();
    literal_capture_tests();
    repeated_capture_tests();
    character_class_tests();
    repetition_tests();
    var program = hxre::Program {};
    var err: u8[>..] = [];
    assert(hxre::compile(program, "(?i)A[0-9]+|b{3,5}", true, false, err));
    indent_tests();
    comment_tests();
    pair_tests();
    assert(hx::textobject_pair("(hello)", hx::point(2), 40, false, 1) == hx::range(1, 6));
    assert(hx::textobject_pair("a[{2]}\na_", hx::range(0, 1), -1, true, 1) == hx::range(0, 1));
    assert(hx::find_char("abc", hx::point(0), 99, 1, true, false) == hx::range(0, 3));
    assert(hx::move_word("abc def", hx::point(0), 1, true, false, hx::Words.Word, false) == hx::range(0, 4));
    assert(hx::move_paragraph("abc\n\ndef", hx::point(0), 1, false) == hx::range(0, 5));
    assert(hx::move_vertically("abc\nde", hx::point(0), 1, false, 4).head == 4);
    selection_tests();
    containment_tests();
    jump_tests();
    surround_position_tests();
    grapheme_conformance();
    regional_boundaries();
    assert(hx::char_at("👩", 0) == 0x1F469);
    assert(hx::char_is_word(hx::char_at("字", 0)));
    var s: u8[>..] = [];
    hx::append_uppercase(s, 0xDF);
    hx::append_lowercase(s, 0x130);
    assert(s == "SSi̇");
    assert(hx::line_start("hello", 2) == 0);
    assert(hx::next_line("hello", 2) == 5);
    assert(hx::line_end("hello\r\n", 2) == 5);
    assert(hx::line_pos("hi\n", 1) == 3);
    print("ok");
}

fn check_cell(text: const u8[:], start: i64, col: i64) {
    let cell = hx::display_cell(text, start, col, 4);
    let after = hx::next_grapheme(text, start, true);
    assert(cell.after == after);
    assert(cell.width == hx::grapheme_width(text, start, col, 4, after));
    assert(cell.word == hx::char_is_word(hx::char_at(text, start)));
    let kind, size = hx::cell_kind(text, start);
    let next, _ = hx::cell_kind(text, start+size);
    if kind&next&hx::CELL_ALONE != 0 {
        assert(cell.after == start+size && cell.width == kind&hx::CELL_WIDTH);
        assert(cell.word == (kind&hx::CELL_WORD != 0));
    }
}

// Compare the combined display path with the three individual operations
// across every scalar, both with a simple neighbor and in a varied context.
fn display_cells() {
    hx::prepare_cells();
    var text: u8[>..] = [];
    let suffixes = ["a", "́", "️", "‍💻", "🇦", "क्ष", "漢", "ᅡ", "\n", "؀", "১", "", "🙂", "한", "α", "्ष"];
    for ch in 0x110000 {
        if ch >= 0xd800 && ch < 0xe000 { continue; }
        text.clear();
        push_utf8(text, ch);
        text.push('_');
        check_cell(text, 0, ch&7);
        text.pop_n(1);
        text.append(suffixes[ch%16]);
        check_cell(text, 0, ch&7);
    }
    print("2224128 grapheme widths, boundaries and word classifications passed");
}

fn check_breaks(text: const u8[:], expected: const i64[:]) {
    var p = 0;
    var state = hx::GraphemeBoundaryCursor {};
    for start in expected {
        assert(start == p);
        check_cell(text, start, p);
        p = hx::next_grapheme(text, p);
        assert(hx::next_grapheme(text, start, true) == p);
        assert(hx::prev_grapheme(text, p, true) == start);
        for i in start..p {
            let a, b = hx::boundary_bounds(text, state, i);
            assert(a == start && b == (if i == start { start } else { p }));
            assert(hx::boundary_next(text, state, i) == p);
        }
    }
    assert(p == text.len);
    for i in expected.len {
        p = hx::prev_grapheme(text, p);
        assert(expected[expected.len - 1 - i] == p);
    }
    assert(p == 0);
}

// Dense cursors, sparse gaps and temporary endpoints beyond EOF from
// helix-core/src/selection.rs. Compare independently aligned ranges.
fn batched_alignment(text: const u8[:]) {
    var expected: hx::Range[>..] = [];
    var ranges: hx::Range[>..] = [];
    var index = 0;
    var pos = 0;
    while pos <= text.len {
        let end = hx::next_char(text, pos);
        let r = if index%2 == 0 { hx::range(pos, end) } else { hx::range(end, pos) };
        ranges.push(r);
        expected.push(hx::grapheme_aligned(text, hx::min_width_1(text, r)));
        if end == text.len { break; }
        pos = hx::next_char(text, hx::next_char(text, end));
        index += 1;
    }
    var a = ranges.len/2;
    var b = a;
    hx::normalize(expected, a);
    hx::ensure_invariants(text, ranges, b);
    assert(a == b && ranges == expected);
    let tail = hx::prev_char(text, text.len);
    let start = hx::prev_grapheme(text, text.len);
    for r in [hx::range(tail, text.len+1), hx::range(text.len+1, tail)] {
        ranges.clear();
        ranges.push(hx::point(0));
        ranges.push(r);
        b = 1;
        hx::ensure_invariants(text, ranges, b);
        assert(ranges[1] == hx::with_direction(hx::range(start, text.len), r.anchor <= r.head));
    }
}

// Random byte gaps cover interrupted odd and even runs, Prepend before
// the first pair and Extend after the last. Compare both directions
// against the scalar lookbehind implementation after every cache hit.
fn regional_boundaries() {
    var text: u8[>..] = [];
    for count in [1, 2, 3, 7, 130, 259, 257] {
        text.append("؀؀");
        for _ in count { text.append("🇨"); }
        text.append("́\r\n");
    }
    text.append("🇦🇧🇨");
    var state = hx::GraphemeBoundaryCursor {};
    var random = rng { s: 31049 };
    for i in 8192 {
        let p = if i <= text.len { text.len-i } else { rand_int(random, text.len+1) };
        let a, b = hx::boundary_bounds(text, state, p);
        assert(a == hx::floor_grapheme(text, p));
        assert(b == hx::ceil_grapheme(text, p));
        assert(hx::boundary_previous(text, state, p) == hx::prev_grapheme(text, p));
        assert(hx::boundary_next(text, state, p) == hx::next_grapheme(text, p));
    }
}

fn grapheme_conformance() {
    var text: u8[>..] = [];
    var expected: i64[>..] = [];
    var n = 0;
    for value in ucd::GRAPHEME_TESTS {
        if value == -1 {
            check_breaks(text, expected);
            text.clear();
            expected.clear();
            n += 1;
        } else if value >= 0x110000 {
            expected.push(text.len);
            push_utf8(text, value - 0x110000);
        } else {
            push_utf8(text, value);
        }
    }
    for sample in ["🇦", "👩‍💻é\r\n", "क्‍ष", "؀á🇦🇧"] {
        text.clear();
        for _ in 513 { text.append(sample); }
        batched_alignment(text);
    }
    text.clear();
    text.resize(2000, 'x');
    text.append("é\r\n");
    for _ in 257 { text.append("🇦"); }
    text.append("👩‍💻");
    batched_alignment(text);
    print(n, " Unicode 17 grapheme break vectors passed");
}

fn selection_tests() {
    var ranges: hx::Range[>..] = [hx::range(10, 12), hx::range(6, 7), hx::range(4, 5), hx::range(3, 4),
                                  hx::range(0, 6), hx::range(7, 8), hx::range(9, 13), hx::range(13, 14)];
    var primary = 0;
    hx::normalize(ranges, primary);
    assert(ranges.len == 5 && primary == 3);
    assert(ranges[0] == hx::range(0, 6) && ranges[3] == hx::range(9, 13));
    hx::merge_consecutive_ranges(ranges, primary);
    assert(ranges.len == 2 && primary == 1 && ranges[1] == hx::range(9, 14));
    hx::merge_ranges(ranges, primary);
    assert(ranges.len == 1 && primary == 0 && ranges[0] == hx::range(0, 14));
    let text = "a\r\nb\nc";
    hx::ensure_invariants(text, ranges, primary);
    hx::split_on_newline(text, ranges, primary);
    assert(ranges.len == 3 && ranges[0] == hx::range(0, 1) && ranges[1] == hx::range(3, 4));
    let col = hx::visual_col("\té字a", 6, 4);
    assert(col == 7);
    assert(hx::pos_at_visual_col("\té字a", 0, 6, 4) == 3);
    let visual = hx::Range { anchor: 1, head: 2, old_col: 11, old_row: 3 };
    let adjusted = hx::grapheme_aligned(text, visual);
    assert(adjusted.head == 3 && adjusted.old_row == 3 && adjusted.old_col == 11);
    assert(hx::flip(adjusted).old_row == 3 && hx::flip(hx::flip(adjusted)) == adjusted);
    let shifted = hx::grapheme_aligned(text, hx::flip(visual));
    assert(shifted.anchor == 3 && shifted.old_row == 0 && shifted.old_col == -1);
    ranges.clear();
    ranges.push(visual);
    ranges.push(hx::Range { anchor: 4, head: 5, old_col: 7, old_row: 2 });
    hx::ensure_invariants(text, ranges, primary);
    assert(ranges[0] == adjusted && ranges[1].old_row == 2);
}

fn pair_tests() {
    var out: u8[>..] = [];
    let r, ok = hx::auto_pair_insert("foo\r\n", hx::range(3, 5), '(', out);
    assert(ok && out == "()" && r == hx::range(4, 5));
    out.clear();
    let r1, ok1 = hx::auto_pair_insert("foo()\r\n", r, ')', out);
    assert(ok1 && out.len == 0 && r1 == hx::range(5, 7));
    let del, r2, ok2 = hx::auto_pair_delete("foo()\r\n", r);
    assert(ok2 && del == hx::range(3, 5) && r2 == hx::range(3, 5));
    let joined, wide, deleted = hx::auto_pair_delete("α[]́\n", hx::range(3, 6));
    assert(deleted && joined == hx::range(2, 6) && wide == hx::range(0, 3));
    let r3, ok3 = hx::auto_pair_insert("foo()\r\n", r, ' ', out);
    assert(ok3 && out == "  " && r3 == hx::range(5, 6));
    let del1, r4, ok4 = hx::auto_pair_delete("foo(  )\r\n", r3);
    assert(ok4 && del1 == hx::range(4, 6) && r4 == r);
    out.clear();
    let _, ok5 = hx::auto_pair_insert("foo", hx::point(2), '"', out);
    assert(!ok5 && out.len == 0);
    let custom = [hx::Pair { open: '(', close: ')' }, hx::Pair { open: '[', close: ')' }];
    assert(hx::between_auto_pair("()", 1, custom));
    let _, handled = hx::auto_pair_insert("()", hx::range(1, 2), ' ', out, custom);
    assert(!handled && out.len == 0);
    let _, _, removed = hx::auto_pair_delete("()", hx::range(1, 2), custom);
    assert(!removed);
    let _, _, paired = hx::auto_pair_delete("[)", hx::range(1, 2), custom);
    assert(paired);
    assert(hx::possible_pair("()", 1, ' ', "default"));
    assert(hx::possible_pair("(  )", 2, -1, "default"));
    assert(hx::possible_pair("«»", 2, -1, "«»"));
    assert(!hx::possible_pair("(  )", 2, ' ', "default"));
    assert(!hx::possible_pair("hello world", 5, -1, "default"));
    hx::to_camel_case("OttO_boTTO", out);
    assert(out == "ottoBotto");
    out.clear();
    hx::to_pascal_case("a_b_c", out);
    assert(out == "ABC");
    out.clear();
    hx::switch_case("aStraßeİ", out);
    assert(out == "AsTRASSEi̇");
    out.clear();
    hx::to_lower_case("ΟΣ ΣΟ", out);
    assert(out == "ος σο");
    out.clear();
    hx::to_lower_case_with("ΟΣ ΣΟ", out);
    assert(out == "οσ σο");
    out.clear();
    hx::to_lower_case("Ο'Σ ΆΣ ΒΣ:Κ", out);
    assert(out == "ο'ς άς βσ:κ");
}

fn check_comment(original: const u8[:], token: const u8[:], expected: const u8[:]) {
    var s: u8[>..] = [];
    s.append(original);
    var t = hx::Transaction {};
    hx::toggle_line_comments(s, [hx::range(0, s.len)], token, t);
    assert(hx::prepare(t, s.len));
    hx::apply_text(s, t);
    assert(s == expected);
}

fn check_comment_command(initial: const u8[:], kind: hx::CommentKind, line: const u8[:],
                         left: const u8[:], right: const u8[:], expected: const u8[:]) {
    var t = hx::Transaction {};
    var text: u8[>..] = [];
    text.append(initial);
    var blocks: u8[>..] = [];
    if left.len > 0 {
        token_list::add(blocks, left);
        token_list::add(blocks, right);
        if left == "/*" { blocks.append("/**\xff*/\xff"); }
    }
    let style = hx::CommentStyle { line: line, has_line: line.len > 0, blocks: blocks, has_blocks: blocks.len > 0 };
    hx::comment_command(text, [hx::range(0, text.len)], kind, style, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == expected);
}

fn join_tests() {
    var text: u8[>..] = [];
    var t = hx::Transaction {};
    var ranges: hx::Range[>..] = [];
    for _ in 1024 {
        ranges.push(hx::range(text.len, text.len+1));
        text.resize(text.len+1024, 'x');
    }
    let first = text.len;
    text.append("y\r\n\t z\r\n    \r\n α\nlast");
    // All points on the long line request its first join. The last
    // selection extends across the blank line and ends at the next BOL.
    ranges.push(hx::range(text.len-4, first));
    hx::join_selections(text, ranges, -1, true, t);
    assert(t.edits.len == 3 && t.selection.len == 2 && t.primary == 0);
    assert(t.selection[0] == hx::point(first+1) && t.selection[1] == hx::point(first+3));
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text[first..] == "y z α\nlast");
    hx::reset(t);
    hx::join_selections(text, [hx::point(text.len)], -1, true, t);
    assert(t.edits.len == 0);
}

fn comment_budget_tests() {
    var t = hx::Transaction {};
    t.budget = hx::EditBudget { bytes: 32, history: 32, edits: 2, selections: 2 };
    let both = "a\nb\n";
    let whole = [hx::range(0, both.len)];
    hx::toggle_line_comments(both, whole, "#", t);
    assert(t.edits.len == 2 && hx::prepare(t, both.len));

    hx::reset(t);
    hx::toggle_block_comments(both, whole, comments::DEFAULT_BLOCKS, t, true);
    assert(t.failure == hx::EditFailure.Changes && !hx::prepare(t, both.len));

    hx::reset(t);
    t.budget.edits = 4;
    hx::toggle_block_comments(both, whole, comments::DEFAULT_BLOCKS, t, true);
    // Each line and the trailing empty slice produce a range.
    assert(t.failure == hx::EditFailure.Selection && !hx::prepare(t, both.len));

    hx::reset(t);
    t.budget.selections = 3;
    hx::toggle_block_comments(both, whole, comments::DEFAULT_BLOCKS, t, true);
    assert(t.edits.len == 4 && t.selection.len == 3 && hx::prepare(t, both.len));

    hx::reset(t);
    t.budget.edits = 1;
    let empty = "\r\n \r\n\t\r\n \r\n";
    hx::join_selections(empty, [hx::range(0, empty.len)], -1, true, t);
    assert(t.edits.len == 1 && t.selection.len == 0 && hx::prepare(t, empty.len));
    assert(t.offset == 2-empty.len && t.edits[0].end == empty.len-2);
}

fn comment_tests() {
    join_tests();
    comment_budget_tests();
    check_comment_command("/* one */\n/** two */", hx::CommentKind.Any, "//", "/*", "*/", "one\ntwo");
    check_comment_command("/* one\n   two */", hx::CommentKind.Any, "//", "/*", "*/", "one\n   two");
    check_comment_command("one\n   two", hx::CommentKind.Any, "", "<!--", "-->", "<!-- one -->\n   <!-- two -->");
    check_comment_command("one\n   two", hx::CommentKind.Line, "", "<!--", "-->", "<!-- one -->\n   <!-- two -->");
    check_comment_command("one\n   two", hx::CommentKind.Block, "#", "", "", "# one\n#    two");
    check_comment_command("one\n   two", hx::CommentKind.Block, "//", "/*", "*/", "/* one\n   two */");
    check_comment_command("x", hx::CommentKind.Any, "", "", "", "# x");
    check_comment("  1\n\n  2\n  3", "", "  # 1\n\n  # 2\n  # 3");
    check_comment("  # 1\n\n  # 2\n  # 3", "", "  1\n\n  2\n  3");
    check_comment("// a\n  // b", "//", "a\n  b");
    check_comment("\t// a\n \t // b", "//", "\ta\n \t b");
    check_comment("── alpha\n  ── β", "──", "alpha\n  β");
    check_comment("§alpha\n  §β", "§", "alpha\n  β");
    check_comment("  #1\n\n  #2\n  #3", "", "  1\n\n  2\n  3");
    check_comment("#", "", "");
    assert(hx::get_comment_token("    /// amogus", 0, "///\xff//\xff") == "///");
    assert(hx::get_comment_token("··", 0, "///\xff//\xff") == "");
    var t = hx::Transaction {};
    var text: u8[>..] = [];
    text.append("1\n2\n3");
    hx::toggle_block_comments(text, [hx::range(0, text.len)], comments::DEFAULT_BLOCKS, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "/* 1\n2\n3 */");
    hx::reset(t);
    hx::toggle_block_comments(text, [hx::range(0, text.len)], comments::DEFAULT_BLOCKS, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "1\n2\n3");
    hx::reset(t);
    text.clear();
    text.append("/* */");
    hx::toggle_block_comments(text, [hx::range(0, text.len)], comments::DEFAULT_BLOCKS, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text.len == 0);
}

fn indent_tests() {
    assert(hx::auto_detect_indent_style("x\n  a\n    b\n  z\n") == 2);
    assert(hx::auto_detect_indent_style("x\n\ta\n\t\tb\n  z\n") == 0);
    assert(hx::auto_detect_indent_style("hello\n") == -1);
    assert(hx::indent_level_for_line("        fn new", 4, 4) == 2);
    assert(hx::indent_level_for_line("\t\t\tfn new", 4, 4) == 3);
    assert(hx::indent_level_for_line("\t    \tfn new", 4, 4) == 3);
    assert(hx::indent_level_for_line("                                fn new", 16, 16) == 2);
    assert(hx::dedent("a\n    x", 6, 4, 4) == 2);
    assert(hx::dedent("\t  x", 3, 4, 4) == 1);
    assert(hx::dedent(" a ", 3, 4, 4) == -1);
    var text: u8[>..] = [];
    text.append("fn f() {}\r\n");
    var t = hx::Transaction {};
    let syntax = hx::IndentOptions { style: 4, tab_width: 4, .. };
    let plain = hx::IndentOptions { style: 4, tab_width: 4, heuristic: hx::IndentHeuristic.Simple, .. };
    hx::insert_newline(text, [hx::range(9, 8)], "\r\n", "//\xff", hx::DEFAULT_PAIRS, syntax, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "fn f() {\r\n    \r\n}\r\n");
    assert(t.selection[0] == hx::range(15, 14));
    hx::reset(t);
    text.clear();
    text.append("  /// docs     \n");
    hx::insert_newline(text, [hx::range(16, 15)], "\n", "//\xff///\xff", hx::DEFAULT_PAIRS, syntax, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "  /// docs\n  /// \n");
    hx::reset(t);
    hx::open_lines(text, [hx::range(0, 1)], false, 1, "\n", "//\xff///\xff", syntax, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "  /// \n  /// docs\n  /// \n");
    hx::reset(t);
    text.clear();
    text.append("a\n  b\n c\n");
    hx::indent_lines(text, [hx::range(0, text.len)], 1, 4, 4, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "    a\n    b\n    c\n");
    hx::reset(t);
    hx::indent_lines(text, [hx::range(0, text.len)], -1, 4, 4, t);
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "a\nb\nc\n");
    hx::reset(t);
    hx::insert_tab(text, [hx::range(1, 2)], 1, 4, t);
    assert(t.data == "   ");
    hx::reset(t);
    // At a split, the next cursor can replace the multibyte whitespace
    // between this cursor and its anchor. Both ranges must stay aligned.
    text.clear();
    text.append("a   z");
    hx::insert_newline(text, [hx::range(4, 1), hx::range(7, 6)], "\n", "", [], plain, t);
    assert(t.selection[0] == hx::range(3, 2) && t.selection[1] == hx::range(4, 3));
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    assert(text == "a\n\nz");
    hx::reset(t);
    // Every cursor on this blank line inserts at byte zero. The first
    // anchor is now on the second LF rather than the old nonbreaking space.
    text.clear();
    text.append("  x");
    hx::insert_newline(text, [hx::range(2, 0), hx::range(3, 2)], "\n", "", [], plain, t);
    assert(t.selection[0] == hx::range(2, 1) && t.selection[1] == hx::range(5, 4));
    hx::reset(t);
    // Appending LF near EOF can remove more trailing spaces than fit
    // between an old anchor and the new EOF. Keep this explicit because
    // the Rust debug build panics during the final grapheme alignment.
    text.clear();
    text.append("x          ");
    var pending: hx::Range[>..] = [];
    pending.append([hx::range(0, 2), hx::range(9, 11)]);
    var primary = 1;
    hx::insert_newline(text, pending, "\n", "", [], plain, t);
    hx::normalize(t.selection, primary);
    assert(hx::prepare(t, text.len));
    hx::apply_changes(text, pending, primary, t);
    assert(text == "x\n\n " && pending.len == 2 && primary == 1);
    assert(pending[0] == hx::range(0, 3) && pending[1] == hx::point(4));
    hx::reset(t);
    text.clear();
    text.append("     \t   \n\t  x    \r\n αé🎁zz");
    var state = hx::DedentCursor {};
    var points: hx::Range[>..] = [];
    var at = 0;
    while at <= text.len {
        assert(hx::dedent_at(text, at, 4, 4, state) == hx::dedent(text, at, 4, 4));
        points.push(hx::point(at));
        if at == text.len { break; }
        at = hx::next_grapheme(text, at);
    }
    for style in [0, 2, 4, 16] {
        hx::reset(t);
        hx::insert_tab(text, points, 2, style, t);
        assert(t.edits.len == points.len);
        for op, i in t.edits {
            let p = points[i].head;
            var n = hx::line_start(text, p);
            var col = 0;
            while n < p { n = hx::next_char(text, n); col += 1; }
            let unit = max(1, style);
            assert(op.start == p && op.end == p && op.b-op.a == 2*unit-col%unit);
        }
    }
}

fn check_match(input: const u8[:], pat: const u8[:], expected: const u8[:]) {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    let ok = hxre::compile(p, pat, false, true, err);
    if !ok { print(pat, " ", err); }
    assert(ok);
    let hit = hxre::find_match(p, m, input, 0, input.len, true);
    if hit.start < 0 || input[hit.start..hit.end] != expected {
        print("pattern failed \"", pat, "\" in \"", input, "\" -> ", hit.start, "..", hit.end);
        if hit.start >= 0 { print("got: ", input[hit.start..hit.end]); }
        assert(false);
    }
}

fn branched_search_tests() {
    var p = hxre::Program {};
    var err: u8[>..] = [];
    assert(hxre::compile(p, "(?:ab)?foo|[1-3]+", false, true, err));
    assert(p.filter_start && p.leading['a'] && p.leading['f'] && p.leading['2'] && !p.leading['b']);
    assert(hxre::compile(p, "(?i)(?:k|s|Σ)+", false, true, err));
    assert(p.filter_start && p.leading['k'] && p.leading['S'] && p.leading[0xe2] && p.leading[0xc5]);
    for pattern in ["(?:a|)*", "(?:a?)?", "abc|$", "^|.", "[a-z]|."] {
        assert(hxre::compile(p, pattern, false, true, err));
        assert(!p.filter_start);
    }
    var m = hxre::Machine {};
    var text: u8[>..] = [];
    text.resize(100000, 'x');
    text.append("🦆🦆\n");
    assert(hxre::compile(p, "(\\A.)|((.)\\n\\z)", false, true, err));
    assert(p.end_window == 8);
    let at = text.len-5;
    let first = hxre::find_match(p, m, text, 0, text.len, true);
    assert(first.start == 0 && first.end == 1);
    // An upper selection boundary is not the document end. The lower
    // search bound must never move backwards onto a partial scalar.
    assert(hxre::find_match(p, m, text, 1, 1000, true).start < 0);
    assert(hxre::find_match(p, m, text, at+4, text.len, true).start < 0);
    var it = hxre::Iter { at: 1, .. };
    let paused = hxre::resume_match(p, m, text, it, 1);
    assert(paused.start == -2 && it.resume == text.len-9);
    let last = hxre::resume_match(p, m, text, it, 0);
    assert(last.start == at && last.end == text.len);
    for pattern in ["(\\A.)|(.\\n$)", "a|b\\z", ".+\\z", "(?:b?)*\\z", "(?-m:^a|b$)|c"] {
        assert(hxre::compile(p, pattern, false, false, err));
        assert(p.end_window < 0);
    }
    // A longer, higher priority path may fail after the short one has
    // succeeded. Do not lose that match while testing a later position.
    check_match("a私私私a", "(?s)(?:a.{0,2})*([ab]+)", "a");
    check_match("abA\na", "((?:ab|ac)(A?))*a", "a");
    check_match("x🦆xyz", "(?:abc|🦆)+", "🦆");
    check_match("xy\nk", "(?:a?|b?)*k", "k");
    check_match("xxxxxx\x00go end", "(\\x00go|\\x00up)\\b", "\x00go");
    check_match("x\x00\x00xy", "[\\x00x]+", "x\x00\x00x");
    check_match("Kſ🦆", "(?i)ks|ſk", "Kſ");
    check_match("aαβ🙌β", "[αβ🙌]{2,3}", "αβ🙌");
    check_match("aαβ🙌β", "[αβ🙌]{2,3}?", "αβ");
}

fn literal_tests() {
    // Failed word boundaries still allow overlapping literal hits.
    check_match("aaA ", "(?i)aa\\b", "aA");
    check_match("ΣΣς ", "(?i)σσ\\b", "Σς");
    check_match("kKK ", "(?i)kk\\b", "KK");
    check_match("a𐐀Kѕ", "(?i)𐐨kѕ", "𐐀Kѕ");
    check_match("aẞßẞς", "(?i)ßßσ", "ßẞς");
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    var input: u8[>..] = [];
    input.resize(200000, 'x');
    input.push('y');
    assert(hx::compile_rope_regex(p, input, false, false, err));
    var it = hxre::Iter {};
    var hit = hxre::resume_match(p, m, input, it, 1);
    while hit.start == -2 { hit = hxre::resume_match(p, m, input, it, 1); }
    assert(hit.start == 0 && hit.end == input.len);
    assert(hx::compile_rope_regex(p, "x{200000}y", false, false, err));
    assert(hxre::find_match(p, m, input, 0, input.len, false) == hit);
    assert(!hx::compile_rope_regex(p, "x{327674}", false, false, err));
    assert(err == "error building NFA");
    err.clear();
    assert(!hx::compile_rope_regex(p, "x{4294967296}", false, false, err));
    assert(err == "error parsing pattern 0");
    err.clear();
    // The UTF-8 width of a folded scalar can differ from its source.
    input.clear();
    for i in 20000 { input.append(if i%2 == 0 { "ẞ" } else { "ß" }); }
    input.append("ς");
    assert(hx::compile_rope_regex(p, "(?i)ß{10000}σ\\b", false, false, err));
    it = hxre::Iter {};
    hit = hxre::resume_match(p, m, input, it, 1);
    assert(hit.start == -2);
    while hit.start == -2 { hit = hxre::resume_match(p, m, input, it, 1); }
    assert(hit.start == 25000 && hit.end == input.len);
}

// Repeating first and last letters, folded scalars of other lengths and
// short remainders all meet the byte probes. The NFA never uses them.
fn literal_probe_tests() {
    let letters = ["a", "a", "b", "B", "k", "s", "K", "ſ", "ß", "7"];
    var seed = rng { s: 220617 };
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    var text: u8[>..] = [];
    var pattern: u8[>..] = [];
    for n in 4000 {
        text.clear();
        pattern.clear();
        if n%2 == 0 { pattern.append("(?i)"); }
        let count = if n%4 < 2 { 4 } else { letters.len };
        for _ in rand_int(seed, 200) { text.append(letters[rand_int(seed, count)]); }
        for _ in 1+rand_int(seed, 11) { pattern.append(letters[rand_int(seed, count)]); }
        if n%3 == 0 { text.append(pattern[if n%2 == 0 { 4 } else { 0 }..]); }
        assert(hx::compile_rope_regex(p, pattern, false, false, err));
        for at in [0, min(9, text.len)] {
            if at < text.len && (text[at] & 192) == 128 { continue; }
            var it = hxre::Iter { at, .. };
            let slow = hxre::scan_nfa(p, m, text, it, text.len, false, 0);
            assert(hxre::find_match(p, m, text, at, text.len, false) == slow);
        }
    }
}

fn literal_capture_tests() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    var text: u8[>..] = [];
    text.resize(4093, 'x');
    text.append("KſKſKx");
    // The folded symbols are ASCII, yet the captured scalar boundaries
    // are three and two bytes apart. Suspend partway through the match.
    assert(hxre::compile(p, "(?i)((k)(s)){2}(k)x", false, false, err));
    var it = hxre::Iter {};
    var hit = hxre::next_match(p, m, text, it, text.len, true, 1);
    assert(hit.start == -2);
    hit = hxre::next_match(p, m, text, it, text.len, true, 1);
    assert(hit.start == 4093 && hit.end == text.len);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    assert(m.slots == [-1, -1, 4098, 4103, 4098, 4101, 4101, 4103, 4103, 4106]);
    var out: u8[>..] = [];
    assert(hx::substitute("Ks kſ KſKſ", "(?i)(k)(s)", "$2/$1", true, false, out, err) == 4);
    assert(out == "s/K ſ/k ſ/Kſ/K");
    assert(hxre::compile(p, "((?:a){2})(x){0}()", false, false, err));
    assert(p.literal[p.needles[0].first..p.needles[0].past] == "aa");
    hit = hxre::find_match(p, m, "baaa", 0, 4, true);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    assert(m.slots == [-1, -1, 1, 3, -1, -1, 3, 3]);
    assert(hxre::compile(p, "((\\w{128}))", false, false, err) && p.run.atom >= 0);
    hit = hxre::find_match(p, m, text, 123, text.len, true);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    assert(m.slots == [-1, -1, 123, 251, 123, 251]);
}

fn repeated_capture_tests() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    var out: u8[>..] = [];
    // The outer capture includes the full run, and the inner captures
    // are unset for a zero-length match on the following empty line.
    let text = "文K𐐒\r\n\r\n";
    let pattern = "^(?P<whole>(?P<last>(.))*)$";
    assert(hxre::compile(p, pattern, false, true, err) && p.run.last_group == 2);
    var it = hxre::Iter {};
    var hit = hxre::next_match(p, m, text, it, text.len, true);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    assert(m.slots == [-1, -1, 0, 10, 6, 10, 6, 10]);
    hit = hxre::next_match(p, m, text, it, text.len, true);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    assert(m.slots == [-1, -1, 12, 12, -1, -1, -1, -1]);
    assert(hx::substitute("aaα bK", "(?P<whole>(?P<last>\\w)+)", "$last/$whole", true, false, out, err) == 2);
    assert(out == "α/aaα K/bK");
    assert(hxre::compile(p, "((.){2}){2}", false, false, err) && p.run.high == 4);
    hit = hxre::find_match(p, m, "éaβ𐐒", 0, 9, true);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    assert(m.slots == [-1, -1, 3, 9, 5, 9]);

    var input: u8[>..] = [];
    var names: u8[>..] = [];
    for i in 2048 { format(names, "(?P<group", i, ">x)"); }
    names.append("(?P<unused>y){0}");
    assert(hxre::compile(p, names, false, false, err));
    assert(hxre::name_index(p, "group0") == 1 && hxre::name_index(p, "group2047") == 2048);
    assert(hxre::name_index(p, "unused") == -1 && hxre::name_index(p, "missing") == -1);
    input.resize(2048, 'x');
    hit = hxre::find_match(p, m, input, 0, input.len, true);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    assert(m.slots[2] == 0 && m.slots[4097] == 2048);
    names.append("(?P<group512>z)");
    assert(!hxre::compile(p, names, false, false, err));
    err.clear();

    // Exercise both halves of a suspended search. The minimum byte
    // bound leaves one viable start. Each group consumes exactly one
    // scalar on the winning path through many overlapping branches.
    names.clear();
    for _ in 2048 { names.append("(ab|x)"); }
    assert(hxre::compile(p, names, false, false, err) && p.min_bytes == 2048);
    it = hxre::Iter {};
    var passes = [0;2];
    loop {
        hit = hxre::next_match(p, m, input, it, input.len, true, 1);
        if hit.start != -2 { break; }
        passes[if it.phase == hxre::Phase.Captures { 1 } else { 0 }] += 1;
    }
    assert(passes[0] > 0 && passes[1] > 0);
    assert(hit.start == 0 && hit.end == input.len);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    for i in input.len { assert(m.slots[2*i+2] == i && m.slots[2*i+3] == i+1); }

    names.clear();
    for _ in 512 { names.append("(x?)"); }
    assert(hxre::compile(p, names, false, false, err));
    hit = hxre::find_match(p, m, input, 0, 512, true);
    assert(hit.end == 512 && m.saved.len < 40000);
    hxre::capture_slots(m, hit.trail, p.groups.len);
    for i in 512 { assert(m.slots[2*i+2] == i && m.slots[2*i+3] == i+1); }

    // A program larger than the scheduling quantum must make progress
    // even when the caller's deadline is already in the past.
    assert(hxre::compile(p, "a{150000}b+", false, false, err));
    input.clear();
    input.resize(150000, 'a');
    input.push('b');
    it = hxre::Iter {};
    assert(hxre::resume_match(p, m, input, it, 1).start == -2 && max(it.resume, it.sought) > 0);
    hit = hxre::resume_match(p, m, input, it, 0);
    assert(hit.start == 0 && hit.end == input.len);
}

fn pattern_tests() {
    check_match("a β", "\\p{Scx=Greek}+", "β");
    check_match("ー カ", "\\p{Script_Extensions=Hira}", "ー");
    check_match("1β", "\\p{sc!=Greek}", "1");
    check_match("🦑xy", "\\p{Age=1.1}+", "xy");
    check_match("a🏻", "\\p{emoji_modifier}", "🏻");
    check_match("🐧sí", "\\p{XID_Start}\\p{XID_Continue}*", "sí");
    check_match("ab🦑", "\\p{Emoji_Presentation}", "🦑");
    check_match("á", "\\p{gcb=extend}", "́");
    check_match("prefix ignore ſomewhere", "(?i)somewhere", "ſomewhere");
    check_match("prefix ignore Kiosk", "(?i)kiosk", "Kiosk");
    check_match("kſkaſksK", "(?i)sksk", "ſksK");
    check_match("aaaaaaKababaſKſK", "(?i)abasksK", "abaſKſK");
    check_match("prefix ſearch SEARCH", "(?i-u)search", "SEARCH");
    check_match("prefix King KING", "(?i-u)king", "KING");
    check_match("prefix ſearch", "(?i)\\bsearch\\b", "ſearch");
    check_match("a\rb\r\nc\nd", "(?mR)^c", "c");
    check_match("a\rb\r\nc\nd", "(?mR)^b", "b");
    check_match("ΣΒς", "(?i)[ς]+", "Σ");
    check_match("kKKSſs", "(?i)[ks]+", "kKKSſs");
    check_match("aaa", "a{ 1, 2 }", "aa");
    check_match("aab", "a++b", "aab");
    check_match("aaabb", "(?i)(.*?)+", "");
    check_match("abc", "[a~~]", "a");
    check_match("-012z", "[--a-z]+", "-");
    check_match("b+-a", "[a----b]", "a");
    check_match("_a", "[]-a]", "a");
    check_match("α", "(?x) \\b{ start } \\p{ Gr eek }", "α");
    check_match("aB", "(?x) \\x{000 000 00 61} \\x4 2", "aB");
    check_match("aaa", "(?x)a{ 1, } ?", "a");
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    assert(hxre::compile(p, "(a){0}(b)(c){0}", false, false, err));
    assert(p.groups.len == 3);
    assert(hxre::compile(p, "((a?)*)", false, false, err));
    let empty = hxre::find_match(p, m, "b", 0, 1, true);
    hxre::capture_slots(m, empty.trail, p.groups.len);
    assert(empty.start == 0 && empty.end == 0 && m.slots[4] == 0 && m.slots[5] == 0);
    assert(hxre::compile(p, "(.*?)+$+?c*", false, false, err));
    let repeated = hxre::find_match(p, m, "abc", 0, 3, true);
    hxre::capture_slots(m, repeated.trail, p.groups.len);
    assert(repeated.end == 3 && m.slots[2] == 0 && m.slots[3] == 3);
    for invalid in ["(?-u:.)", "(?-u:[é])", "(?-u:\\D)", "(?-u:\\xFF)", "\\p{^Greek}",
                    "(?<१>.)", "[\\>]", "\\😀"] {
        err.clear();
        assert(!hxre::compile(p, invalid, false, false, err) && err.len > 0);
    }
    check_match("abcabcabc", "abc", "abc");
    check_match("abcabcabc", "(ab+c)+?", "abc");
    check_match("abcabcabc", "(ab+c)+", "abcabcabc");
    check_match("xxfoo123BARxx", "(?i)FOO\\d+bar", "foo123BAR");
    check_match("xxfoo123BARxx", "(?i:FOO)[0-9]{2,3}BAR", "foo123BAR");
    check_match("xx Straße", "\\b\\w+\\b", "xx");
    check_match("école 12🏠", "\\p{L}+", "école");
    check_match("xx Straße", "\\bS\\w+\\b", "Straße");
    check_match("a\nβ自🏠123", "[\\p{Greek}\\p{Han}]+", "β自");
    check_match("aaB_B2", "[[:upper:]]+[[:word:]]+", "B_B2");
    check_match("abcαβγq", "[\\p{Letter}&&[^a-z]]+", "αβγ");
    check_match("Hi Bob", "(?i)[a-z--[h]]+", "i");
    check_match("xb\r\ny\r\nz", "^y$", "y");
    check_match("aβγ", "(?s).{2}", "aβ");
    check_match("abba", "a|ab", "a");
    check_match("abba", "ab|a", "ab");
    check_match("abc", "bc|ab|abc", "ab");
    check_match("abc", "abx|bc|b", "bc");
    check_match("abc", "abc|b", "abc");
    check_match("abc", "abcx|b", "b");
    check_match("xab ab", "\\bab|b", "b");
    check_match("abc a", "a\\b|a|bc", "a");
    check_match("scat cat", "\\bcat\\b|at", "at");
    check_match("sKſſ", "(?i)kss|sks|ss", "sKſ");
    check_match("Kſ Kx", "(?i)\\bks\\b|k", "Kſ");
    check_match("aaaaa", "a{1,4}", "aaaa");
    check_match("aβ😀", "\\x{3b2}\\U0001F600", "β😀");
    check_match("ab", "a*ab|a*c?", "ab");
    check_match("abc", "(?:a?)*b", "ab");
    check_match("你好", "(?P<g>\\p{Han}+)", "你好");
}

fn character_class_tests() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    var src: u8[>..] = [];
    src.push('[');
    for i in 150 { push_utf8(src, 0x410+i*2); }
    src.append("]+");
    assert(hxre::compile(p, src, false, false, err));
    assert(p.sets.len == 1 && p.ranges.len == 150 && p.filter_start);
    assert(!p.leading['A'] && p.leading[0xd0] && !p.leading[0xe0]);
    var doc: u8[>..] = [];
    doc.resize(120000, 'x');
    doc.append("БАВДГ");
    let hit = hxre::find_match(p, m, doc, 0, doc.len, false);
    assert(hit.start == 120002 && doc[hit.start..hit.end] == "АВД");
    check_match("aKſkß", "(?i)[a-z~~[a-jl-r]]+", "Kſk");
    check_match("12αβ3", "[\\w&&[^\\d]]+", "αβ");
    check_match("12λ界3", "[[\\pL--\\p{Greek}]&&\\w]+", "界");
    check_match("Bo⚡b", "(?i)[[A-Z]&&[^abc]]+", "o");
    // Both syntactically repeated operands and distinct occurrences of
    // the same Unicode property reuse their precomputed range list.
    assert(hxre::compile(p, "\\w\\w{3}\\w\\W", false, false, err));
    assert(p.sets.len == 2);
    // Extended-class lookahead and endpoint consumption skip different
    // parts of a comment following a dash in regex-syntax 0.8.11.
    assert(!hxre::compile(p, "(?x)[a- #name\n]", false, false, err));
    err.clear();
    check_match("-a", "(?x)[a- #- name\n]", "-");
    src.clear();
    src.push('[');
    for _ in 4096 { src.append("\\w"); }
    src.push(']');
    assert(hxre::compile(p, src, false, false, err));
    let word_ranges = p.ranges.len;
    assert(word_ranges > 700 && hxre::class_contains(p, 0, 0x3B1));
    src.pop_n(1);
    src.append("\\W]");
    assert(hxre::compile(p, src, false, false, err));
    assert(p.ranges.len == 1 && hxre::class_contains(p, 0, '\n'));
    src.clear();
    for _ in 420 { src.append("[\\w\\d]"); }
    assert(hxre::compile(p, src, false, false, err, true));
    assert(p.sets.len == 1 && p.ranges.len == word_ranges);
    assert(!hx::compile_rope_regex(p, src, false, false, err));
    assert(err == "error building NFA");
    err.clear();
    // Identical bracketed source can mean different things across modes.
    src.clear();
    for _ in 20 { src.append("(?i:[a ])[a ](?x:[a ])"); }
    assert(hxre::compile(p, src, false, false, err));
    assert(p.sets.len == 3);
    doc.clear();
    for _ in 20 { doc.append("A a"); }
    assert(hxre::find_match(p, m, doc, 0, doc.len, false).end == doc.len);
    doc[1] = 'A';
    assert(hxre::find_match(p, m, doc, 0, doc.len, false).start == -1);
    doc[1] = ' ';
    doc[2] = ' ';
    assert(hxre::find_match(p, m, doc, 0, doc.len, false).start == -1);
    assert(hx::compile_rope_regex(p, "\\w{209}", false, false, err));
    assert(!hx::compile_rope_regex(p, "\\w{210}", false, false, err));
    assert(err == "error building NFA");
    err.clear();
    assert(hx::compile_rope_regex(p, ".{10121}", false, true, err));
    assert(!hx::compile_rope_regex(p, ".{10122}", false, true, err));
    assert(err == "error building NFA");
}

fn repetition_tests() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    // A failed end assertion just after the first character must not
    // suppress a successful assertion on the next empty line.
    let rows = "abc\n\na\n";
    assert(hxre::compile(p, "^((?:.|))$", false, false, err) && p.run.atom < 0);
    let empty = hxre::find_match(p, m, rows, 0, rows.len, true);
    assert(empty.start == 4 && empty.end == 4);
    hxre::capture_slots(m, empty.trail, p.groups.len);
    assert(m.slots[2] == 4 && m.slots[3] == 4);
    assert(hxre::compile(p, "^(.?)$", false, false, err) && p.run.atom >= 0);
    let wrapped = hxre::find_match(p, m, rows, 0, rows.len, true);
    hxre::capture_slots(m, wrapped.trail, p.groups.len);
    assert(m.slots == [-1, -1, 4, 4]);
    assert(hxre::compile(p, "^.?$", false, false, err) && p.run.atom >= 0);
    let same = hxre::find_match(p, m, rows, 0, rows.len, false);
    assert(same.start == empty.start && same.end == empty.end);
    check_match("aβγδεζ!", "\\w{2,4}\\b", "γδεζ");
    check_match("ab cd ef", "(?s).{2,7}?\\b", "ab");
    check_match("ab cd ef", "(?s).{2,7}\\b", "ab cd ");

    // A near miss reaches the maximum at 4096 characters. The left edge
    // must then cross that window before the next possible line start.
    var text: u8[>..] = [];
    text.resize(4097, 'x');
    text.append("\r\n");
    for _ in 4096 { text.append("π"); }
    let end = text.len;
    text.append("\r\n");
    assert(hxre::compile(p, "^.{4096}$", false, true, err) && p.run.atom >= 0);
    var it = hxre::Iter {};
    var slides = 0;
    loop {
        let hit = hxre::resume_match(p, m, text, it, 1);
        if hit.start == -2 {
            if it.sliding { slides += 1; }
            continue;
        }
        assert(hit.start == 4099 && hit.end == end);
        break;
    }
    assert(slides > 0);
    assert(hxre::compile(p, "[a-z]{50000}", false, false, err));
    assert(hxre::find_match(p, m, text, 0, text.len, false).start == -1);
}

// Compare incremental search against Selection::push / replace followed
// by complete normalization, including hits inside an extended grapheme.
fn search_placement_tests() {
    let text = "áb\r\nxy👩‍🔬👩🏿‍🦱🇵🇱ΕKς\nc̈";
    var gaps: i64[>..] = [];
    var start = 0;
    while start < text.len { gaps.push(start); start = hx::next_char(text, start); }
    gaps.push(start);
    var source: hx::Range[>..] = [];
    var expected: hx::Range[>..] = [];
    var actual: hx::Range[>..] = [];
    for step in [1, 2, 3, 7, 17] {
        source.clear();
        for at, i in gaps {
            if i%step == 0 || at == text.len {
                let r = hx::range(at, hx::next_grapheme(text, at));
                source.push(hx::with_direction(r, i%2 == 0));
            }
        }
        var original = 0;
        hx::ensure_invariants(text, source, original);
        for &r, i in source { r.old_col = i; r.old_row = i+1; }
        for a in gaps { for b in gaps {
            let hit = hx::range(a, b);
            for mode in source.len+1 {
                let extend = mode == source.len;
                expected.clear(); expected.append(source);
                actual.clear(); actual.append(source);
                var e = mode;
                var p = mode%source.len;
                if extend { expected.push(hit); }
                else { expected[e] = hit; }
                hx::normalize(expected, e);
                hx::ensure_invariants(text, expected, e);
                var displaced: hx::Range[>..] = [];
                hx::place_search_hit(text, actual, p, hit, extend, displaced);
                hx::finish_search(actual, displaced);
                assert(actual == expected && p == e);
            }
        } }
    }
    // Wrap into a selected range after displacing thousands of ranges.
    // The displaced prefix must rejoin any existing selections in order.
    var long_text: u8[>..] = [];
    for _ in 16384 { long_text.append("ab"); }
    var ranges: hx::Range[>..] = [hx::range(16384, 16385), hx::range(32766, 32767)];
    var primary = 0;
    var err: u8[>..] = [];
    assert(hx::search(long_text, ranges, primary, "a", -8193, true, true, false, err));
    assert(hx::search_wrapped && ranges.len == 8194 && primary == 8193);
    for i in 8193 { assert(ranges[i] == hx::range(2*i, 2*i+1)); }
    assert(ranges[primary] == hx::range(32766, 32767));
    assert(hx::search(long_text, ranges, primary, "a", 8193, true, true, false, err));
    assert(hx::search_wrapped && ranges.len == 8194 && primary == 8192);
    for i in 8193 { assert(ranges[i] == hx::range(2*i, 2*i+1)); }
}

fn search_tests() {
    wildcard_search_tests();
    resume_search_tests();
    selection_scan_tests();
    preview_run_tests();
    search_placement_tests();
    var err: u8[>..] = [];
    var result: u8[>..] = [];
    var primary = 0;
    let text: const u8[:] = "Foo, así, foo, 42\r\n";
    var ranges: hx::Range[>..] = [hx::range(0, text.len)];
    assert(hx::select_on_matches(text, ranges, primary, "\\w+", true, err));
    assert(ranges.len == 4 && hx::fragment(text, ranges[1]) == "así");
    assert(hx::keep_or_remove_matches(text, ranges, primary, "\\d+", true, false, err));
    assert(ranges.len == 3 && primary == 0);
    assert(hx::keep_or_remove_matches(text, ranges, primary, "^foo", false, true, err));
    assert(ranges.len == 1 && ranges[0] == hx::range(0, 3));
    assert(hx::search(text, ranges, primary, "foo", -1, false, true, false, err));
    assert(ranges.len == 1 && hx::fragment(text, ranges[0]) == "foo");
    assert(hx::search(text, ranges, primary, "foo", 1, true, true, true, err));
    assert(ranges.len == 2 && primary == 0);
    hx::search_selection_pattern(text, ranges, true, result);
    assert(result == "\\bFoo\\b|\\bfoo\\b");
    result.clear();
    let words = "a ab ba bab a ";
    let pieces = [hx::range(0, 1), hx::range(2, 3), hx::range(6, 7), hx::range(9, 10), hx::range(12, 13)];
    hx::search_selection_pattern(words, pieces, true, result);
    assert(result == "\\ba\\b|\\ba|a\\b|a");
    result.clear();
    hx::search_selection_pattern(words, pieces, false, result);
    assert(result == "a");
    let term = "X.x.#";
    let parts = [hx::range(0, 1), hx::range(1, 2), hx::range(3, 4), hx::range(4, 5)];
    let pattern = "a\\bX\\b|\\.|\\#";
    assert(!hx::selection_pattern_bounded(term, parts, true, result, pattern.len-1));
    assert(result == "a");
    assert(hx::selection_pattern_bounded(term, parts, true, result, pattern.len));
    assert(result == pattern);
    result.clear();
    hx::search_selection_pattern(words, [hx::point(0), hx::point(1), hx::point(2)], true, result);
    assert(result == "\\b");
    result.clear();
    ranges.clear();
    ranges.push(hx::range(0, text.len));
    assert(hx::split_on_matches(text, ranges, primary, ",\\s*|\\r?\\n", false, err));
    assert(ranges.len == 4 && hx::fragment(text, ranges[3]) == "42");
    assert(hx::substitute(text, "(?P<word>\\w+)(,)?", "$word-$1$2", true, false, result, err) == 4);
    assert(result == "Foo-Foo, así-así, foo-foo, 42-42\r\n");
    assert(err.len == 0);
    assert(!hx::select_on_matches(text, ranges, primary, "[z-a]", true, err));
    assert(err == "error parsing pattern 0" && ranges.len == 4);
    let mixed = "a\nb\r\n";
    err.clear();
    ranges.clear();
    ranges.push(hx::range(0, mixed.len));
    assert(!hx::select_on_matches(mixed, ranges, primary, "b$", false, err, "\n"));
    assert(hx::select_on_matches(mixed, ranges, primary, "b$", false, err, "\r\n"));
    assert(ranges.len == 1 && ranges[0] == hx::range(2, 3));
    let watch = "aa ⌚aa \r\n aa";
    assert(hx::find_nth_char(watch, 'a', 7, 1) == 7);
    assert(hx::find_nth_char(watch, 'a', 7, 2) == 12);
    assert(hx::find_nth_char(watch, 'a', 7, -1) == 6);
    assert(hx::find_nth_char(watch, 'a', 7, -3) == 0);
}

// Compare the batched paths against independent motions at every
// grapheme boundary, before normalization can hide a differing cursor.
fn motion_tests() {
    let texts: const u8[:][7] = [
        "(🇨🇦🇫🇷🇫🇷🇦)\r\n[؀🇨🇦🇨🇦🇦́] ؀🇦🇧🇨🇩🇪🇫",
        "", "abcDEFghiZ__kfoo   bar\n\n\n\n1234\n\n",
        " fooBar  -! __πΧa\nfoo\n\n\r\n\r\n\n\nx y\n\n     \n\nz",
        "x\r\nabc\r\n\r\n   \r\n\r\n αéπ . _éÉ_x_ \n\nq\n\n\n",
        "ab🇺🇸🇨🇦🇬🇧🇦🇺é🇧🇪🇫🇷👨‍👨‍👧‍👦𐐨𐐀𐐨🫠\tßẞ  βσςΣ\r\nz",
        "\n\n \n \r\n\n\n\nαβββ\n\n\n\r\n\r\n\r\nx\r\ny\r\nz",
    ];
    var originals: hx::Range[>..] = [];
    var batch: hx::Range[>..] = [];
    for text, revision in texts {
        hx::index_lines(text, revision);
        originals.clear();
        var at = 0;
        while at < text.len {
            let next = hx::next_grapheme(text, at);
            originals.push(if next%2 == 0 { hx::range(at, next) } else { hx::range(next, at) });
            at = next;
        }
        originals.push(hx::point(text.len));
        for n in [1, 2, 3, 7, 10, 19, 1000000000] {
            for mode in 4 {
                let extend = mode%2 == 1;
                let forward = mode < 2;
                let delta = if forward { n } else { -n };
                batch.clear();
                batch.append(originals);
                hx::move_ranges_horizontally(text, batch, delta, extend);
                for r, i in originals {
                    assert(batch[i] == hx::move_horizontally(text, r, delta, extend));
                }
                batch.clear();
                batch.append(originals);
                hx::move_paragraphs(text, batch, delta, extend, revision);
                for r, i in originals {
                    assert(batch[i] == hx::move_paragraph(text, r, delta, extend));
                }
                batch.clear();
                batch.append(originals);
                hx::textobject_paragraphs(text, batch, extend, n, revision);
                for r, i in originals {
                    assert(batch[i] == hx::textobject_paragraph(text, r, extend, n));
                }
                batch.clear();
                batch.append(originals);
                hx::textobject_words(text, batch, extend, forward);
                for r, i in originals {
                    assert(batch[i] == hx::textobject_word(text, r, extend, forward));
                }
                for op in 6 {
                    batch.clear();
                    batch.append(originals);
                    let words = [hx::Words.Word, hx::Words.Long, hx::Words.Sub][op/2];
                    hx::move_words(text, batch, n, forward, op%2 == 1, words, extend);
                    for r, i in originals {
                        assert(batch[i] == hx::move_word(text, r, n, forward, op%2 == 1, words, extend));
                    }
                }
            }
        }
    }
    hx::invalidate_lines();
}

fn scalar_find(text: const u8[:], ch: i64, pos: i64, count: i64) -> i64 {
    var n = count;
    var at = pos;
    while n > 0 && at < text.len {
        let c, next = hx::decode_char(text, at);
        if c == ch { n -= 1; }
        if n == 0 { return at; }
        at = next;
    }
    while n < 0 && at > 0 {
        at = hx::prev_char(text, at);
        if hx::char_at(text, at) == ch { n += 1; }
        if n == 0 { return at; }
    }
    return -1;
}

fn find_tests() {
    let codes = ['a' as i64, 'b', 'z', 0, 0x3b2, 0x5b57, 0x1f381, 0x301, 0xfffd, '\r', '\n'];
    let data = "aaaaaaaaa\0β🎁a\nαβββ\r\n字áa\na😀á🎁bβ\r\n\n\naaaaaaaaaab\xff\x80�";
    for pos in data.len+1 {
        for ch in codes {
            for n in [-20, -5, -3, -1, 0, 1, 2, 4, 9, 15, 20] {
                assert(hx::find_nth_char(data, ch, pos, n) == scalar_find(data, ch, pos, n));
            }
        }
    }
    let text = data[..data.len-5];
    hx::index_lines(text, 573);
    var original: hx::Range[>..] = [];
    var result: hx::Range[>..] = [];
    var at = 0;
    while at < text.len {
        let next = hx::next_grapheme(text, at);
        original.push(if at%2 == 0 { hx::range(at, next) } else { hx::range(next, at) });
        at = next;
    }
    original.push(hx::point(text.len));
    for ch in codes {
        for n in [-100, -20, -6, -2, -1, 0, 1, 2, 3, 7, 17, 100] {
            for inclusive in [false, true] {
                for extend in [false, true] {
                    result.clear();
                    result.append(original);
                    hx::find_chars(text, result, ch, n, inclusive, extend, 573);
                    for r, i in original { assert(result[i] == hx::find_char(text, r, ch, n, inclusive, extend)); }
                }
            }
        }
    }
    hx::invalidate_lines();
}

// Deadline 1 has already elapsed. Each pass is forced through one polling
// interval, including while a higher-priority branch remains undecided.
// Compare every bounded subrange with the prioritized machine, including
// partial suffixes, captures spanning the gap and variable-width folds.
fn wildcard_search_tests() {
    var p = hxre::Program {};
    var fast = hxre::Machine {};
    var full = hxre::Machine {};
    var err: u8[>..] = [];
    let text = "aabaabaaab\rab\nKſ猫KſkSs猫λa猫";
    for pattern in ["(a)(.*)(aab)", "((a.*?)(ab))", "(a){2}(.+?)(b)", "(a)(b){0}.*(a)",
                    "(?i)((K)(s))(.{1,})((k)S)", "(?i)k(.*?)(s)", "(?s)(a)(.*)(猫)", "猫(.+)猫",
                    "a(.*)\\nb", "a\\r.*b", "a(?s:.).*b", "a.*b.*c", "(a.)(.*)b", "a(.)*b",
                    "a.?.*b", "a.*", "a.*b$", "(?i:a).*b", "(?i)λ.*b", "a(.{0,3})b"] {
        assert(hxre::compile(p, pattern, false, true, err));
        assert(hx::disjoint_width(p) == 0);
        var start = 0;
        while start < text.len {
            var end = start;
            while end <= text.len {
                let found = hxre::find_match(p, fast, text, start, end, true);
                var it = hxre::Iter { at: start, .. };
                let expected = hxre::scan_nfa(p, full, text, it, end, true, 0);
                assert(found.start == expected.start && found.end == expected.end);
                if found.start >= 0 {
                    hxre::capture_slots(fast, found.trail, p.groups.len);
                    hxre::capture_slots(full, expected.trail, p.groups.len);
                    assert(fast.slots == full.slots);
                }
                if end == text.len { break; }
                end = hx::next_char(text, end);
            }
            start = hx::next_char(text, start);
        }
    }
}

fn preview_run_tests() {
    var text: u8[>..] = [];
    var source: hx::Range[>..] = [];
    for i in 144 {
        let start = text.len;
        text.append(if i%3 == 0 { "ab🦆éabc\r\n" } else if i%3 == 1 { "🇵🇱🇦🇺👩🏼‍💻\n" } else { "aa a1234!\n" });
        var r = hx::with_direction(hx::range(start, text.len), i%2 == 0);
        r.old_col = i+1;
        r.old_row = i;
        source.push(r);
    }
    source.push(hx::Range { anchor: text.len, head: text.len, old_col: 5, old_row: 1 });
    var err: u8[>..] = [];
    var expected: hx::Range[>..] = [];
    var output: hx::Range[>..] = [];
    var runs: hx::PreviewRun[>..] = [];
    for pattern in [".", "(?s:.)", "\\w+", "\\b", "^|$", "\\r|\\n", "🇦|🇺", "👩|💻", "\\p{M}", "\\pL?",
                    "e|́a", "(?:a?|b?)*", "\\A|\\z", "(?:.??)", "[0-9]", "a\\b", "nope"] {
        assert(hx::prepare_query(text, pattern, false, err, "\r\n"));
        for action in [hx::RegexAction.Select, hx::RegexAction.Split, hx::RegexAction.Keep, hx::RegexAction.Remove] {
            var primary = 1;
            let matched, overflow = hx::regex_bounded(text, source, expected, primary, action, 20000);
            assert(!overflow);
            runs.clear();
            var state = hx::SelectionScan { action: action, .. };
            var boundaries = hx::GraphemeBoundaryCursor {};
            while hx::preview_matches(text, source, runs, state, boundaries, 20000, 1) == hx::MatchProgress.Pending {}
            hx::publish_preview(source, runs, output);
            assert((output.len > 0) == matched);
            if matched { assert(output == expected && primary == 0); }
        }
    }
    text.clear();
    text.resize(65536, 'x');
    assert(hx::prepare_query(text, "x", false, err));
    let one = [hx::range(text.len, 0)];
    for limit in [65535, 65536] {
        runs.clear();
        var state = hx::SelectionScan {};
        var boundaries = hx::GraphemeBoundaryCursor {};
        var step = hx::MatchProgress.Pending;
        while step == hx::MatchProgress.Pending {
            step = hx::preview_matches(text, one, runs, state, boundaries, limit, 1);
        }
        assert((step == hx::MatchProgress.Complete) == (limit == 65536));
        assert(runs.len == 1 && runs[0] == hx::PreviewRun { 0, 1, limit });
        hx::publish_preview(one, runs, output);
        assert(output.len == limit);
        for r, i in output { assert(r == hx::range(i, i+1)); }
    }
}

fn selection_scan_tests() {
    var text: u8[>..] = [];
    var source: hx::Range[>..] = [];
    for i in 4096 {
        let start = text.len;
        text.append(if i%2 == 0 { "ab🦆cd\r\n" } else { "1234\n" });
        source.push(hx::with_direction(hx::range(start, text.len), i%3 != 0));
    }
    source.push(hx::point(text.len));
    var all: hx::Range[>..] = [];
    var parts: hx::Range[>..] = [];
    for pattern in ["\\b|\\d", "ab(🦆)", "[0-9]+", "\\r?\\n", "(?m:^|$)", "q.*q", "(?:a?)*", "\\z"] {
        var err: u8[>..] = [];
        assert(hx::prepare_query(text, pattern, false, err, "\r\n"));
        for action in [hx::RegexAction.Select, hx::RegexAction.Split, hx::RegexAction.Keep, hx::RegexAction.Remove] {
            for limit in [1024, 50000] {
                all.clear();
                parts.clear();
                var baseline = hx::SelectionScan { action: action, .. };
                let expected = hx::scan_selections(text, source, all, baseline, limit);
                var state = hx::SelectionScan { action: action, .. };
                var paused = 0;
                loop {
                    let step = hx::scan_selections(text, source, parts, state, limit, 1);
                    if step != hx::MatchProgress.Pending {
                        assert(step == expected && parts == all);
                        break;
                    }
                    assert(state.index < source.len && parts.len <= all.len);
                    paused++;
                    assert(paused < 2048);
                }
                assert(paused > 0);
            }
        }
    }
    // A single selection may pause in the middle of a greedy split.
    var err: u8[>..] = [];
    assert(hx::prepare_query(text, "ab|(?s:🦆.*x)|\\n", false, err));
    let one = [hx::range(0, text.len)];
    all.clear();
    var ready = hx::SelectionScan { action: hx::RegexAction.Split, .. };
    let expected = hx::scan_selections(text, one, all, ready, 12);
    parts.clear();
    var state = hx::SelectionScan { action: hx::RegexAction.Split, .. };
    assert(hx::scan_selections(text, one, parts, state, 12, 1) == hx::MatchProgress.Pending);
    assert(state.iter.resume > 0 && state.segment == 2);
    assert(hx::scan_selections(text, one, parts, state, 12) == expected);
    assert(expected == hx::MatchProgress.Overflow && parts == all);
}

fn resume_search_tests() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var complete = hxre::Machine {};
    var err: u8[>..] = [];
    var text: u8[>..] = [];
    text.resize(4093, 'x');
    text.append("Kſtar");
    for _ in 3000 { text.append("猫λ"); }
    text.append("\r\nFirst line has 123 5678\r\nLast line 789\n");
    for pattern in ["kstar", "star", "kstar|k|ks", "\\bfirst\\b|123|789", "猫λ猫λ猫λ!", "\\d+", "^first", "^last.*$", "(?s:x.+z|x.+3|x)",
                    "\\A.|.\\n\\z", "(?-m:^x|.{1,5}\\n$)", "(?:1|789)\\n\\z",
                    "\\A(x.+z|x)", "(?s:x.*)", "x+|\\z", "x+|\\d+|$", "\\p{Han}+", ".{100,500}",
                    "(?-i:猫.*?line)", "(?s-i:(x)(.*?)(789))", "(?s-i)(x)(.{4200,})(猫λ)",
                    "(?s-i)(x)(.*)(猫λ)", "(?i)(K)(.*?)(star)", "(?is)(k)(.{5000,})(line)",
                    "http|https?://", "(?:a?|b?)*k", "(ab)?foo|[1-3]+", "(?:cat|猫)+\\d",
                    "[猫λ]{1025,2049}", "[猫λ]{1025,2049}?", "[猫λ]{6001,}", "([a-z0-9_]{3100,})", "(\\w+)", "[0-9]+|\\r?\\n"] {
        assert(hxre::compile(p, pattern, true, true, err));
        var iter = hxre::Iter {};
        var reference = hxre::Iter {};
        var paused = 0;
        while true {
            let actual = hxre::resume_match(p, m, text, iter, 1);
            if actual.start == -2 {
                assert(iter.at == reference.at);
                paused += 1;
                assert(paused < 1000);
                continue;
            }
            let expected = hxre::next_match(p, complete, text, reference, text.len, false);
            assert(actual == expected && iter.at == reference.at);
            if actual.start < 0 { break; }
        }
        assert(paused > 0);
    }
    assert(hxre::compile(p, "\\d+", false, false, err));
    var it = hxre::Iter {};
    assert(hxre::resume_match(p, m, text, it, 1).start == -2);
    let first = hxre::resume_match(p, m, text, it, 0);
    assert(text[first.start..first.end] == "123");
    it.at = hx::next_line(text, first.end);
    let next = hxre::resume_match(p, m, text, it, 0);
    assert(text[next.start..next.end] == "789");
    assert(hxre::resume_match(p, m, text, it, 0).start == -1);
    // Cancel with live greedy threads, then reuse the machine for a new file.
    assert(hxre::compile(p, ".+z|abc", false, false, err));
    it = hxre::Iter {};
    assert(hxre::resume_match(p, m, text, it, 1).start == -2);
    it = hxre::Iter {};
    let fresh = hxre::resume_match(p, m, "012abc", it, 0);
    assert(fresh.start == 3 && fresh.end == 6);

    // At the deadline the short alternative has accepted, but a higher
    // priority branch with a different UTF-8 byte length is still live.
    assert(hxre::compile(p, "kstar|k|ks", true, true, err));
    it = hxre::Iter {};
    assert(hxre::resume_match(p, m, text, it, 1).start == -2);
    assert(it.phase == hxre::Phase.Forward && it.resume == 4096);
    let longer = hxre::resume_match(p, m, text, it, 1);
    assert(longer.start == 4093 && text[longer.start..longer.end] == "Kſtar");
    assert(hxre::compile(p, "(foo|bar)", true, true, err));
    let captured = hxre::find_match(p, m, "a Bar", 0, 5, true);
    hxre::capture_slots(m, captured.trail, p.groups.len);
    assert(m.slots == [-1, -1, 2, 5]);
    assert(hxre::compile(p, "(foo)|(bar)", true, true, err));
    var pattern: u8[>..] = [];
    for i in 500 {
        if i > 0 { pattern.push('|'); }
        format(pattern, "\\bfile-", i, "\\.goose\\b");
    }
    assert(hxre::compile(p, pattern, true, true, err));
    let paths = "file-451.goose2 file-421.goose";
    let file = hxre::find_match(p, m, paths, 0, paths.len, false);
    assert(paths[file.start..file.end] == "file-421.goose");
}

// ReverseSearchCache tests from helix-core/src/search.rs. Replay every
// UTF-8 scalar boundary, even those inside a greedy or empty match.
fn reverse_comparison(text: const u8[:], pattern: const u8[:]) {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    assert(hxre::compile(p, pattern, false, true, err));
    var cache = hx::ReverseSearchCache { capacity: 8, .. };
    for pass in 2 {
        var end = if pass == 0 { text.len } else { 0 };
        while true {
            let expected = hx::last_match(p, m, text, 0, end);
            let actual = hx::reverse_find(cache, p, m, text, end);
            if actual != expected { print("reverse mismatch: ", pattern, " at ", end); }
            assert(actual == expected && cache.size <= 8);
            assert(hx::reverse_find(cache, p, m, text, end) == expected);
            if pass == 0 {
                if end == 0 { break; }
                end = hx::prev_char(text, end);
            } else {
                if end == text.len { break; }
                end = hx::next_char(text, end);
            }
        }
    }
}

fn counted_reverse(text: const u8[:], pattern: const u8[:], n: i64, wrap: bool, extend: bool) {
    var expected: hx::Range[>..] = [hx::point(text.len)];
    var actual: hx::Range[>..] = [hx::point(text.len)];
    var e = 0;
    var a = 0;
    var err: u8[>..] = [];
    for _ in n { let _ = hx::search(text, expected, e, pattern, -1, extend, wrap, true, err); }
    let _ = hx::search(text, actual, a, pattern, -n, extend, wrap, true, err);
    assert(err.len == 0);
    assert(expected == actual && e == a);
}

fn motion_scan_tests() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var reference = hxre::Machine {};
    var cache = hx::ReverseSearchCache { capacity: 11, .. };
    var err: u8[>..] = [];
    var text: u8[>..] = [];
    text.append("head\n");
    for _ in 1200 { text.append("ab aba👋Kα\r\n"); }
    text.append("Tail\n");
    var pauses = 0;
    for pattern in ["ab", "aba", "(?i:Kα)", "[αa]", "\\b", "^", "$", "q", "a.+?b", "(?s:a.*Z)",
                    ".*", "\\A.|.\\n\\z", "(?:a?|b?)*k", "a.{1,4}", "Tail", "absent", "head"] {
        assert(hxre::compile(p, pattern, false, true, err));
        hx::clear_reverse(cache);
        for direction in [-1, 1] {
            for wrap in [false, true] {
                for at in [text.len, text.len-1, text.len-7, 5600, 5, 0, 13339] {
                    var state = hx::begin_motion(text, hx::point(at), direction, wrap);
                    let origin = state.origin;
                    var expected = if direction > 0 { hxre::find_match(p, reference, text, origin, text.len, false) }
                                   else { hx::last_match(p, reference, text, 0, origin) };
                    let wrapped = wrap && expected.start < 0;
                    if wrapped {
                        expected = if direction > 0 { hxre::find_match(p, reference, text, 0, text.len, false) }
                                   else { hx::last_match(p, reference, text, origin, text.len) };
                    }
                    hx::search_wrapped = false;
                    hx::search_exhausted = false;
                    var yielded = 0;
                    loop {
                        let hit = hx::motion_hit(text, p, m, cache, state, 1);
                        if hit.start != -2 {
                            assert(hit == expected && state.wrapped == wrapped);
                            assert(hx::search_wrapped == (wrapped && expected.start >= 0));
                            assert(hx::search_exhausted == (expected.start < 0));
                            break;
                        }
                        if direction < 0 { assert(cache.end < 0); }
                        yielded++;
                        assert(yielded < 4096);
                    }
                    pauses += yielded;
                }
            }
        }
    }
    assert(pauses > 0);
    // Cancel after partial collection and restart from the same boundary.
    // The incomplete ring must not be used as if it held the final hit.
    hx::clear_reverse(cache);
    assert(hxre::compile(p, "a.", false, true, err));
    var scan = hx::begin_motion(text, hx::point(text.len), -1, false);
    assert(hx::motion_hit(text, p, m, cache, scan, 1).start == -2);
    assert(cache.size > 0 && cache.end < 0);
    assert(hx::reverse_find(cache, p, m, text, text.len) == hx::last_match(p, reference, text, 0, text.len));
    // The cached seed is itself a long greedy match. Resume its replay
    // before admitting later hits at the new upper boundary.
    hx::clear_reverse(cache);
    assert(hxre::compile(p, "(?s:head.*α)", false, true, err));
    let full = hx::reverse_find(cache, p, m, text, text.len);
    assert(full.end > 16384);
    scan = hx::begin_motion(text, hx::point(text.len-1), -1, false);
    assert(hx::motion_hit(text, p, m, cache, scan, 1).start == -2);
    assert(scan.scan.phase == hx::ReversePhase.Seed);
    assert(hx::motion_hit(text, p, m, cache, scan, 0) == full);
}

fn reverse_window_tests() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    var cache = hx::ReverseSearchCache { capacity: 8, .. };
    var text: u8[>..] = [];
    for _ in 370 { text.append("Alpha beta kKsſ βσς\r\n"); }
    for pattern in [".", "a", "\\bAlpha\\b", "k", "β", "(?i)σ", "(?i)Kſ", "(?i)\\bα\\b",
                    "absent", "[a-z]", "\\w", "\\b.", "^A", "ς$", "(?-m)^A"] {
        assert(hxre::compile(p, pattern, true, true, err));
        let width = hx::disjoint_width(p);
        assert(width > 0);
        hx::clear_reverse(cache);
        var end = text.len;
        for i in 36 {
            if i == 19 { end = text.len; }
            let expected = hx::last_match(p, m, text, 0, end);
            assert(hx::reverse_find(cache, p, m, text, end) == expected);
            let start = hx::floor_char(text, i*31);
            let a, b = hx::reverse_window(p, m, text, start, end, width);
            assert(hx::last_match(p, m, text, a, b) == hx::last_match(p, m, text, start, end));
            end = hx::floor_char(text, end-(if i%3 == 0 { 1 } else { 511 }));
        }
    }
    for pat in ["aa", "abcab", "(?i)ſkS", "(?i)Σaς", "a+", "[a-z]?", "^$", "a|ab"] {
        assert(hxre::compile(p, pat, false, true, err));
        assert(hx::disjoint_width(p) == 0);
    }
    // A match split across either suffix boundary must remain visible.
    for pattern in ["α🎁b", "(?i)Kσſ", "needle", "\\bword\\b", "(?i)β", "\\p{Greek}"] {
        assert(hxre::compile(p, pattern, false, false, err));
        for n in [1024, 2048, 4096] {
            for i in 24 {
                text.clear();
                text.resize(70, 'x');
                text.append(" α🎁b Kσſ needle word β ");
                text.resize(text.len+n-i, 'x');
                let stop = text.len;
                hx::clear_reverse(cache);
                let expected = hx::last_match(p, m, text, 0, stop);
                assert(expected.start >= 0);
                assert(hx::reverse_find(cache, p, m, text, stop) == expected);
                assert(hx::reverse_find(cache, p, m, text, expected.start) ==
                       hx::last_match(p, m, text, 0, expected.start));
            }
        }
    }
}

fn reverse_tests() {
    let texts: const u8[:][3] = ["aaaaaaaaa b aaa\nfoo foo\r\nαβ é 🇵🇱\n", "baa baab aaaaaa", "abc\r\ndef\nabc\n"];
    let patterns: const u8[:][19] = [
        "a{1,4}", "a+", "a*", "a*|b", "a+|", "", ".*", ".+?", "[a-z]+",
        "(?s).{0,3}", "(?m)^", "(?m)$", "\\A|\\z", "\\b", "\\b[a-z]+\\b",
        "(?m)^abc$", "(?:aa|a)", "(?:a|aa)", "α|e\\p{M}*|🇵🇱",
    ];
    for txt in texts {
        for pat in patterns { reverse_comparison(txt, pat); }
    }
    reverse_comparison("aa baaa baa", "a{1,1000}");
    reverse_comparison("aa baaa baa", "b|a*");
    reverse_comparison("aa baaa baa", "a+|$");
    reverse_comparison("aa baaa baa", "\\baaa\\b|ba|aba|b|a");
    reverse_comparison("αKſtar Ks k α", "(?i)kstar|α|k|ks");
    counted_reverse("needle x needle\nneedle\n", "needle", 12, true, false);
    counted_reverse("aaaaa b aaaaaaaaa\n", "a{1,4}", 7, true, false);
    counted_reverse("baa baab aaaaaa\n", "a*|b", 8, true, false);
    counted_reverse("abc\r\ndef\nabc\n", "(?m)^|$", 12, false, false);
    counted_reverse("αβ é 🇵🇱 α é\n", "α|e\\p{M}*|🇵🇱", 12, true, true);
    counted_reverse("aaaaa\n", "aa", 9, true, true);
    var repeated: u8[>..] = [];
    for _ in 5000 { repeated.append("aa "); }
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var cache = hx::ReverseSearchCache {};
    var err: u8[>..] = [];
    var out: u8[>..] = [];
    assert(hxre::compile(p, "aa", false, true, err));
    var end = repeated.len;
    for _ in 5000 {
        let hit = hx::reverse_find(cache, p, m, repeated, end);
        assert(hit.start == end - 3 && hit.end == end - 1);
        assert(cache.size <= hx::MAX_REVERSE_MATCHES);
        end = hit.start;
    }
    assert(end == 0);
    assert(hx::substitute(repeated, "(aa )+", "$1", true, false, out, err) == 1 && out == "aa ");
    var ranges: hx::Range[>..] = [hx::point(repeated.len)];
    var primary = 0;
    assert(hx::search(repeated, ranges, primary, "aa", -1, false, false, false, err, "\n", 500));
    assert(hx::search_reverse.size == hx::MAX_REVERSE_MATCHES);
    assert(hx::search(repeated, ranges, primary, "aa", -1, false, false, false, err, "\n", 500));
    assert(hx::search_reverse.size == hx::MAX_REVERSE_MATCHES-1);
    assert(!hx::search_wrapped && !hx::search_exhausted);
    for &ch in repeated { ch = 'A'; }
    assert(!hx::search(repeated, ranges, primary, "aa", -1, false, true, false, err, "\n", 501));
    assert(hx::search_exhausted);
    ranges[0] = hx::point(0);
    assert(hx::search(repeated, ranges, primary, "aa", -1, false, true, true, err, "\n", 501));
    assert(hx::search_wrapped && !hx::search_exhausted);
    assert(ranges[0] == hx::range(repeated.len-2, repeated.len));
}

fn check_increment(text: const u8[:], amount: i64, expected: const u8[:]) {
    var out: u8[>..] = [];
    if !hx::increment(text, amount, out) || out != expected {
        print(text, " ", amount, " expected ", expected, " got ", out);
        assert(false);
    }
}

fn bounded_transform_tests() {
    var out: u8[>..] = [];
    out.append("prefix");
    assert(!hx::case_bounded("İ", hx::LetterCase.Lower, out, 8));
    assert(!hx::case_bounded("ΐ", hx::LetterCase.Upper, out, 11));
    assert(out == "prefix");
    assert(!hx::case_bounded("İİİ", hx::LetterCase.Switch, out, 14));
    assert(out == "prefix");
    assert(hx::case_bounded("ΣΣΣ", hx::LetterCase.Lower, out, 12));
    assert(out == "prefixσσς");
    out.pop_n(6);
    assert(hx::case_bounded("İ", hx::LetterCase.Switch, out, 9));
    assert(out == "prefixi̇");
    let found, fits = hx::increment_bounded("9____9", 10000, out, 29);
    assert(found && !fits && out == "prefixi̇");
    let ok, room = hx::increment_bounded("9____9", 10000, out, 30);
    assert(ok && room && out == "prefixi̇1____0____0____9____9");
    let date, enough = hx::increment_bounded("23:59", 1, out, 34);
    assert(date && !enough && out.len == 30);
    let valid, space = hx::increment_bounded("23:59", 1, out, 35);
    assert(valid && space && out[30..] == "00:00");
}

fn increment_tests() {
    bounded_transform_tests();
    // The formatting arena can already hold earlier edits. A carry
    // repeats full separator runs even when a group is very wide.
    var digits: u8[>..] = "9";
    for _ in 500000 { digits.push('_'); }
    digits.push('9');
    var values: u8[>..] = "prefix";
    assert(!hx::increment("0b2", 1, values) && values == "prefix");
    assert(hx::increment(digits, 1, values));
    assert(values.len == 1000009 && values[..7] == "prefix1");
    assert(values[7..500007] == digits[1..500001]);
    assert(values[500007] == '0' && values[1000008] == '0');
    assert(values[500008..1000008] == digits[1..500001]);
    check_increment("170141183460469231731687303715884105727", 1, "170141183460469231731687303715884105727");
    check_increment("-170141183460469231731687303715884105728", -1, "-170141183460469231731687303715884105728");
    check_increment("0xffffffffffffffffffffffffffffffff", 1, "0x00000000000000000000000000000000");
    check_increment("0x7fffffffffffffffffffffffffffffff", 1, "0x7fffffffffffffffffffffffffffffff");
    check_increment("-0001", 2, "0001");
    var out: u8[>..] = [];
    assert(!hx::increment("170141183460469231731687303715884105728", 1, out));
    assert(!hx::increment("_9", 1, out));
    assert(!hx::increment("9_", 1, out));
    check_increment("100", 1, "101");
    check_increment("100", -1, "99");
    check_increment("99", 1, "100");
    check_increment("100", 1000, "1100");
    check_increment("100", -1000, "-900");
    check_increment("-1", 1, "0");
    check_increment("-1", 2, "1");
    check_increment("1", -1, "0");
    check_increment("1", -2, "-1");
    check_increment("0x0100", 1, "0x0101");
    check_increment("0x0100", -1, "0x00ff");
    check_increment("0x0001", -1, "0x0000");
    check_increment("0x0000", -1, "0x0000");
    check_increment("0xffffffffffffffff", 1, "0x10000000000000000");
    check_increment("0xffffffffffffffff", 2, "0x10000000000000001");
    check_increment("0xffffffffffffffff", -1, "0xfffffffffffffffe");
    check_increment("0xABCDEF1234567890", 1, "0xABCDEF1234567891");
    check_increment("0xabcdef1234567890", 1, "0xabcdef1234567891");
    check_increment("0o0107", 1, "0o0110");
    check_increment("0o0110", -1, "0o0107");
    check_increment("0o0001", -1, "0o0000");
    check_increment("0o7777", 1, "0o10000");
    check_increment("0o1000", -1, "0o0777");
    check_increment("0o0107", 10, "0o0121");
    check_increment("0o0000", -1, "0o0000");
    check_increment("0o1777777777777777777777", 1, "0o2000000000000000000000");
    check_increment("0o1777777777777777777777", 2, "0o2000000000000000000001");
    check_increment("0o1777777777777777777777", -1, "0o1777777777777777777776");
    check_increment("0b00000100", 1, "0b00000101");
    check_increment("0b00000100", -1, "0b00000011");
    check_increment("0b00000100", 2, "0b00000110");
    check_increment("0b00000100", -2, "0b00000010");
    check_increment("0b00000001", -1, "0b00000000");
    check_increment("0b00111111", 10, "0b01001001");
    check_increment("0b11111111", 1, "0b100000000");
    check_increment("0b10000000", -1, "0b01111111");
    check_increment("0b0000", -1, "0b0000");
    check_increment("0b1111111111111111111111111111111111111111111111111111111111111111", 1, "0b10000000000000000000000000000000000000000000000000000000000000000");
    check_increment("0b1111111111111111111111111111111111111111111111111111111111111111", 2, "0b10000000000000000000000000000000000000000000000000000000000000001");
    check_increment("0b1111111111111111111111111111111111111111111111111111111111111111", -1, "0b1111111111111111111111111111111111111111111111111111111111111110");
    check_increment("999_999", 1, "1_000_000");
    check_increment("1_000_000", -1, "999_999");
    check_increment("-999_999", -1, "-1_000_000");
    check_increment("0x0000_0000_0001", 8589869056, "0x0001_ffff_0001");
    check_increment("0x0000_0000", -1, "0x0000_0000");
    check_increment("0x0000_0000_0000", -1, "0x0000_0000_0000");
    check_increment("0b01111111_11111111", 1, "0b10000000_00000000");
    check_increment("0b11111111_11111111", 1, "0b1_00000000_00000000");
    check_increment("999__999", 1, "1__000__000");
    check_increment("999__999__999", 1, "1__000__000__000");
    check_increment("-999__999", -1, "-1__000__000");
    check_increment("-99__999", -1, "-100__000");
    check_increment("0xFFFF__FFFF", 1, "0x1__0000__0000");
    check_increment("0o777__777", 1, "0o1__000__000");
    check_increment("0b1111__1111", 1, "0b1__0000__0000");
    check_increment("0___1", 1, "0___2");
    check_increment("0___1", -2, "-0___1");
    check_increment("01__002", 1, "01__003");
}

fn date_tests() {
    check_increment("2020-02-28", 1, "2020-02-29");
    check_increment("2020-02-29", 1, "2020-03-01");
    check_increment("2020-01-31", 1, "2020-02-01");
    check_increment("2020-01-20", 1, "2020-01-21");
    check_increment("2021-01-01", -1, "2020-12-31");
    check_increment("2021-01-31", -2, "2021-01-29");
    check_increment("2020-02-28", 1, "2020-02-29");
    check_increment("2021-02-28", 1, "2021-03-01");
    check_increment("2021-03-01", -1, "2021-02-28");
    check_increment("2020-02-29", -1, "2020-02-28");
    check_increment("2020-02-20", -1, "2020-02-19");
    check_increment("2021-03-01", -1, "2021-02-28");
    check_increment("1980/12/21", 100, "1981/03/31");
    check_increment("1980/12/21", -100, "1980/09/12");
    check_increment("1980/12/21", 1000, "1983/09/17");
    check_increment("1980/12/21", -1000, "1978/03/27");
    check_increment("2021-11-24 07:12:23", 1, "2021-11-24 07:13:23");
    check_increment("2021-11-24 07:12", 1, "2021-11-24 07:13");
    check_increment("Wed Nov 24 2021", 1, "Thu Nov 25 2021");
    check_increment("24-Nov-2021", 1, "25-Nov-2021");
    check_increment("2021 Nov 24", 1, "2021 Nov 25");
    check_increment("Nov 24, 2021", 1, "Nov 25, 2021");
    check_increment("7:21:53 am", 1, "7:22:53 am");
    check_increment("7:21:53 AM", 1, "7:22:53 AM");
    check_increment("7:21 am", 1, "7:22 am");
    check_increment("23:24:23", 1, "23:25:23");
    check_increment("23:24", 1, "23:25");
    check_increment("23:59", 1, "00:00");
    check_increment("23:59:59", 1, "00:00:59");
    var out: u8[>..] = [];
    assert(!increment::date_time("0000-00-00", 1, out));
    assert(!increment::date_time("1980-2-21", 1, out));
    assert(!increment::date_time("1980-12-1", 1, out));
    assert(!increment::date_time("12345", 1, out));
    assert(!increment::date_time("2020-02-30", 1, out));
    assert(!increment::date_time("1999-12-32", 1, out));
    assert(!increment::date_time("19-12-32", 1, out));
    assert(!increment::date_time("1-2-3", 1, out));
    assert(!increment::date_time("0000/00/00", 1, out));
    assert(!increment::date_time("1980/2/21", 1, out));
    assert(!increment::date_time("1980/12/1", 1, out));
    assert(!increment::date_time("12345", 1, out));
    assert(!increment::date_time("2020/02/30", 1, out));
    assert(!increment::date_time("1999/12/32", 1, out));
    assert(!increment::date_time("19/12/32", 1, out));
    assert(!increment::date_time("1/2/3", 1, out));
    assert(!increment::date_time("123:456:789", 1, out));
    assert(!increment::date_time("11:61", 1, out));
    assert(!increment::date_time("2021-55-12 08:12:54", 1, out));
}

fn check_wrap(text: const u8[:], width: i64, expected: const u8[:]) {
    var out: u8[>..] = [];
    hx::reflow_hard_wrap(text, width, out);
    if out != expected {
        print(text, " ", width, " expected ", expected, " got ", out);
        assert(false);
    }
}

fn wrap_tests() {
    assert(hx::unicode_span_width("\xc2\xad", 0, 2) == 1 && hx::reflow_width(0xad) == 0);
    check_wrap("a\xc2\xadbcd e f", 4, "a\xc2\xadbcd\ne f");
    check_wrap("a៘ab cd", 3, "a\n៘\nab\ncd");
    check_wrap("a\x1b]link here\x07 z", 5, "a\x1b]link\nhere\x07\nz");
    check_wrap("foo bar baz", 5, "foo\nbar\nbaz");
    check_wrap("foo\r\nbar\r\n", 5, "foo\nbar\n");
    check_wrap("> Memory\n> safety without garbage\n> collection.\n", 20, "> Memory safety\n> without garbage\n> collection.\n");
    check_wrap("📖 abc def", 6, "📖 abc\ndef");
    check_wrap("a bcdefgh", 4, "a\nbcde\nfgh");
    check_wrap("one\ntwo   three", 18, "one two   three");
    var bounded: u8[>..] = [];
    bounded.append("old");
    let wrapped = "old> ab\n> cd\n> ef\n";
    for _ in 2 {
        assert(!hx::reflow_bounded("> ab\n> cd ef\n", 4, bounded, wrapped.len-1));
        assert(bounded == "old");
    }
    assert(hx::reflow_bounded("> ab\n> cd ef\n", 4, bounded, wrapped.len));
    assert(bounded == wrapped);
    assert(!hx::reflow_bounded("no break", 18, bounded, wrapped.len+7));
    assert(bounded == wrapped);
    assert(!hx::reflow_bounded("a\n", 80, bounded, wrapped.len+1));
    assert(bounded == wrapped);
    // A very wide paragraph should still have balanced lines, without
    // trying every possible start/end pair.
    var wide: u8[>..] = [];
    var result: u8[>..] = [];
    for _ in 20000 { wide.append("a "); }
    hx::reflow_hard_wrap(wide, 20000, result);
    assert(result.len == 39999 && result[19999] == '\n');
    assert(result[..19999] == wide[..19999] && result[20000..] == wide[20000..39999]);
}

fn run_vector(v: vectors::Case) -> hx::Range {
    let r = hx::range(v.a, v.b);
    if v.op == "grapheme_aligned" { return hx::grapheme_aligned(v.text, r); }
    if v.op == "min_width_1" { return hx::min_width_1(v.text, r); }
    if v.op == "put_cursor" { return hx::put_cursor(v.text, r, v.arg, true); }
    if v.op == "cursor" { return hx::point(hx::cursor(v.text, r)); }
    if v.op == "find_char" { return hx::point(hx::find_nth_char(v.text, v.arg, v.a, v.count)); }
    if v.op == "line_range" {
        let start, end = hx::line_range(v.text, r);
        return hx::range(start, end);
    }
    if v.op == "paragraph" { return hx::move_paragraph(v.text, r, v.count, v.arg != 0); }
    if v.op == "paragraph_object" { return hx::textobject_paragraph(v.text, r, v.arg != 0, v.count); }
    if starts_with(v.op, "word_") { return hx::textobject_word(v.text, r, v.op == "word_around", false); }
    if starts_with(v.op, "pair_") { return hx::textobject_pair(v.text, r, v.arg, v.op == "pair_around", v.count); }
    assert(starts_with(v.op, "next_") || starts_with(v.op, "prev_"));
    let kind = if find(v.op, "_sub_") >= 0 { hx::Words.Sub }
               else if find(v.op, "_long_") >= 0 { hx::Words.Long } else { hx::Words.Word };
    return hx::move_word(v.text, r, v.count, starts_with(v.op, "next_"), ends_with(v.op, "_end"), kind, false);
}

fn upstream_vectors() {
    var failed = 0;
    for v, i in vectors::CASES {
        let actual = run_vector(v);
        if actual.anchor != v.c || actual.head != v.d {
            print("case ", i, " ", v.op, " expected ", v.c, ",", v.d, " got ", actual.anchor, ",", actual.head);
            failed += 1;
        }
    }
    assert(failed == 0);
    print(vectors::CASES.len, " upstream selection, movement, search and text object cases passed");
}

struct PredicateCase { op: const u8[:], id: i64, kind: ts::StepKind, value: const u8[:], pass: bool }

// One match has the nodes "a", "b" and "a\nb" as @x and "a" as @y. Predicates
// without "any" hold for every node. The others need one, also any-of.
fn predicate_tests() {
    let text = "a b a\nb a";
    let raw = [
        ts::RawCapture { id: 0, start: 0, end: 1, kind: "name", child_first: 0, child_end: 0, .. },
        ts::RawCapture { id: 1, start: 8, end: 9, kind: "list", child_first: 0, child_end: 0, .. },
        ts::RawCapture { id: 0, start: 2, end: 3, kind: "name", child_first: 0, child_end: 0, .. },
        ts::RawCapture { id: 0, start: 4, end: 7, kind: "name", child_first: 0, child_end: 0, .. },
    ];
    let cases = [
        PredicateCase { op: "eq?", id: 0, kind: ts::StepKind.Text, value: "a", pass: false },
        PredicateCase { op: "not-eq?", id: 0, kind: ts::StepKind.Text, value: "x", pass: true },
        PredicateCase { op: "any-eq?", id: 0, kind: ts::StepKind.Text, value: "b", pass: true },
        PredicateCase { op: "any-not-eq?", id: 0, kind: ts::StepKind.Text, value: "x", pass: false },
        PredicateCase { op: "eq?", id: 2, kind: ts::StepKind.Text, value: "a", pass: true },
        PredicateCase { op: "any-eq?", id: 2, kind: ts::StepKind.Text, value: "a", pass: false },
        PredicateCase { op: "match?", id: 0, kind: ts::StepKind.Text, value: "^(a|b)", pass: true },
        PredicateCase { op: "match?", id: 0, kind: ts::StepKind.Text, value: "^.$", pass: false },
        PredicateCase { op: "not-match?", id: 0, kind: ts::StepKind.Text, value: "^b", pass: false },
        PredicateCase { op: "any-match?", id: 0, kind: ts::StepKind.Text, value: "^.$", pass: true },
        PredicateCase { op: "any-not-match?", id: 0, kind: ts::StepKind.Text, value: "^.$", pass: true },
        PredicateCase { op: "any-of?", id: 0, kind: ts::StepKind.Text, value: "b", pass: true },
        PredicateCase { op: "any-of?", id: 2, kind: ts::StepKind.Text, value: "b", pass: false },
        PredicateCase { op: "not-any-of?", id: 0, kind: ts::StepKind.Text, value: "b", pass: true },
        PredicateCase { op: "eq?", id: 1, kind: ts::StepKind.Capture, value: "", pass: false },
        PredicateCase { op: "any-eq?", id: 1, kind: ts::StepKind.Capture, value: "", pass: true },
        PredicateCase { op: "not-kind-eq?", id: 0, kind: ts::StepKind.Text, value: "name", pass: false },
        PredicateCase { op: "offset!", id: 0, kind: ts::StepKind.Text, value: "1", pass: true },
    ];
    for case in cases {
        var groups = [ts::Group { pattern: 0, first: 0, past: raw.len, next: -1, .. }];
        var patterns = [ts::Pattern { first: 0, past: 4, tail: 0, .. }];
        let steps = [ts::Step { kind: ts::StepKind.Text, text: case.op, .. }, ts::Step { kind: ts::StepKind.Capture, id: case.id, .. },
                     ts::Step { kind: case.kind, id: 0, text: case.value }, ts::Step { kind: ts::StepKind.End, .. }];
        ts::apply_predicates(text, raw, groups, patterns, steps, ts::Kind.Indents, -1);
        assert(groups[0].keep == case.pass);
    }
    // An unknown predicate does not hide the next one.
    var groups = [ts::Group { pattern: 0, first: 0, past: raw.len, next: -1, .. }];
    var patterns = [ts::Pattern { first: 0, past: 6, tail: 0, .. }];
    let steps = [ts::Step { kind: ts::StepKind.Text, text: "offset!", .. }, ts::Step { kind: ts::StepKind.End, .. },
                 ts::Step { kind: ts::StepKind.Text, text: "eq?", .. }, ts::Step { kind: ts::StepKind.Capture, id: 0, .. },
                 ts::Step { kind: ts::StepKind.Text, text: "a", .. }, ts::Step { kind: ts::StepKind.End, .. }];
    ts::apply_predicates(text, raw, groups, patterns, steps, ts::Kind.Textobjects, -1);
    assert(!groups[0].keep);
}

// The fork drops a query with a predicate it does not know there.
fn query_check_tests() {
    let name = ts::Step { kind: ts::StepKind.Capture, id: 0, .. };
    let word = ts::Step { kind: ts::StepKind.Text, text: "a", .. };
    let local = ts::Step { kind: ts::StepKind.Text, text: "local", .. };
    var error: u8[>..] = [];
    assert(ts::check_predicate(ts::Kind.Tags, "eq?", [name, word], error) && ts::check_predicate(ts::Kind.Tags, "eq?", [name, name], error));
    assert(ts::check_predicate(ts::Kind.Highlights, "any-of?", [name], error));
    assert(ts::check_predicate(ts::Kind.Highlights, "is-not?", [local], error));
    assert(ts::check_predicate(ts::Kind.Textobjects, "offset!", [name, word], error));
    assert(ts::check_predicate(ts::Kind.Indents, "not-one-line?", [name], error));
    assert(!ts::check_predicate(ts::Kind.Highlights, "is-not?", [local, word], error) && error == "unknown property 'local'");
    error.clear();
    assert(!ts::check_predicate(ts::Kind.Highlights, "one-line?", [name], error) && error == "unknown predicate #one-line?");
    error.clear();
    assert(!ts::check_predicate(ts::Kind.Tags, "eq?", [name], error) && error == "invalid arguments for #eq?");
    assert(!ts::check_predicate(ts::Kind.Tags, "match?", [name, name], error) && !ts::check_predicate(ts::Kind.Tags, "any-of?", [word], error));
    assert(!ts::check_predicate(ts::Kind.Injections, "set!", [word], error));
    error.clear();
    let pattern = ts::Step { kind: ts::StepKind.Text, text: "(", .. };
    assert(!ts::check_predicate(ts::Kind.Tags, "match?", [name, pattern], error) && error.len > 0);
}

// Repeated names in one match form one extent. A declared movement
// capture wins over an around capture even if no movement survived.
fn grouped_object_tests() {
    let query .= hx::object_query;
    let names = ["function.inside", "function.around", "function.movement",
                 "comment.around", "_helper", "wrong.around", "class.invalid"];
    let groups = [ts::Group { first: 0, past: 4, .. },
                  ts::Group { first: 4, past: 5, keep: false, .. },
                  ts::Group { first: 5, past: 8, .. }];
    let raw = [
        ts::RawCapture { id: 1, start: 2, end: 4, kind: "", .. },
        ts::RawCapture { id: 3, start: 2, end: 4, kind: "", .. },
        ts::RawCapture { id: 0, start: 7, end: 10, kind: "", .. },
        ts::RawCapture { id: 1, start: 5, end: 11, kind: "", .. },
        ts::RawCapture { id: 2, start: 6, end: 12, kind: "", .. },
        ts::RawCapture { id: 4, start: 14, end: 15, kind: "", .. },
        ts::RawCapture { id: 1, start: 15, end: 21, kind: "", .. },
        ts::RawCapture { id: 0, start: 18, end: 20, kind: "", .. },
    ];
    hx::load_objects(names, 100, raw, groups);
    assert(query.captures.len == 4 && query.extents.len == 5);
    var hits: hx::Range[>..] = [];
    hx::select_objects('f', hx::Pick.Next, hits);
    assert(hits.len == 0);
    hx::select_objects('f', hx::Pick.Around, hits);
    assert(hits.len == 2 && hits[0] == hx::range(102, 111) && hits[1] == hx::range(115, 121));
    hits.clear();
    hx::select_objects('f', hx::Pick.Inside, hits);
    assert(hits.len == 2 && hits[0] == hx::range(107, 110) && hits[1] == hx::range(118, 120));
    hits.clear();
    hx::select_objects('c', hx::Pick.Previous, hits);
    assert(hits.len == 1 && hits[0] == hx::range(102, 104));
    hx::clear_objects();
    assert(query.extents.len == 0 && query.captures.len == 0);
}

fn capture_cache_tests() {
    grouped_object_tests();
    predicate_tests();
    query_check_tests();
    // helix-core/src/syntax/textobject_cache.rs. Equal lengths are
    // resolved by the original pattern order, including grouped gaps.
    var hits: hx::Range[>..] = [
        hx::range(0, 200), hx::range(20, 80), hx::range(30, 40), hx::range(25, 35),
        hx::range(30, 40), hx::range(90, 110), hx::range(110, 110),
    ];
    var idx: hx::CaptureRange[>..] = [];
    hx::index_ranges(hits, hx::Pick.Around, idx);
    for p in 0..221 {
        var want = hx::point(-1);
        for h in hits {
            if hx::contains_pos(h, p) && (want.anchor < 0 || h.head-h.anchor < want.head-want.anchor) {
                want = h;
            }
        }
        let picked, found = hx::pick_range(idx, p, hx::Pick.Around);
        assert(found == (want.anchor >= 0) && (!found || picked == want));
    }
    hits.clear();
    idx.clear();
    for i in 10000 { hits.push(hx::range(i*10, i*10+5)); }
    hx::index_ranges(hits, hx::Pick.Around, idx);
    let last, _ = hx::pick_range(idx, 99993, hx::Pick.Around);
    assert(last == hx::range(99990, 99995));
    for pos in [99995, 100000] {
        let _, found = hx::pick_range(idx, pos, hx::Pick.Around);
        assert(!found);
    }
    // 27 indexes of this size reach the limit, and the oldest ones leave.
    let cache .= hx::object_cache;
    hx::clear_objects();
    for i in 30 {
        cache.clock += 1;
        let _ = hx::keep_index(hx::ObjectIndex { window: hx::Window { layer: i, first: 0, past: 100000 },
                                                ch: 'f', pick: hx::Pick.Around, .. }, idx);
    }
    assert(cache.indexes.len == 26 && cache.ranges.len == 260000);
    for index in cache.indexes {
        assert(index.window.layer >= 4 && index.past-index.first == 10000);
        let picked, _ = hx::pick_range(cache.ranges[index.first..index.past], 123, hx::Pick.Around);
        assert(picked == hx::range(120, 125));
    }
    hx::clear_objects();
}

// Word jump labels alternate from the cursor. Skipped one-grapheme words
// and punctuation do not consume labels, and backward targets stay reversed.
fn jump_tests() {
    var words: hx::Range[>..] = [];
    let line = "aa bb c d == here xxxx 1234 __";
    hx::jump_words(line, 0, line.len, 14, 4, words);
    assert(words.len == 4);
    assert(words[0] == hx::range(18, 22));
    assert(words[1] == hx::range(5, 3));
    assert(words[2] == hx::range(23, 27));
    assert(words[3] == hx::range(2, 0));
    hx::jump_words(line, 0, line.len, 0, 1, words);
    assert(words.len == 1 && words[0] == hx::range(3, 5));
    hx::jump_words(line, 0, line.len, line.len, 1, words);
    assert(words.len == 1 && words[0] == hx::range(30, 28));
    hx::jump_words(line, 0, line.len, 0, 0, words);
    assert(words.len == 0);
    let unicode = "éx ___ = éff 中 字 字中";
    hx::jump_words(unicode, 0, unicode.len, 4, 12, words);
    assert(words.len == 3 && words[1] == hx::range(3, 0));
    assert(unicode[words[0].anchor..words[0].head] == "ff");
    assert(unicode[words[2].anchor..words[2].head] == "字中");
}

fn object_batch_tests() {
    let texts: const u8[:][9] = [
        "(🇨🇦🇫🇷🇫🇷🇦) [؀🇨🇦🇨🇦🇦́]",
        "", "(((((((((((((((((((((x)))))))))))))))))))))",
        "））（（界） a⌚«a»][{{\r\n]}}(((a\nπb\n",
        "abc (x ([] {{}}) y)\n('a') [é|👨🏽‍🚒b👩🏿‍🎤] {<foo>«xx»}",
        "(((a「b ‘你’ c “x（y）”⌚」 «π» ⌚)))",
        "(]))} {([{((x ((((((())]]}}))()_\"_\"_\"_ヽ",
        "({[<\"'/a\\\\\">]})() [x] [a] \n( )\r\n { }",
        ")(\na [b]] ‘「）’」 (}})))",
    ];
    var original: hx::Range[>..] = [];
    var batch: hx::Range[>..] = [];
    for text in texts {
        for width in [1, 2, 7] {
            original.clear();
            var at = 0;
            while at < text.len {
                var next = at;
                for _ in width { next = hx::next_grapheme(text, next); }
                original.push(if at%2 == 0 { hx::range(at, next) } else { hx::range(next, at) });
                at = next;
            }
            original.push(hx::point(text.len));
            for around in [false, true] {
                batch.clear();
                batch.append(original);
                hx::match_brackets_plaintext(text, batch, around);
                for r, i in original {
                    let pos = hx::find_matching_bracket_plaintext(text, hx::cursor(text, r));
                    let expected = if pos < 0 { r } else { hx::put_cursor(text, r, pos, around) };
                    assert(batch[i] == expected);
                }
                for n in [1, 2, 3, 7, 10000] {
                    for ch in ['(', ']', '{', '>', '|', '"', 0x300c, 0x201c, 0xff09, 0xab, 0x231a, -1] {
                        batch.clear();
                        batch.append(original);
                        hx::textobject_pairs(text, batch, ch, around, n);
                        for r, i in original {
                            assert(batch[i] == hx::textobject_pair(text, r, ch, around, n));
                        }
                    }
                }
            }
        }
    }

    // The scan cap counts Unicode scalars, including both delimiters
    // inside the longer pair. Only the inner pair is in range.
    var long: u8[>..] = [];
    long.append("((");
    for _ in 9999 { long.append("π"); }
    let right = long.len;
    long.append("))");
    var cursors = [hx::point(0), hx::point(1), hx::point(right), hx::point(right+1)];
    hx::match_brackets_plaintext(long, cursors, false);
    assert(cursors == [hx::point(0), hx::point(right), hx::point(1), hx::point(right+1)]);

    // find_nth_closest_pairs_plain increments a saturating byte-zero
    // start, so both sides can refer to the same delimiter.
    assert(hx::textobject_pair(")(a", hx::range(0, 1), -1, false, 1) == hx::range(1, 2));
    assert(hx::textobject_pair(")(a", hx::range(0, 1), -1, true, 1) == hx::range(2, 1));
    var positions: i64[>..] = [];
    let invalid = [hx::range(0, 1)];
    assert(hx::surround_positions(")(a", invalid, -1, 1, positions, false) ==
           "Cursors overlap for a single surround pair range");
    assert(positions.len == 0);
}

fn surround_position_tests() {
    var positions: i64[>..] = [];
    var ranges: hx::Range[>..] = [];
    ranges.push(hx::range(0, 1));
    assert(hx::surround_positions("x", ranges, '(', 1, positions, false) == "Surround pair not found around all cursors");
    assert(hx::surround_positions("\"x\"", ranges, '"', 1, positions, false) == "Cursor on ambiguous surround pair");
    ranges[0] = hx::range(2, 3);
    assert(hx::surround_positions("(x)", ranges, '(', 1, positions, false) == "Cursor range exceeds text length");
    ranges[0] = hx::range(1, 2);
    ranges.push(hx::range(3, 2));
    assert(hx::surround_positions("(ab)", ranges, '(', 1, positions, false) == "Cursors overlap for a single surround pair range");
    assert(positions.len == 0);
    ranges[1] = hx::range(4, 3);
    assert(hx::surround_positions("(a(b)c)", ranges, '(', 1, positions, false).len == 0);
    assert(positions.len == 4 && positions[0] == 0 && positions[1] == 6 &&
           positions[2] == 2 && positions[3] == 4);
}

fn containment_tests() {
    var outer: hx::Range[>..] = [];
    var inner: hx::Range[>..] = [];
    outer.push(hx::range(0, 63));
    inner.push(hx::point(63));
    assert(!hx::contains_selection(outer, inner));
    outer.push(hx::point(63));
    assert(hx::contains_selection(outer, inner));
    inner.clear();
    inner.push(hx::range(9, 5));
    inner.push(hx::range(20, 63));
    assert(hx::contains_selection(outer, inner));
    inner.push(hx::range(63, 64));
    assert(!hx::contains_selection(outer, inner));
}
