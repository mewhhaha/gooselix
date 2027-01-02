import std;
import os;
import core.syntax.tree_sitter;
import core.syntax.transport;
import core.object;
import core.auto_pairs;
import core.comment.dispatch;
import core.transaction;
import core.syntax;
import core.syntax.textobject_cache;
import core.selection;
import core.syntax.layer_map;
import core.syntax.node_range;

// The commands take all selections of a view.
fn expand_selection(text: const u8[:], r: hx::Range, revision: i64 = -1) -> hx::Range {
    var ranges: hx::Range[1] = [r];
    hx::expand_selection(text, ranges, revision);
    ranges[0]
}

fn shrink_selection(text: const u8[:], r: hx::Range, revision: i64 = -1) -> hx::Range {
    var ranges: hx::Range[1] = [r];
    hx::shrink_selection(text, ranges, revision);
    ranges[0]
}

fn select_sibling(text: const u8[:], r: hx::Range, forward: bool, revision: i64 = -1) -> hx::Range {
    var ranges: hx::Range[1] = [r];
    hx::select_sibling(text, ranges, forward, revision);
    ranges[0]
}

fn move_parent_node_end(text: const u8[:], r: hx::Range, forward: bool, extend: bool, revision: i64 = -1) -> hx::Range {
    var ranges: hx::Range[1] = [r];
    hx::move_parent_node_end(text, ranges, forward, extend, revision);
    ranges[0]
}

fn textobject_pair_syntax(text: const u8[:], r: hx::Range, ch: i64, around: bool, count: i64, revision: i64 = -1) -> hx::Range {
    var ranges: hx::Range[1] = [r];
    hx::textobject_pair_syntax(text, ranges, ch, around, count, revision);
    ranges[0]
}

fn textobject_syntax(text: const u8[:], r: hx::Range, ch: i64, around: bool, revision: i64 = -1) -> hx::Range {
    var ranges: hx::Range[1] = [r];
    hx::textobject_syntax(text, ranges, ch, around, revision);
    ranges[0]
}

fn goto_object(text: const u8[:], r: hx::Range, ch: i64, delta: i64, revision: i64 = -1) -> hx::Range {
    var ranges: hx::Range[1] = [r];
    hx::goto_object(text, ranges, ch, delta, revision);
    ranges[0]
}

// An incomplete expression can insert empty identifiers in front of a
// closing delimiter, or leave them inside the preceding expression.
fn add_node(nodes: ts::Node[>..]&, parent: i64, start: i64, end: i64) -> i64 {
    nodes.push(ts::Node { start: start, end: end, parent: parent, named: true, .. });
    nodes.len-1
}

fn empty_nodes() {
    var nodes: ts::Node[>..] = [];
    let root = add_node(nodes, -1, 0, 4);
    let first = add_node(nodes, root, 0, 2);
    let _ = add_node(nodes, first, 2, 2);
    let body = add_node(nodes, root, 2, 4);
    let open = add_node(nodes, body, 2, 3);
    let missing = add_node(nodes, body, 3, 3);
    let id = add_node(nodes, missing, 3, 3);
    let close = add_node(nodes, body, 3, 4);
    nodes[open].named = false;
    nodes[close].named = false;
    for &node in nodes { node.empty_at_point = node.start == node.end; }
    assert(hx::descendant(nodes, 2, 2) == open);
    assert(hx::descendant(nodes, 3, 3) == id);
    assert(hx::descendant(nodes, 3, 4) == close);
    assert(hx::descendant(nodes, 3, 4, true) == body);
    assert(hx::descendant(nodes, 3, 3, false, true) == close);
    assert(hx::descendant(nodes, 3, 3, true) == id);
    assert(hx::descendant(nodes, 4, 4) == root);
    nodes[missing].empty_at_point = false;
    assert(hx::descendant(nodes, 3, 3) == close);
    // A hidden zero-width sibling can stop a point lookup at the
    // enclosing expression. Cursor movement still reaches the token.
    nodes[close].after_empty = true;
    assert(hx::descendant(nodes, 3, 3) == body);
    assert(hx::descendant(nodes, 3, 4) == close);
    assert(hx::descendant(nodes, 3, 3, false, true) == close);
}

