// Runs scripts against the Tree-sitter port. tests/tree_sitter_core.py
// compares the output with that of the C library for the same scripts. Each
// tree becomes two hashes: one of the subtrees as they are stored and one
// of what the cursor and node functions tell about them. The first argument
// is a .tsg file or the directory of a generated parser.c.
//
//   open FILE              read a source and forget the tree
//   ranges START END ...   include only these bytes in the next parse
//   parse                  parse from scratch
//   edit START LEN HEX     replace bytes in the source and adjust the tree
//   reparse                parse again with the help of the tree
//   probe SEED COUNT       call random node and cursor functions
//   cancel                 parse with a deadline that has passed
//   machine                from now on, run the scanner's own code even if there
//                          is a port of it
//   bench COUNT            time parses from scratch
//   ebench COUNT           time parses after typing a character
//   list COUNT             edit a long JSON list at random; each time the tree
//                          has to be that of a parse from scratch, made from a
//                          few new nodes
//   damage FIRST LAST      change tables of the grammar and parse with those
//                          that are still valid; each number is one change
//   arenas                 print the size of the storage for trees
//   verbose                print what is hashed
import std;
import os;
import tree_sitter.language;
import tree_sitter.opcodes;
import tree_sitter.scanners.ports;
import tree_sitter.cc.grammar;
import tree_sitter.parser;
import tree_sitter.tree;
import tree_sitter.node;
import tree_sitter.cursor;

const BASIS: u64 = 0xcbf29ce484222325;

var forest = sitter::Forest {};
var lang = language::Language {};
var digest: u64 = BASIS;
var verbose = false;
var edited = false;     // whether the tree comes from an old one
var seed: u32 = 0;

// Text and numbers for a line of output.
fn say(text: const u8[:]) { write_stdout(text); }
fn say(x: i64) {
    var out: u8[>..] = [' '];
    format_int(out, x);
    write_stdout(out);
}

fn w(x: i64) {
    digest = (digest ^ (x & 0xffffffff) as u64)*0x100000001b3;
    if verbose { say(x & 0xffffffff); }
}
fn wb(x: bool) { w(if x { 1 } else { 0 }); }
fn line() { if verbose { print(""); } }

// ---- dumps ---------------------------------------------------------------

// What depends on the state in which the parser read a token or began a node.
// After an edit, C reads some tokens in each repeated item again in another
// state. The port does so only near the edit.
fn history_fact(x: i64) { if !edited { w(x); } }

// The parts of a repetition are in a tree of hidden nodes. After an edit its
// shape does not matter either, so print them as if they had one parent.
fn is_part(t: u64, child: u64) -> bool {
    sitter::subtree_child_count(forest, child) > 0 && !sitter::has(forest, t, sitter::VISIBLE) &&
        sitter::subtree_symbol(forest, t) == sitter::subtree_symbol(forest, child)
}

recursive fn count_parts(t: u64) -> i64 {
    var count = 0;
    for child in sitter::subtree_children(forest, t) { count += if is_part(t, child) { count_parts(child) } else { 1 }; }
    count
}

recursive fn raw_parts(t: u64, depth: i64) {
    for child in sitter::subtree_children(forest, t) {
        if is_part(t, child) { raw_parts(child, depth); } else { raw(child, depth); }
    }
}

const HISTORY_FLAGS = sitter::FRAGILE_LEFT|sitter::FRAGILE_RIGHT|sitter::EXTERNAL_STATE_CHANGE|
                      sitter::DEPENDS_ON_COLUMN;

