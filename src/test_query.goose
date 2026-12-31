// Runs scripts against the port of Tree-sitter's queries. The output of
// tests/tree_sitter_query.c for the same scripts is the reference, see
// tests/tree_sitter_query.py. Tables and results are printed as hashes.
//
//   open FILE                 parse a source
//   query FILE                compile a query and hash its tables
//   disable PATTERN           never start a pattern again
//   hide CAPTURE              drop a capture from the query
//   reset                     forget the limits below
//   bytes START END           limit the matches to a range
//   points ROW COL ROW COL    the same in rows and columns
//   within START END          require all nodes of a match in a range
//   within_points ...         the same in rows and columns
//   limit COUNT               limit the matches in progress
//   depth COUNT               limit the depth of a match's root
//   matches                   hash all matches
//   captures EVERY            hash all captures, but remove the match of
//                             every so manieth one. Zero removes none.
//   verbose                   print what is hashed
import std;
import os;
import tree_sitter.language;
import tree_sitter.cc.grammar;
import tree_sitter.parser;
import tree_sitter.query_analysis;
import tree_sitter.query_cursor;

const BASIS: u64 = 0xcbf29ce484222325;

var lang = language::Language {};
var forest = sitter::Forest {};
var tree = sitter::Tree {};
var builder = query::QueryBuilder {};
var cursor = query::QueryCursor {};
var digest: u64 = BASIS;
var verbose = false;
var is_open = false;                // whether the last query compiled

fn w(x: i64) {
    digest = (digest ^ (x & 0xffffffff) as u64) * 0x100000001b3;
    if verbose { print(x & 0xffffffff); }
}

fn text(s: const u8[:]) {
    w(s.len);
    for byte in s { digest = (digest ^ byte) * 0x100000001b3; }
    if verbose { print(s); }
}

fn report(label: const u8[:], count: i64) {
    var out: u8[>..] = [];
    format(out, label, " ", count, " ");
    format_uint(out, digest, 16, 16, '0');
    out.push('\n');
    write_stdout(out);
    digest = BASIS;
}

// ---- tables --------------------------------------------------------------

fn steps(q: const query::Query&) {
    w(q.wildcard_roots);
    for step in q.steps {
        w(step.symbol); w(step.supertype); w(step.field);
        for capture in step.captures { w(capture); }
        w(step.depth); w(step.alternative); w(step.negated_fields); w(step.flags);
    }
    for entry in q.pattern_map { w(entry.step); w(entry.pattern); w(if entry.rooted { 1 } else { 0 }); }
}

fn tables(q: const query::Query&) {
    steps(q);
    for pattern, i in q.patterns {
        w(pattern.steps.offset); w(pattern.steps.len);
        w(pattern.predicates.offset); w(pattern.predicates.len);
        w(pattern.start_byte); w(pattern.end_byte);
        w(if query::pattern_non_local(q, i) { 1 } else { 0 });
        w(if query::pattern_rooted(q, i) { 1 } else { 0 });
        for capture in q.capture_names.len { w(query::capture_quantifier(q, i, capture)); }
    }
    for step in q.predicates { w(step.kind); w(step.value); }
    for at in q.step_offsets { w(at.byte); w(at.step); w(if query::guaranteed_at(q, at.byte) { 1 } else { 0 }); }
    for field in q.negated_fields { w(field); }
    for symbol in q.rootless_repeats { w(symbol); }
    for i in q.capture_names.len { text(query::capture_name(q, i)); }
    for i in q.strings.len { text(query::string_value(q, i)); }
}

fn compile(file: const u8[:]) {
    var source: u8[>..] = [];
    if !read_file(file, source) { print("no file ", file); return; }
    let error, offset = query::compile(builder, lang, source);
    is_open = error == 0;
    if error != 0 { print("query error ", error, " ", offset); return; }
    let q = query::view(builder);
    tables(q);
    report("query", q.patterns.len);
}

// ---- results -------------------------------------------------------------

fn result(m: const query::Match&) {
    w(m.id);
    w(m.pattern);
    let captures = query::captured(cursor, m.list);
    w(captures.len);
    for capture in captures {
        w(capture.index);
        w(sitter::node_symbol(forest, lang, capture.node));
        w(sitter::node_start(capture.node));
        w(sitter::node_end(forest, capture.node));
    }
}

fn matches() {
    let q = query::view(builder);
    query::begin(cursor, sitter::root_node(forest, tree));
    var m = query::Match {};
    var count = 0;
    while query::next_match(cursor, q, forest, lang, m) { result(m); count += 1; }
    w(if cursor.exceeded_limit { 1 } else { 0 });
    report("matches", count);
}

fn captures(every: i64) {
    let q = query::view(builder);
    query::begin(cursor, sitter::root_node(forest, tree));
    var m = query::Match {};
    var count = 0;
    while query::next_capture(cursor, q, forest, lang, m) {
        result(m);
        w(m.selected);
        count += 1;
        if every > 0 && count % every == 0 { query::remove_match(cursor, m.id); }
    }
    w(if cursor.exceeded_limit { 1 } else { 0 });
    report("captures", count);
}

// ---- scripts -------------------------------------------------------------

fn number(line: const u8[:], index: i64) -> i64 {
    var at = 0;
    for field in split(line, ' ') {
        if at == index { let value, _ = parse_int(field, 10); return value; }
        at += 1;
    }
    0
}

fn point(line: const u8[:], index: i64) -> sitter::Point {
    sitter::Point { row: number(line, index) as! u32, column: number(line, index + 1) as! u32 }
}

fn open(file: const u8[:]) {
    var source: u8[>..] = [];
    if !read_file(file, source) { print("no file ", file); return; }
    sitter::delete_tree(forest, tree);
    var parts = sitter::Source { head: source, tail: "", .. };
    let ranges: sitter::Range[>..] = [];
    sitter::parse(forest, lang, parts, ranges, null, tree);
}

fn reset() {
    cursor.match_limit = 0xffffffff;
    cursor.max_start_depth = 0xffffffff;
    cursor.included = query::whole();
    cursor.containing = query::whole();
}

fn run(name: const u8[:], rest: const u8[:]) {
    if name == "open" { open(rest); }
    else if name == "query" { compile(rest); }
    else if name == "reset" { reset(); }
    else if name == "verbose" { verbose = true; }
    else if !is_open { return; }
    else if name == "disable" { query::disable_pattern(builder, number(rest, 0)); }
    else if name == "hide" { query::disable_capture(builder, rest); }
    else if name == "bytes" { query::set_byte_range(cursor.included, number(rest, 0), number(rest, 1)); }
    else if name == "points" { query::set_point_range(cursor.included, point(rest, 0), point(rest, 2)); }
    else if name == "within" { query::set_byte_range(cursor.containing, number(rest, 0), number(rest, 1)); }
    else if name == "within_points" { query::set_point_range(cursor.containing, point(rest, 0), point(rest, 2)); }
    else if name == "limit" { cursor.match_limit = number(rest, 0); }
    else if name == "depth" { cursor.max_start_depth = number(rest, 0); }
    else if name == "matches" { matches(); }
    else if name == "captures" { captures(number(rest, 0)); }
    else { print("unknown ", name); }
}

fn main() {
    let words = args();
    var script: u8[>..] = [];
    var error: u8[>..] = [];
    if !cc::read_grammar(words[1], lang, error) { print("bad grammar ", error); exit(1); }
    if !read_file(words[2], script) { print("no script"); exit(1); }
    for line in split(script, '\n') {
        if line.len == 0 { continue; }
        let name, rest, _ = split_once(line, ' ');
        run(name, rest);
    }
}