// Each incomplete <a> adds two outstanding match states to the HTML
// textobject query. At Tree-house's 256-state limit the outer capture
// disappears, so selecting its contents preserves the original range.
fn textobject_limit() {
    for count in [127, 128] {
        var html: u8[>..] = [];
        html.append("<div>\n");
        for _ in count { html.append("<a>"); }
        html.append("\n</div>\n");
        let here = hx::range(21, 22);
        let picked = textobject_syntax(html, here, 'x', false, 4000+count);
        if count == 127 { assert(picked == hx::range(6, 388)); }
        else { assert(picked == here); }
    }
}

fn main() {
    empty_nodes();
    if arg_count() > 1 { syntax_cases(); return; }
    ts::activate("rust");
    let rust = "/// Increments\nfn inc(x: usize) -> usize { x + 1 }\n/// Decrements\nfn dec(x: usize) -> usize { x - 1 }\n";
    if ts::nodes(rust).len == 0 {
        print("Rust grammar unavailable");
        ts::shutdown();
        return;
    }
    let doc = syntax::language_id("rust");
    let literal = "fn f() { let x = json!({\n   \"a\": 1,\n}); }\n";
    assert(hx::pair_language(literal, hx::range(24, 25), doc, -1, 39) == syntax::language_id("json"));
    assert(hx::pair_language(literal, hx::range(1, 2), doc, -1, 39) == doc);
    assert(hx::pair_language(literal, hx::range(24, 25), doc, -1, 'x') == doc);
    assert(hx::pair_language(literal, hx::range(24, 25), doc, -1, 'x', "xy") == syntax::language_id("json"));
    assert(goto_object(rust, hx::range(0, 1), 'f', 1) == hx::range(15, 50));
    assert(goto_object(rust, hx::range(0, 1), 'f', 2) == hx::range(66, 101));
    assert(goto_object(rust, hx::range(15, 101), 'f', -1) == hx::range(15, 50));
    assert(textobject_syntax(rust, hx::range(43, 44), 'f', true) == hx::range(15, 50));
    assert(textobject_syntax(rust, hx::range(43, 44), 'f', false) == hx::range(41, 50));
    let code = "fn foo() {\n    let result = if true {\n        \"yes\"\n    } else {\n        \"no\"\n    }\n}\n";
    assert(move_parent_node_end(code, hx::range(77, 78), true, false) == hx::range(83, 84));
    assert(move_parent_node_end(code, hx::range(63, 64), false, false) == hx::range(58, 59));
    let list = "let a = [\n    1,\n    2,\n    3,\n    4,\n    5,\n];\n";
    var ranges: hx::Range[>..] = [hx::range(8, 46)];
    var primary = 0;
    hx::select_all_children(list, ranges, primary);
    assert(ranges.len == 5 && ranges[1] == hx::range(21, 22));
    ranges.pop_n(4);
    ranges.push(hx::range(28, 36));
    hx::select_all_siblings(list, ranges, primary);
    assert(ranges.len == 2 && primary == 1 && ranges[0] == hx::range(4, 5) && ranges[1] == hx::range(8, 46));
    let s = "fn foo() -> &'static str { \"(hello world)\" }\n";
    assert(hx::find_matching_bracket_fuzzy(s, 34) == 41);
    assert(hx::find_matching_bracket(s, 41) == 27);
    assert(hx::find_matching_bracket("let f = |x, y| 1;\n", 8) == 13);
    assert(hx::find_matching_bracket("x | y | z", 2) == -1);
    let macro = "\\\nfn foo() {\n    if let Some(_) = None {\n        testing!(\"foo)\");\n    }\n}\n";
    let r = hx::range(61, 60);
    assert(hx::fragment(macro, textobject_pair_syntax(macro, r, -1, false, 1)) == "foo)");
    assert(hx::fragment(macro, textobject_pair_syntax(macro, r, -1, true, 2)) == "(\"foo)\")");
    assert(hx::fragment(macro, textobject_pair_syntax(macro, r, -1, true, 3)) == "{\n        testing!(\"foo)\");\n    }");
    large_document();
    ts::activate("html");
    textobject_limit();
    let html = "<script>let x = 1;</script>\n";
    assert(expand_selection(html, hx::range(13, 12)) == hx::range(17, 12));
    assert(expand_selection(html, hx::range(18, 8)) == hx::range(27, 0));
    assert(shrink_selection(html, hx::range(17, 12)) == hx::range(13, 12));
    assert(select_sibling(html, hx::range(13, 12), true) == hx::range(14, 15));
    assert(select_sibling(html, hx::range(13, 12), false) == hx::range(11, 8));
    let js = "<script>function add(a,b) { return a+b; } function sub() {}</script>";
    let here = hx::range(17, 18);
    let add = textobject_syntax(js, here, 'f', true, 201);
    assert(hx::fragment(js, add) == "function add(a,b) { return a+b; }");
    assert(textobject_syntax(js, here, 'f', true, 201) == add);
    assert(hx::object_cache.indexes.len == 1);
    let island = hx::object_query.window.layer;
    assert(island > 0 && hx::object_query.extents.len > 0);
    let next = goto_object(js, here, 'f', 1, 201);
    assert(hx::fragment(js, next) == "function sub() {}");
    assert(hx::object_query.window.layer == island);
    let host = hx::range(1, 2);
    assert(goto_object(js, host, 'f', 1, 201) == host);
    assert(hx::object_cache.indexes.len == 3 && hx::object_query.window.layer == 0);
    // Identical length and language still require a new revision.
    let edited = "<script>function bar(a,b) { return a+b; } function baz() {}</script>";
    assert(js.len == edited.len);
    let inner_body = textobject_syntax(edited, here, 'f', true, 202);
    assert(hx::fragment(edited, inner_body) == "function bar(a,b) { return a+b; }");
    assert(hx::object_cache.indexes.len == 1);
    var t = hx::Transaction {};
    let id = syntax::language_id("html");
    assert(hx::pair_language(html, hx::range(13, 12), id, -1, '<') == syntax::language_id("javascript"));
    let inner = syntax::language_id("javascript");
    assert(hx::pair_language(html, hx::range(13, 12), id, -1, ' ', "default", false) == id);
    assert(hx::pair_language(html, hx::range(13, 12), id, -1, ' ', "default", true) == inner);
    assert(hx::pair_language(html, hx::range(13, 12), id, -1, ' ', "  ", false) == inner);
    assert(hx::pair_language("<script>()</script>", hx::range(10, 9), id, -1, ' ', "default", false) == id);
    assert(hx::pair_language("<script>();</script>", hx::range(10, 9), id, -1, 32, "default", false) == inner);
    assert(hx::pair_language("<script>(  )</script>", hx::range(11, 10), id, -1, -1, "default", false) == inner);
    assert(hx::pair_language(html, hx::range(18, 8), id, -1, '<') == id);
    assert(hx::pair_language(html, hx::range(13, 12), id, -1, -2) == id);
    var content: u8[>..] = [];
    content.append("<script>\n  var x;\n</script>");
    hx::toggle_comments(content, [hx::range(13, 14)], 0, hx::CommentKind.Any, id, t);
    assert(hx::prepare(t, content.len));
    hx::apply_text(content, t);
    assert(content == "<script>\n  // var x;\n</script>");
    hx::reset(t);
    hx::toggle_comments(content, [hx::range(13, 14)], 0, hx::CommentKind.Any, id, t);
    assert(hx::prepare(t, content.len));
    hx::apply_text(content, t);
    assert(content == "<script>\n  var x;\n</script>");
    content.clear();
    content.append("<script>\n  // one\n  // two\n</script>\n");
    hx::reset(t);
    hx::join_selections(content, [hx::point(12)], id, true, t, 801);
    assert(hx::prepare(t, content.len));
    hx::apply_text(content, t);
    assert(content == "<script>\n  // one two\n</script>\n");
    assert(t.selection.len == 1 && t.selection[0].head == 17);
    ts::shutdown();
    print("native Tree-sitter object tests passed");
}