recursive fn raw(t: u64, depth: i64) {
    let f .= forest;
    let count = sitter::subtree_child_count(f, t);
    w(depth);
    wb(sitter::is_inline(t));
    w(sitter::subtree_symbol(f, t));
    let ignored = if edited { HISTORY_FLAGS } else { 0 };
    w(sitter::subtree_flags(f, t) & ~(sitter::INLINE|sitter::WHOLE|ignored));
    history_fact(sitter::subtree_parse_state(f, t));
    let padding = sitter::subtree_padding(f, t);
    let size = sitter::subtree_size(f, t);
    w(padding.bytes); w(padding.row); w(padding.column);
    w(size.bytes); w(size.row); w(size.column);
    history_fact(sitter::subtree_lookahead_bytes(f, t));
    w(sitter::subtree_error_cost(f, t));
    w(if edited && count > 0 { count_parts(t) } else { count });
    if count > 0 {
        let n .= f.nodes[t >> 1];
        w(n.visible_child_count); w(n.named_child_count); w(n.visible_descendant_count);
        w(n.dynamic_precedence); w(if edited { 0 } else { n.repeat_depth }); w(n.production_id);
        w(n.first_leaf_symbol); history_fact(n.first_leaf_state);
    } else if sitter::has(f, t, sitter::EXTERNAL_TOKENS) { scanner_state(sitter::scanner_state_bytes(f, t)); }
    line();
    if edited && count > 0 { raw_parts(t, depth+1); return; }
    for i in count { raw(sitter::subtree_child(f, t, i), depth+1); }
}

fn scanner_state(bytes: const u8[:]) {
    var state = BASIS;
    for b in bytes { state = (state ^ b)*0x100000001b3; }
    w(bytes.len);
    w((state & 0xffffffff) as i64);
}

fn node(n: sitter::Node) {
    let f .= forest;
    if sitter::is_null(n) { w(0xdead); line(); return; }
    if verbose { say("  "); say(sitter::node_type(f, lang, n)); }
    let end = sitter::node_end_position(f, n);
    w(sitter::node_symbol(f, lang, n));
    w(sitter::node_start(n)); w(sitter::node_end(f, n));
    w(n.position.row); w(n.position.column); w(end.row); w(end.column);
    wb(sitter::node_is_named(f, lang, n)); wb(sitter::node_is_extra(f, n));
    wb(sitter::node_is_missing(f, n)); wb(sitter::node_has_changes(f, n));
    wb(sitter::node_has_error(f, n)); wb(sitter::node_is_error(f, n));
    w(sitter::node_descendant_count(f, n));
    w(sitter::node_child_count(f, n)); w(sitter::node_named_child_count(f, n));
    history_fact(sitter::node_parse_state(f, n));
    line();
}

fn status(c: const sitter::TreeCursor&) {
    var s = sitter::CursorStatus {};
    sitter::cursor_status(forest, lang, c, s);
    w(s.field); wb(s.has_later_siblings);
    // This can miss a sibling, depending on the shape of a repetition.
    if !edited { wb(s.has_later_named_siblings); }
    wb(s.can_have_later_siblings_with_this_field);
    w(s.supertypes.len);
    for symbol in s.supertypes { w(symbol); }
    line();
}

fn walk(root: sitter::Node) {
    let f .= forest;
    var c = sitter::TreeCursor {};
    sitter::cursor_reset(c, root);
    var count = 0;
    loop {
        node(sitter::cursor_node(f, lang, c));
        w(sitter::cursor_field(f, lang, c));
        w(sitter::cursor_depth(f, lang, c));
        w(sitter::cursor_descendant_index(c));
        status(c);
        count += 1;
        if sitter::cursor_first_child(f, lang, c) { continue; }
        while !sitter::cursor_next_sibling(f, lang, c) {
            if !sitter::cursor_parent(f, lang, c) { w(count); return; }
        }
    }
}

fn hex(value: u64) {
    var out: u8[>..] = [' '];
    format_uint(out, value, 16, 16, '0');
    write_stdout(out);
}

fn report(ok: bool, t: const sitter::Tree&) {
    if !ok { print("failed"); return; }
    digest = BASIS;
    raw(sitter::tree_root(forest, t), 0);
    let stored = digest;
    digest = BASIS;
    walk(sitter::root_node(forest, t));
    say("raw"); hex(stored);
    say(" api"); hex(digest); print("");
}

// ---- probes --------------------------------------------------------------

fn random(n: i64) -> i64 {
    seed = seed*1103515245+12345;
    if n == 0 { 0 } else { (seed >> 8) as i64%n }
}

fn random_point(rows: i64) -> sitter::Point {
    let row = random(rows);
    sitter::Point { row: row as! u32, column: random(40) as! u32 }
}

fn children(n: sitter::Node, anonymous: bool) {
    let f .= forest;
    let count = if anonymous { sitter::node_child_count(f, n) } else { sitter::node_named_child_count(f, n) };
    for i in min(count, 6) {
        node(sitter::node_child(f, lang, n, i, anonymous));
        w(sitter::node_field_for_child(f, lang, n, i, anonymous));
    }
    if anonymous { node(sitter::node_child(f, lang, n, count)); }
}

fn point_ranges(root: sitter::Node, rows: i64) {
    let a = random_point(rows);
    let b = sitter::Point { row: a.row, column: a.column+random(5) as! u32 };
    node(sitter::node_descendant_for_point_range(forest, lang, root, a, b));
    node(sitter::node_descendant_for_point_range(forest, lang, root, a, b, false));
}

fn probe_node(op: i64, c: sitter::TreeCursor&, n: sitter::Node, x: i64) {
    let f .= forest;
    match op {
        0 => node(sitter::node_parent(f, lang, n)),
        1 => { node(sitter::node_next_sibling(f, lang, n)); node(sitter::node_prev_sibling(f, lang, n)); },
        2 => { node(sitter::node_next_sibling(f, lang, n, false)); node(sitter::node_prev_sibling(f, lang, n, false)); },
        3 => children(n, true),
        4 => children(n, false),
        5 => { for i in lang.field_count { node(sitter::node_child_by_field_id(f, lang, n, i+1)); } },
        6 => {
            node(sitter::node_first_child_for_byte(f, lang, n, x));
            node(sitter::node_first_child_for_byte(f, lang, n, sitter::node_start(n)+random(10), false));
        },
        _ => { node(sitter::cursor_parent_node(f, lang, c)); status(c); },
    }
}

fn probe_cursor(op: i64, c: sitter::TreeCursor&, root: sitter::Node, x: i64, y: i64, rows: i64) {
    let f .= forest;
    match op {
        8 => {
            node(sitter::node_descendant_for_byte_range(f, lang, root, x, y));
            node(sitter::node_descendant_for_byte_range(f, lang, root, x, y, false));
        },
        9 => point_ranges(root, rows),
        10 => wb(sitter::cursor_parent(f, lang, c)),
        11 => wb(sitter::cursor_first_child(f, lang, c)),
        12 => wb(sitter::cursor_last_child(f, lang, c)),
        13 => wb(sitter::cursor_next_sibling(f, lang, c)),
        14, 15 => wb(sitter::cursor_previous_sibling(f, lang, c)),
        16 => w(sitter::cursor_first_child_for(f, lang, c, x)),
        17 => { let p = random_point(rows); w(sitter::cursor_first_child_for(f, lang, c, 0, p)); },
        18 => {
            var d = sitter::TreeCursor {};
            sitter::cursor_copy(c, d);
            wb(sitter::cursor_next_sibling(f, lang, d));
            node(sitter::cursor_node(f, lang, d));
            sitter::cursor_copy(d, c);
        },
        _ => sitter::cursor_reset(c, sitter::cursor_node(f, lang, c)),
    }
}

// What C finds at a position between two items of a repetition depends on the
// shape of its hidden nodes.
fn finds_position(op: i64) -> bool { op == 6 || op == 8 || op == 9 || op == 16 || op == 17 }