fn large_document() {
    var text: u8[>..] = [];
    let line = "fn call() { other(value); }\n";
    for _ in 5000 { text.append(line); }
    let base = 3321*line.len;
    let pos = base+find(line, "value");
    let r = hx::range(pos, pos+1);
    let revision = 836;
    let selected = expand_selection(text, r, revision);
    assert(hx::fragment(text, selected) == "value");
    assert(hx::find_matching_bracket_fuzzy(text, pos, revision) == pos+5);
    assert(move_parent_node_end(text, r, true, false, revision) == hx::range(pos+5, pos+6));
    let parens = textobject_pair_syntax(text, r, '(', true, 1, revision);
    assert(hx::fragment(text, parens) == "(value)");
    var ranges: hx::Range[>..] = [hx::range(base, base+line.len-1)];
    var primary = 0;
    hx::select_all_siblings(text, ranges, primary, revision);
    assert(ranges.len == 5000 && ranges[4999].head == text.len-1);
    // Replacing a single byte retains the length but invalidates the branch.
    text[pos] = ' ';
    assert(expand_selection(text, r, revision+1) != selected);
}

fn emit(output: u8[>..]&, r: hx::Range) {
    format(output, r.anchor, ",", r.head, "\t");
}

// Output the same sequence of byte ranges as the optional reference
// adapter in tests/core_reference.py for each selection in the batch.
fn syntax_cases() {
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(input);
    var rev = 1;
    for line in split(input, '\0') {
        if line.len == 0 { continue; }
        let lang, rest, _ = split_once(line, '\t');
        let points, text, _ = split_once(rest, '\t');
        ts::activate(lang);
        rev += 1;
        for pair in split(points, ';') {
            let start, end, _ = split_once(pair, ',');
            let a, _ = parse_int(start);
            let b, _ = parse_int(end);
            let r = hx::range(a, b);
            emit(out, expand_selection(text, r, rev));
            emit(out, shrink_selection(text, r, rev));
            for d in [true, false] { emit(out, select_sibling(text, r, d, rev)); }
            for siblings in [false, true] {
                var ranges: hx::Range[>..] = [r];
                var primary = 0;
                hx::select_children(text, ranges, primary, siblings, rev);
                for rr, i in ranges {
                    if i > 0 { out.push(';'); }
                    format(out, rr.anchor, ",", rr.head);
                }
                out.push('\t');
            }
            for d in [true, false] {
                for extend in [false, true] {
                    emit(out, move_parent_node_end(text, r, d, extend, rev));
                }
            }
            for fuzzy in [false, true] {
                let pos = hx::cursor(text, r);
                format(out, if fuzzy { hx::find_matching_bracket_fuzzy(text, pos, rev) } else { hx::find_matching_bracket(text, pos, rev) }, "\t");
            }
            for ch in [-1, '(', '[', '{', '<', '"', '\'', '|', 96] {
                for n in 1..3 { emit(out, textobject_pair_syntax(text, r, ch, true, n, rev)); }
            }
            for ch in ['f', 't', 'a', 'c', 'T', 'e', 'x'] {
                for around in [false, true] { emit(out, textobject_syntax(text, r, ch, around, rev)); }
                for d in [1, -1] { emit(out, goto_object(text, r, ch, d, rev)); }
            }
            out.push('\n');
        }
    }
    write_stdout(out);
    ts::shutdown();
}