fn probe(root: sitter::Node, count: i64, len: i64) {
    let f .= forest;
    var c = sitter::TreeCursor {};
    sitter::cursor_reset(c, root);
    let total = sitter::node_descendant_count(f, root);
    let rows = sitter::node_end_position(f, root).row as i64+1;
    for _ in count {
        let op = random(20);
        let x = random(len+2);
        let y = x+random(12);
        let z = random(total);
        if edited && finds_position(op) { continue; }
        if verbose { print("op ", op, " ", x, " ", y, " ", z); }
        if op < 8 {
            sitter::cursor_reset(c, root);
            sitter::cursor_descendant(f, lang, c, z);
        }
        let n = sitter::cursor_node(f, lang, c);
        node(n);
        if op < 8 { probe_node(op, c, n, x); } else { probe_cursor(op, c, root, x, y, rows); }
        node(sitter::cursor_node(f, lang, c));
        w(sitter::cursor_field(f, lang, c));
        line();
    }
}

// ---- scripts -------------------------------------------------------------

fn place(text: const u8[:], byte: i64) -> sitter::Length {
    var at = sitter::Length { bytes: byte as! u32, .. };
    for c in text[..byte] { if c == '\n' { at.row += 1; at.column = 0; } else { at.column += 1; } }
    at
}

// The decimal number at `at`, which moves behind it and the next space.
fn number(text: const u8[:], at: i64&) -> i64 {
    var value = 0;
    while at < text.len && text[at] != ' ' { value = value*10+(text[at]-'0'); at += 1; }
    at += 1;
    value
}

fn nibble(c: u8) -> i64 { if c <= '9' { c-'0' } else { c-'a'+10 } }

fn make_edit(text: u8[>..]&, start: i64, removed: i64, fresh: const u8[:]) -> sitter::InputEdit {
    let first = place(text, start);
    let old = place(text, start+removed);
    var next: u8[>..] = [];
    next.append(text[..start]);
    next.append(fresh);
    next.append(text[start+removed..]);
    text.clear();
    text.append(next);
    let new = place(text, start+fresh.len);
    sitter::InputEdit {
        start_byte: first.bytes, old_end_byte: old.bytes, new_end_byte: new.bytes,
        start: sitter::extent(first), old_end: sitter::extent(old), new_end: sitter::extent(new),
    }
}

fn parse(text: const u8[:], ranges: const sitter::Range[:], old: const sitter::Tree?, out: sitter::Tree&,
         deadline: i64 = 0) -> bool {
    // Split the source between two characters, which must not matter.
    var middle = text.len/2;
    while middle < text.len && text[middle] & 0xc0 == 0x80 { middle += 1; }
    var source = sitter::Source { head: text[..middle], tail: text[middle..], deadline_ns: deadline, .. };
    sitter::parse(forest, lang, source, ranges, old, out)
}

fn typing(text: u8[>..]&, count: i64) {
    let middle = text.len/2;
    var old = sitter::Tree {};
    var new = sitter::Tree {};
    parse(text, [], null, old);
    let start = clock_ns();
    for _ in count {
        for removed in 2 {
            let edit = make_edit(text, middle, removed, if removed == 0 { "a" } else { "" });
            sitter::edit_tree(forest, old, edit);
            parse(text, [], old, new);
            sitter::delete_tree(forest, old);
            sitter::copy_tree(forest, new, old);
            sitter::delete_tree(forest, new);
        }
    }
    print("ebench ", (clock_ns()-start)/2000/count, " us");
    sitter::delete_tree(forest, old);
}

fn bench(text: const u8[:], count: i64) {
    var best = 1 << 60;
    for _ in count {
        var t = sitter::Tree {};
        let start = clock_ns();
        parse(text, [], null, t);
        best = min(best, clock_ns()-start);
        sitter::delete_tree(forest, t);
    }
    print("bench ", best/1000, " us ", text.len);
}

fn tree_digest(t: const sitter::Tree&) -> u64 {
    digest = BASIS;
    raw(sitter::tree_root(forest, t), 0);
    walk(sitter::root_node(forest, t));
    digest
}

fn edit_list(count: i64) {
    edited = true;
    var text: u8[>..] = ['['];
    for i in count {
        format_int(text, i);
        text.push(',');
    }
    text.append("null]");
    var tree = sitter::Tree {};
    parse(text, [], null, tree);
    var most = 0;
    for _ in 300 {
        // Put something else in the place of a number, or before another item.
        var start = random(text.len-6);
        while start > 0 && text[start] != ',' { start -= 1; }
        if start == 0 { continue; }
        var end = start+1;
        while text[end] >= '0' && text[end] <= '9' { end += 1; }
        if end == start+1 { end = start; }
        let edit = make_edit(text, start, end-start, ["", ",7", ",[1,{\"a\":2}]", ",\"b\"", ",[],3"][random(5)]);
        sitter::edit_tree(forest, tree, edit);
        var next = sitter::Tree {};
        let live = forest.live;
        parse(text, [], tree, next);
        most = max(most, forest.live-live);
        sitter::delete_tree(forest, tree);
        sitter::copy_tree(forest, next, tree);
        sitter::delete_tree(forest, next);
        parse(text, [], null, next);
        if tree_digest(tree) != tree_digest(next) { print("list differs"); return; }
        sitter::delete_tree(forest, next);
    }
    sitter::delete_tree(forest, tree);
    print("list ", most, " nodes");
}

// A value near a limit, or any other.
fn odd_value(old: u64, limit: i64) -> u64 {
    match random(6) {
        0 => 0, 1 => 0xffffffffffffffff, 2 => (old as! i64+1) as! u64, 3 => (old as! i64-1) as! u64,
        4 => random(limit) as u64, _ => old ^ (1 as u64) << random(64),
    }
}

fn change_cell<T>(table: T[>..]&) {
    if table.len == 0 { return; }
    let at = random(table.len);
    table[at] = odd_value(table[at] as! u64, lang.state_count) as! T;
}

fn change_cell(table: code::Instruction[>..]&) {
    if table.len == 0 { return; }
    let i .= table[random(table.len)];
    match random(7) {
        0 => { i.op = random(256) as u8; },
        1 => { i.size = odd_value(i.size, lang.state_count) as! u8; },
        2 => { i.a = odd_value(i.a, code::WINDOW) as! u16; },
        3 => { i.b = odd_value(i.b, code::WINDOW) as! u16; },
        4 => { i.c = odd_value(i.c, code::WINDOW) as! u16; },
        5 => { i.imm = odd_value(i.imm as! u64, lang.scan_code.len) as! i32; },
        _ => { i.target = odd_value(i.target as! u64, lang.scan_code.len) as! i32; },
    }
}

fn change_count(value: i64&) { value = odd_value(value as! u64, lang.symbol_count) as! i64; }

// Two of three changes are to the content of a table.
fn change_language() {
    let kind = random(6);
    let wanted = random(if kind == 0 { 18 } else { 33 });
    var i = 0;
    if kind == 0 { language::scalars(lang) { value => { if i == wanted { change_count(value); } i += 1; } }; return; }
    language::sections(lang) { table =>
        if i == wanted {
            if kind == 1 && table.len > 0 { let _ = table.pop(); }
            else if kind == 2 && table.len > 0 { let last = table[table.len-1]; table.push(last); }
            else { change_cell(table); }
        }
        i += 1;
    };
}

fn use_language(s: Session&) {
    let limit = 50*1000000;
    var first = sitter::Tree {};
    let parsed = parse(s.text, [], null, first, clock_ns()+limit);
    if parsed {
        var text: u8[>..] = [];
        text.append(s.text);
        sitter::edit_tree(forest, first, make_edit(text, text.len/3, 2, "<("));
        var second = sitter::Tree {};
        if parse(text, [], first, second, clock_ns()+limit) { probe(sitter::root_node(forest, second), 20, text.len); }
        sitter::delete_tree(forest, second);
    }
    sitter::delete_tree(forest, first);
}

fn damage(s: Session&, first: i64, last: i64) {
    var data: u8[>..] = [];
    language::encode(lang, data);
    var valid = 0;
    for change in first..last {
        seed = (change*2654435761) as! u32;
        if verbose { print("change ", change); }
        for _ in 1+random(3) { change_language(); }
        if language::valid(lang) { valid += 1; use_language(s); }
        assert(language::decode(lang, data));
    }
    print("valid ", valid);
}

root struct Session {
    text: u8[>..] = [],
    ranges: sitter::Range[>..] = [],
    fresh: u8[>..] = [],
}

fn run(s: Session&, tree: sitter::Tree&, name: const u8[:], rest: const u8[:]) {
    var at = 0;
    if name == "open" {
        s.text.clear();
        s.ranges.clear();
        sitter::delete_tree(forest, tree);
        if !read_file(rest, s.text) { print("no file ", rest); }
    } else if name == "verbose" { verbose = true; }
    else if name == "ranges" {
        s.ranges.clear();
        while at < rest.len {
            let start = place(s.text, number(rest, at));
            let end = place(s.text, number(rest, at));
            s.ranges.push(sitter::Range { start_byte: start.bytes, end_byte: end.bytes,
                                          start: sitter::extent(start), end: sitter::extent(end) });
        }
        if !sitter::valid_ranges(s.ranges) { print("bad ranges"); }
    } else if name == "parse" {
        sitter::delete_tree(forest, tree);
        edited = false;
        report(parse(s.text, s.ranges, null, tree), tree);
    } else if name == "cancel" {
        var out = sitter::Tree {};
        let live = forest.live;
        print("cancel ", parse(s.text, s.ranges, tree, out, clock_ns()+number(rest, at)), " ", forest.live-live);
        sitter::delete_tree(forest, out);
    } else if name == "edit" {
        let start = number(rest, at);
        let removed = number(rest, at);
        s.fresh.clear();
        while at < rest.len {
            s.fresh.push((nibble(rest[at])*16+nibble(rest[at+1])) as! u8);
            at += 2;
        }
        sitter::edit_tree(forest, tree, make_edit(s.text, start, removed, s.fresh));
    } else if name == "reparse" { reparse(s, tree); }
    else if name == "probe" {
        seed = number(rest, at) as! u32;
        digest = BASIS;
        probe(sitter::root_node(forest, tree), number(rest, at), s.text.len);
        say("probe"); hex(digest); print("");
    } else if name == "damage" {
        let first = number(rest, at);
        damage(s, first, number(rest, at));
    } else if name == "machine" {
        lang.scan_port = ports::MACHINE;
    } else if name == "arenas" {
        let states = forest.scanner_states.len;
        print("arenas ", forest.nodes.len, " ", forest.slots.len, " ", states, " ", forest.scanner_bytes.len);
    } else if name == "bench" { bench(s.text, number(rest, at)); }
    else if name == "list" { edit_list(number(rest, at)); }
    else if name == "ebench" { typing(s.text, number(rest, at)); }
    else { print("unknown ", name); }
}

fn reparse(s: Session&, tree: sitter::Tree&) {
    var next = sitter::Tree {};
    if verbose { print("old"); edited = true; raw(sitter::tree_root(forest, tree), 0); print("new"); }
    let ok = parse(s.text, s.ranges, tree, next);
    if ok {
        sitter::delete_tree(forest, tree);
        sitter::copy_tree(forest, next, tree);
        sitter::delete_tree(forest, next);
    }
    edited = true;
    report(ok, tree);
}

fn main() {
    var file: u8[>..] = [];
    var script: u8[>..] = [];
    arg(1, file);
    var error: u8[>..] = [];
    if !(if ends_with(file, ".tsg") { language::load(lang, file) } else { cc::read_grammar(file, lang, error) }) {
        print("bad grammar ", error);
        exit(1);
    }
    file.clear();
    arg(2, file);
    read_file(file, script);
    var session = Session {};
    var tree = sitter::Tree {};
    for text in split(script, '\n') {
        if text.len == 0 { continue; }
        let name, rest, _ = split_once(text, ' ');
        run(session, tree, name, rest);
    }
    sitter::delete_tree(forest, tree);
    print("live ", forest.live);
}
