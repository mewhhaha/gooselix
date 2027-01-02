// One parser, isolated in a child process of the editor. A grammar or a
// source that trips it costs a syntax tree and never the session, and the
// editor can drop a parse that takes too long. The worker owns a grammar,
// the text and incremental tree of one document and its compiled queries.
// Predicates, styles and all other policy stay with the editor.
//
// Wire format: little-endian u32 numbers, and byte strings prefixed by
// their length. A request starts with six numbers: query slot, first and
// last byte, source length, query length, and included range count. Then
// come the source, a pair of offsets per range, and the query.
// - A source length of 0xffffffff keeps the previous tree. An empty query
//   keeps the one in its slot. A complete source starts a new tree.
// - Bit 31 of the source length marks a replacement. Its other bits give
//   the size of the new text, preceded by five numbers: previous length,
//   lengths of the unchanged prefix and suffix, and row and byte column of
//   the start. Only a whole document accepts replacements. The range count
//   then tells how many more parts changed. Three numbers for each of them
//   follow the five: how many bytes the part before it lost and got, and
//   how many unchanged ones are between both.
// - Bit 31 of the range count marks an extract from a larger document. The
//   byte where it starts follows the source. All other offsets, in both
//   directions, count from the start of the extract.
// - Instead of a query, slot 15 has a question about many ranges. Its first
//   numbers are the motion, both brackets and a count, see motions.goose.
// - Bit 31 of the slot asks for an early look at the captures of highlights
//   and local variables in a part of the text, before all of it is parsed.
//   The first byte for the locals, both ends of that part, and the lengths
//   of both queries precede the queries themselves and the one of the slot.
// - Slot zero asks for nodes. Bit 31 of its last byte asks for the branch
//   at the first byte instead. The other bits then limit the siblings on
//   each side, with zero for all.
// Each reply is a status, a byte count and that many bytes of records. Early
// looks come first, if there are any. Their status is EARLY plus the slot.
namespace tsworker;

import std;
import os;
import core.line_ending;
import platform.linux;
import platform.worker;
import tree_sitter.motions;
import tree_sitter.parser;
import tree_sitter.query_analysis;
import tree_sitter.query_cache;
import tree_sitter.query_cursor;
import tree_sitter.query_marks;
import tree_sitter.query_set;

const MAX_SOURCE = 1073741824;
const MAX_REPLY = 33554432;
const MAX_RECORDS = 300000;
const PACKET = 32768;
// Helix's limit. An editor that does not wait for a parse sets a longer one
// before it starts the worker.
var parse_ns: i64 = 500000000;
// By then the pace of a parse tells whether it can succeed.
const PACE_NS = 500000000;
// The editor waits two seconds for a reply.
const QUERY_NS = 2000000000;
// Longer than between the requests of one frame.
const QUIET_MS = 20;
const KEEP_SOURCE = 0xffffffff;
const HIGH = 0x80000000;

const HIGHLIGHTS = 1;
const INJECTIONS = 4;
const LOCALS = 6;
const RAINBOWS = 7;
const MOTION_SLOT = 15;

const OK = 0;
const NO_TREE = 1;
const BAD_QUERY = 2;
const TOO_LARGE = 3;
const EARLY = 256;
// The parser reads this much more before an early look, since what is around
// a word can decide its color.
const EARLY_MARGIN = 8192;

var lang = language::Language {};
var forest = sitter::Forest {};
var tree = sitter::Tree {};
var builder = query::QueryBuilder {};
var queries = query::QuerySet {};
var cursor = query::QueryCursor {};
var walker = sitter::TreeCursor {};
var probe = sitter::TreeCursor {};

// The text as `head` bytes at the start, `tail` bytes at the end and a gap
// between them where the last change ended.
var text: u8[>..] = [];
var head: i64 = 0;
var tail: i64 = 0;
// Where the text starts in the whole document. Error recovery counts the
// bytes before the first token too.
var origin: i64 = 0;
// Whether the tree came from edits, so that its text alone can parse
// differently.
var patched: bool = false;

// ---- requests ------------------------------------------------------------

var channel: i64 = -1;
var inbox: u8[>..] = [];
var taken: i64 = 0;

fn next_packet() -> bool {
    var packet: u8[PACKET] = [0; PACKET];
    loop {
        let n = unix::hx_receive(packet[..], channel);
        if n > 0 {
            inbox.clear();
            inbox.append(packet[..n]);
            taken = 0;
            return true;
        }
        if n == -11 { let _ = unix::hx_poll(channel, -1, 1, -1); }
        else if n != -4 { return false; }
    }
}

// Pass each piece of the next bytes to F. False means that the editor has
// closed the connection.
fn receive<F>(count: i64) -> bool {
    var left = count;
    while left > 0 {
        if taken == inbox.len && !next_packet() { return false; }
        let n = min(left, inbox.len - taken);
        F(inbox[taken..taken + n]);
        taken += n;
        left -= n;
    }
    true
}

fn receive_bytes(out: u8[>..]&, count: i64) -> bool {
    if count > unix::document_limit() - out.len { return false; }
    receive(count) { piece => out.append(piece); }
}

fn receive_numbers(out: i64[:]) -> bool {
    var at = 0;
    out.fill(0);
    receive(out.len * 4) { piece =>
        for byte in piece {
            out[at / 4] |= (byte as i64) << (at % 4 * 8);
            at += 1;
        }
    }
}

// ---- replies -------------------------------------------------------------

var reply: u8[>..] = [];
var full: bool = false;

fn put(bytes: const u8[:]) {
    if full || bytes.len > MAX_REPLY - reply.len { full = true; return; }
    reply.append(bytes);
}

fn number(n: i64) {
    let word: u32[1] = [n as! u32];
    put(bytes_of(word));
}

fn string(s: const u8[:]) {
    number(s.len);
    put(s);
}

fn send_reply(status: i64) -> bool {
    let header: u32[2] = [status as u32, reply.len as u32];
    if !unix::send_packet(channel, bytes_of(header)) { return false; }
    var at = 0;
    while at < reply.len {
        let end = min(at + PACKET, reply.len);
        if !unix::send_packet(channel, reply[at..end]) { return false; }
        at = end;
    }
    true
}

// ---- parsing -------------------------------------------------------------

fn measure(start: sitter::Point, bytes: const u8[:]) -> sitter::Point {
    let rows = hx::count_newlines(bytes, bytes.len);
    if rows == 0 { return sitter::Point { row: start.row, column: start.column + bytes.len as u32 }; }
    sitter::Point { row: start.row + rows as u32, column: (bytes.len - hx::line_start(bytes, bytes.len)) as u32 }
}

// Parse the text again, reusing what an edited tree still has in common
// with it. A parse that takes too long leaves no tree.
fn parse_text(ranges: const sitter::Range[:], early: EarlyLook = EarlyLook {}) {
    let now = clock_ns();
    var source = sitter::Source {
        head: text[..head], tail: text[text.len - tail..], origin: origin,
        deadline_ns: now + parse_ns, start_ns: now,
        hopeless_ns: if tree.root == 0 { now + PACE_NS } else { 0 }, ..
    };
    var result = sitter::Tree {};
    let old: const sitter::Tree? = if tree.root != 0 { &tree } else { null };
    let pause_at = if early.past > 0 { early.past + EARLY_MARGIN } else { MAX_SOURCE };
    let ok = sitter::parse(forest, lang, source, ranges, old, result, pause_at as u32) {
        tree.root = result.root;
        send_early_look(early);
        tree.root = 0;
    };
    sitter::delete_tree(forest, tree);
    if !ok { return; }
    tree.root = result.root;
    tree.ranges.append(result.ranges);
}

// Take a complete source. It can be another document, so nothing of the
// tree is reused, unless the same text was already parsed from scratch.
fn replace_text(count: i64, given: const u8[:], unchanged: bool&) -> bool {
    move_gap(head + tail);
    var old: u8[>..] = [];
    if tree.root != 0 && !patched { old.append(text[..head]); }
    text.clear();
    if given.len > 0 { text.append(given); } else if !receive_bytes(text, count) { return false; }
    head = count;
    tail = 0;
    unchanged = tree.root != 0 && !patched && old[..] == text[..];
    if !unchanged { sitter::delete_tree(forest, tree); }
    patched = false;
    true
}

fn move_gap(at: i64) {
    let gap = text.len - head - tail;
    if at < head { text[at + gap..head + gap].move_from(text[at..head]); }
    else { text[head..at].move_from(text[head + gap..at + gap]); }
    tail += head - at;
    head = at;
}

// Replace bytes of the text at a point, and tell the tree. Return the point
// behind the new ones.
fn replace_part(at: i64, removed: i64, new: const u8[:], start: sitter::Point) -> sitter::Point {
    move_gap(at);
    let old_end = measure(start, text[text.len - tail..text.len - tail + removed]);
    tail -= removed;
    if head + tail + new.len > text.len {
        // Leave room for the next few keys.
        let old = text.len;
        text.resize(head + tail + new.len + 8192, 0);
        text[text.len - tail..].move_from(text[old - tail..old]);
    }
    text[head..head + new.len].copy_from(new);
    head += new.len;
    let new_end = measure(start, new);
    sitter::edit_tree(forest, tree, sitter::InputEdit {
        start_byte: at as u32, old_end_byte: (at + removed) as u32, new_end_byte: head as u32,
        start: start, old_end: old_end, new_end: new_end,
    });
    new_end
}

// Receive the parts that have changed, with this many bytes of new text.
fn replace_parts(count: i64, more: i64) -> bool {
    var change: i64[5] = [0; 5];
    var links: i64[>..] = [];
    var new: u8[>..] = [];
    if more > MAX_RECORDS || !receive_numbers(change[..]) { return false; }
    links.resize(more * 3, 0);
    if !receive_numbers(links[..]) || !receive_bytes(new, count) { return false; }
    let rest = change[2];
    if tree.root == 0 || change[0] != head + tail || change[1] + rest > head + tail ||
       change[3] > change[1] || change[4] > change[1] ||
       head + tail + count > min(MAX_SOURCE, unix::document_limit()) { return false; }
    patched = true;
    var at = change[1];
    var point = sitter::Point { row: change[3] as u32, column: change[4] as u32 };
    var used = 0;
    for i in more {
        let removed = links[i * 3];
        let inserted = links[i * 3 + 1];
        let kept = links[i * 3 + 2];
        if at + removed + kept + rest > head + tail || inserted > count - used { return false; }
        point = replace_part(at, removed, new[used..used + inserted], point);
        used += inserted;
        at = head + kept;
        point = measure(point, text[text.len - tail..text.len - tail + kept]);
    }
    let _ = replace_part(at, head + tail - rest - at, new[used..], point);
    true
}

// Read the ranges that belong to an embedded language, and where its text
// starts. As in tree-house, each range starts at row and column zero.
// Scanners see these columns, and the rows count in error recovery.
fn receive_ranges(given: i64, out: sitter::Range[>..]&) -> bool {
    origin = 0;
    var count = given;
    if count >= HIGH {
        var start: i64[1] = [0];
        if !receive_numbers(start[..]) || start[0] > MAX_SOURCE - head { return false; }
        origin = start[0];
        count -= HIGH;
    }
    if count > MAX_REPLY / 24 { return false; }
    var last = 0;
    for _ in count {
        var pair: i64[2] = [0; 2];
        if !receive_numbers(pair[..]) || pair[0] < last || pair[1] < pair[0] || pair[1] > head { return false; }
        out.push(sitter::Range { start_byte: (origin + pair[0]) as u32, end_byte: (origin + pair[1]) as u32 });
        last = pair[1];
    }
    true
}

// ---- nodes ---------------------------------------------------------------

// A hidden empty production can precede a visible child at the same byte.
// A lookup by position stops there and returns the visible ancestor, while
// the cursor skips it.
fn follows_empty(c: const sitter::TreeCursor&) -> bool {
    var n = c.stack.len - 1;
    while n > 0 {
        let entry .= c.stack[n];
        let parent = c.stack[n - 1].subtree;
        if entry.child_index > 0 {
            let before = sitter::subtree_child(forest, parent, entry.child_index as i64 - 1);
            return sitter::subtree_padding(forest, entry.subtree).bytes == 0 && sitter::subtree_size(forest, before).bytes == 0;
        }
        if sitter::has(forest, parent, sitter::VISIBLE) { break; }
        n -= 1;
    }
    false
}

// A record has start, end, one-based parent, flags, subtree size, type and
// field. The flags stand for: named, has a child at the requested byte, an
// empty node that a lookup finds, a node after an empty hidden one, has children.
fn put_node(root: sitter::Node, node: sitter::Node, parent: i64, field: i64, child_for_byte: bool, follows: bool) {
    let start = sitter::node_start(node);
    let end = sitter::node_end(forest, node);
    var flags = if sitter::node_is_named(forest, lang, node) { 1 } else { 0 };
    if child_for_byte { flags |= 2; }
    if sitter::node_child_count(forest, node) > 0 { flags |= 16; }
    if start == end {
        let point = sitter::node_descendant_for_byte_range(forest, lang, root, start, start);
        if !sitter::is_null(point) && sitter::node_start(point) == start && sitter::node_end(forest, point) == end { flags |= 4; }
    } else if follows { flags |= 8; }
    number(start - origin);
    number(end - origin);
    number(parent);
    number(flags);
    number(sitter::node_descendant_count(forest, node));
    string(sitter::node_type(forest, lang, node));
    string(language::field_name_for_id(lang, field));
}

struct Window { parent: i64, left: i64, tail: bool }

// Walk the ancestors at one byte and list their children in preorder. Skip
// the subtrees of siblings. With a limit, keep the siblings around the byte
// and both ends of a long list.
fn put_branch(at: i64, limit: i64) {
    let root = sitter::root_node(forest, tree);
    let at_end = at == sitter::node_end(forest, root);
    var stack: Window[>..<] = [];
    var index = 0;
    sitter::cursor_reset(walker, root);
    while !full {
        let node = sitter::cursor_node(forest, lang, walker);
        let start = sitter::node_start(node);
        let end = sitter::node_end(forest, node);
        let inside = sitter::node_child_count(forest, node) > 0 && start <= at &&
            (at == start || at < end || (at_end && at == end));
        // Hidden tokens can fill the gap before a visible sibling, so only
        // the search knows which child has the byte.
        var found = false;
        if inside {
            sitter::cursor_reset(probe, node);
            found = sitter::cursor_first_child_for(forest, lang, probe, at) >= 0;
        }
        put_node(root, node, if stack.len > 0 { stack[stack.len - 1].parent } else { 0 },
                 sitter::cursor_field(forest, lang, walker), found, follows_empty(walker));
        index += 1;
        if index > MAX_RECORDS { full = true; return; }
        if inside {
            let parent = index;
            let window, extra = open_window(root, node, at, limit, parent);
            index += extra;
            stack.push(window);
            continue;
        }
        while stack.len > 0 && !next_in_window(stack[stack.len - 1]) { stack.pop(); }
        if stack.len == 0 { return; }
    }
}

// Move into a node, to the first child to list. Return the children to
// list, and the number of records written for those before them.
fn open_window(root: sitter::Node, node: sitter::Node, at: i64, limit: i64, parent: i64) -> Window, i64 {
    let count = sitter::node_child_count(forest, node);
    if limit == 0 || count <= 2 * limit + 3 {
        if !sitter::cursor_first_child(forest, lang, walker) { full = true; }
        return Window { parent: parent, left: count - 1, tail: false }, 0;
    }
    var pivot = sitter::cursor_first_child_for(forest, lang, walker, at);
    if pivot < 0 {
        if !sitter::cursor_last_child(forest, lang, walker) { full = true; }
        pivot = count - 1;
    }
    var first = 0;
    var extra = 0;
    if pivot > limit + 1 {
        put_node(root, sitter::node_child(forest, lang, node, 0), parent,
                 sitter::node_field_for_child(forest, lang, node, 0), false, false);
        extra = 1;
        first = pivot - limit;
    }
    let last = if pivot + limit + 2 < count { pivot + limit } else { count - 1 };
    if first < pivot && !(sitter::cursor_parent(forest, lang, walker) && sitter::cursor_child(forest, lang, walker, first)) {
        full = true;
    }
    return Window { parent: parent, left: last - first, tail: last + 1 < count }, extra;
}

// Move to the next child of a window. False means that the cursor is back
// at the parent.
fn next_in_window(w: Window&) -> bool {
    if w.left > 0 {
        w.left -= 1;
        if !sitter::cursor_next_sibling(forest, lang, walker) { full = true; }
        return true;
    }
    if !sitter::cursor_parent(forest, lang, walker) { full = true; return true; }
    if !w.tail { return false; }
    w.tail = false;
    if !sitter::cursor_last_child(forest, lang, walker) { full = true; }
    true
}

// Enter a node of a restricted list. Start at the last child before the
// range, whose last descendants precede it, and keep one sibling after it.
fn enter_range(node: sitter::Node, first: i64, past: i64) -> bool {
    let start = sitter::node_start(node);
    if start > past { return false; }
    if sitter::node_end(forest, node) < first { return sitter::cursor_last_child(forest, lang, walker); }
    if start >= first { return sitter::cursor_first_child(forest, lang, walker); }
    let found = sitter::cursor_first_child_for(forest, lang, walker, first - 1);
    if found >= 0 {
        return found == 0 || (sitter::cursor_parent(forest, lang, walker) && sitter::cursor_child(forest, lang, walker, found - 1));
    }
    if !sitter::cursor_last_child(forest, lang, walker) { return false; }
    if sitter::node_end(forest, sitter::cursor_node(forest, lang, walker)) < first { return true; }
    // A hidden subtree can end with an invisible terminator. A search that
    // lands there fails although later siblings exist. Look further back
    // for a visible predecessor.
    let _ = sitter::cursor_parent(forest, lang, walker);
    var step = 2;
    while step < first - start {
        if sitter::cursor_first_child_for(forest, lang, walker, first - step) >= 0 { return true; }
        step *= 2;
    }
    sitter::cursor_first_child(forest, lang, walker)
}

fn put_nodes(first: i64, past: i64) {
    let root = sitter::root_node(forest, tree);
    var parents: i64[>..<] = [];
    var index = 0;
    sitter::cursor_reset(walker, root);
    loop {
        let node = sitter::cursor_node(forest, lang, walker);
        put_node(root, node, if parents.len > 0 { parents[parents.len - 1] } else { 0 },
                 sitter::cursor_field(forest, lang, walker), false, follows_empty(walker));
        if full { return; }
        index += 1;
        if enter_range(node, first, past) { parents.push(index); continue; }
        while sitter::node_start(sitter::cursor_node(forest, lang, walker)) > past ||
              !sitter::cursor_next_sibling(forest, lang, walker) {
            if !sitter::cursor_parent(forest, lang, walker) { return; }
            parents.pop();
        }
    }
}

// ---- captures ------------------------------------------------------------

fn put_metadata(q: const query::Query&) {
    number(q.capture_names.len);
    for i in q.capture_names.len { string(query::capture_name(q, i)); }
    number(q.patterns.len);
    for i in q.patterns.len {
        let steps = query::predicates_for(q, i);
        number(steps.len);
        for step in steps {
            number(step.kind);
            if step.kind == query::PREDICATE_STRING { string(query::string_value(q, step.value)); }
            else if step.kind == query::PREDICATE_CAPTURE { number(step.value); }
        }
    }
}

fn text_equals(start: i64, end: i64, value: const u8[:]) -> bool {
    if value.len != end - start { return false; }
    if start < 0 || end > head + tail { return false; }
    let split = clamp(head - start, 0, value.len);
    let gap = text.len - tail - head;
    text[start..start + split] == value[..split] && text[start + split + gap..end + gap] == value[split..]
}

fn literal_matches(q: const query::Query&, node: sitter::Node, values: const query::PredicateStep[:]) -> bool {
    let start = sitter::node_start(node) - origin;
    let end = sitter::node_end(forest, node) - origin;
    for value in values {
        if text_equals(start, end, query::string_value(q, value.value)) { return true; }
    }
    false
}

// The cursor can keep a match alive after it returned the first operand. A
// literal that is known to be wrong must release its slot before the next
// capture, or a later match is lost at the cursor's limit. The editor
// evaluates all other predicates.
fn literal_rejected(q: const query::Query&, match_: const query::Match&, captures: const query::Capture[:]) -> bool {
    let steps = query::predicates_for(q, match_.pattern);
    if steps.len < 4 || steps[0].kind != query::PREDICATE_STRING || steps[1].kind != query::PREDICATE_CAPTURE { return false; }
    let name = query::string_value(q, steps[0].value);
    let any = name == "any-of?";
    if name != "eq?" && !any { return false; }
    var end = 2;
    while end < steps.len && steps[end].kind == query::PREDICATE_STRING { end += 1; }
    if end == 2 || end == steps.len || steps[end].kind != query::PREDICATE_DONE { return false; }
    for &capture in captures {
        if capture.index != steps[1].value { continue; }
        if literal_matches(q, capture.node, steps[2..end]) == any { return !any; }
    }
    any
}

struct Group { id: i64 = 0, count: i64 = 0 }
var groups: Group[>..] = [];

// Whether a query is read capture by capture, in the order of the text.
fn by_capture(slot: i64) -> bool { slot == HIGHLIGHTS || slot == RAINBOWS }

// Write each match, or each capture in the order of the text. A match with
// predicates needs its operands every time. Refer back to them unless the
// match has grown.
fn put_captures(slot: i64, first: i64, past: i64) {
    let q = query::stored(queries, slot);
    put_metadata(q);
    start_query(first, past);
    groups.clear();
    var match_ = query::Match {};
    var group = 0;
    while !full && (if by_capture(slot) { query::next_capture(cursor, q, forest, lang, match_) }
                    else { query::next_match(cursor, q, forest, lang, match_) }) {
        let captures = query::captured(cursor, match_.list);
        if !by_capture(slot) {
            put_group(match_.pattern, captures, 0, slot);
            group += 1;
            continue;
        }
        if literal_rejected(q, match_, captures) { query::remove_match(cursor, match_.id); continue; }
        if captures.len == 1 || query::predicates_for(q, match_.pattern).len == 0 {
            put_group(match_.pattern, captures[match_.selected..match_.selected + 1], 0, slot);
            group += 1;
            continue;
        }
        if match_.id >= MAX_RECORDS { full = true; return; }
        while groups.len <= match_.id { groups.push(Group {}); }
        let known .= groups[match_.id];
        if known.count == captures.len {
            number(HIGH | known.id);
            number(match_.selected << 16);
            continue;
        }
        known = Group { id: group, count: captures.len };
        put_group(match_.pattern, captures, match_.selected, slot);
        group += 1;
    }
}

fn start_query(first: i64, past: i64) {
    cursor.match_limit = 256;
    cursor.deadline = clock_ns() + QUERY_NS;
    cursor.windows.clear();
    cursor.searched.clear();
    let _ = query::set_byte_range(cursor.included, first, past);
    query::begin(cursor, sitter::root_node(forest, tree));
}

fn put_group(pattern: i64, given: const query::Capture[:], selected: i64, slot: i64) {
    // Both fields have 16 bits, like the original's capture count.
    let captures = given[..min(given.len, 65535)];
    number(pattern);
    number(captures.len | selected << 16);
    for &capture in captures { put_capture(capture, slot); }
}

fn put_capture(capture: const query::Capture&, slot: i64) {
    let node = capture.node;
    number(capture.index);
    number(node.position.bytes - origin);
    number(sitter::node_end(forest, node) - origin);
    string(sitter::node_type(forest, lang, node));
    number(sitter::node_descendant_count(forest, node));
    if slot == RAINBOWS {
        let parent = sitter::node_parent(forest, lang, node);
        let missing = sitter::is_null(parent);
        number(if missing { 0 } else { sitter::node_start(parent) - origin });
        number(if missing { 0 } else { sitter::node_descendant_count(forest, parent) });
    }
    if slot == INJECTIONS { put_children(node); }
}

fn put_children(node: sitter::Node) {
    number(sitter::node_child_count(forest, node));
    sitter::cursor_reset(walker, node);
    var more = sitter::cursor_first_child(forest, lang, walker);
    while more && !full {
        let child = sitter::cursor_node(forest, lang, walker);
        number(sitter::node_start(child) - origin);
        number(sitter::node_end(forest, child) - origin);
        number(if sitter::node_is_named(forest, lang, child) { 1 } else { 0 });
        more = sitter::cursor_next_sibling(forest, lang, walker);
    }
}

// ---- injections ----------------------------------------------------------

// What the settings of a pattern say about its content.
struct Content { combined: bool = false, nested: bool = false }
var contents: Content[>..] = [];
var combining: query::Roots = query::Roots {};
// What is searched now, what has been by then, and what it calls for. The
// first two are sorted and disjoint.
var parts: sitter::Range[>..] = [];
var covered: sitter::Range[>..] = [];
var wanted: sitter::Range[>..] = [];

fn read_contents(q: const query::Query&) {
    contents.clear();
    var only: bool[>..] = [];
    for pattern in q.patterns.len {
        var content = Content {};
        for step in query::predicates_for(q, pattern) {
            if step.kind != query::PREDICATE_STRING { continue; }
            let key = query::string_value(q, step.value);
            if key == "injection.combined" { content.combined = true; }
            if key == "injection.include-children" || key == "injection.include-unnamed-children" { content.nested = true; }
        }
        contents.push(content);
        only.push(content.combined);
    }
    query::find_roots(combining, q, lang, only);
}

// Whether the text that has been searched includes a range.
fn is_covered(range: sitter::Range) -> bool {
    let at = lower_bound(covered) { it.end_byte < range.end_byte };
    at < covered.len && covered[at].start_byte <= range.start_byte
}

fn merge_ranges(ranges: sitter::Range[>..]&) {
    if ranges.len == 0 { return; }
    sort(ranges) { a, b => a.start_byte < b.start_byte };
    var last = 0;
    for range in ranges[1..] {
        if range.start_byte <= ranges[last].end_byte { ranges[last].end_byte = max(ranges[last].end_byte, range.end_byte); }
        else { last += 1; ranges[last] = range; }
    }
    ranges.pop_n(ranges.len - last - 1);
}

fn want(node: sitter::Node) {
    var part = query::whole();
    if query::set_byte_range(part, sitter::node_start(node), sitter::node_end(forest, node)) && !is_covered(part) { wanted.push(part); }
}

// Write the injections in a part of the text. Others that take part in the
// same decisions belong to it: everything that a pattern with
// injection.combined captures, and what overlaps with content that includes
// its children, where a later pattern can win.
fn put_injections(first: i64, past: i64) {
    let q = query::stored(queries, INJECTIONS);
    put_metadata(q);
    if contents.len == 0 { read_contents(q); }
    covered.clear();
    parts.clear();
    parts.push(query::whole());
    let _ = query::set_byte_range(parts[0], first, past);
    var combined = false;
    var count = 0;
    var enough = 0;
    while parts.len > 0 {
        let wide = put_parts(q, count);
        if cursor.timed_out { return; }
        if full {
            if enough == 0 { return; }
            // Without the others it can still fit.
            full = false;
            reply.resize(enough, 0);
            return;
        }
        if enough == 0 { enough = reply.len; }
        if wide && !combined { combined = true; find_combined(q); }
        parts.clear();
        parts.append(wanted);
        merge_ranges(parts);
    }
}

// Write the matches that start in the parts, and find what nested content
// calls for. Return whether any of it is combined.
fn put_parts(q: const query::Query&, count: i64&) -> bool {
    start_query(parts[0].start_byte, parts[parts.len - 1].end_byte);
    cursor.windows.append(parts);
    cursor.searched.append(covered);
    covered.append(parts);
    merge_ranges(covered);
    wanted.clear();
    var wide = false;
    var match_ = query::Match {};
    while !full && query::next_match(cursor, q, forest, lang, match_) {
        let captures = query::captured(cursor, match_.list);
        put_group(match_.pattern, captures, 0, INJECTIONS);
        count += captures.len;
        if count > MAX_RECORDS { full = true; }
        let content = contents[match_.pattern];
        wide = wide || content.combined;
        if !content.nested { continue; }
        for &capture in captures { if is_content(q, capture) { want(capture.node); } }
    }
    wide
}

fn is_content(q: const query::Query&, capture: const query::Capture&) -> bool {
    query::capture_name(q, capture.index) == "injection.content"
}

fn find_combined(q: const query::Query&) {
    let fertile = query::mark_fertile(forest, lang, combining, sitter::tree_root(forest, tree));
    start_query(0, 0);
    cursor.fertile = fertile;
    for content in contents { cursor.only.push(content.combined); }
    var match_ = query::Match {};
    while query::next_match(cursor, q, forest, lang, match_) {
        for &capture in query::captured(cursor, match_.list) { if is_content(q, capture) { want(capture.node); } }
    }
}

// ---- early looks ---------------------------------------------------------

struct EarlyLook { from: i64 = 0, first: i64 = 0, past: i64 = 0 }

// Take a request for an early look and prepare its queries. One that fails
// will fail again when the editor asks for all of it.
fn receive_early_look(early: EarlyLook&) -> bool {
    var numbers: i64[5] = [0; 5];
    if !receive_numbers(numbers[..]) { return false; }
    early = EarlyLook { from: numbers[0], first: numbers[1], past: numbers[2] };
    if early.from > early.first || early.first > early.past || early.past > head { return false; }
    for slot, i in [HIGHLIGHTS, LOCALS] {
        if numbers[3 + i] == 0 { continue; }
        let _, open = receive_query(slot, numbers[3 + i]);
        if !open { return false; }
        save_query();
    }
    reply.clear();
    true
}

fn send_early_look(early: EarlyLook) {
    // The editor draws once it has the highlights.
    for slot in [LOCALS, HIGHLIGHTS] {
        if !queries.present[slot] { continue; }
        reply.clear();
        put_captures(slot, if slot == LOCALS { early.from } else { early.first }, early.past);
        if !full && !cursor.timed_out { let _ = send_reply(EARLY + slot); }
        full = false;
        cursor.timed_out = false;
    }
    reply.clear();
}

// ---- main loop -----------------------------------------------------------

// Where the grammar came from, if its compiled queries should be kept.
var grammar_file: u8[>..] = [];
// The query in the builder that is not in the cache yet.
var unsaved = query::CacheKey {};

fn receive_query(slot: i64, size: i64) -> i64, bool {
    if size > MAX_REPLY { return 0, false; }
    var source: u8[>..] = [];
    if !receive_bytes(source, size) { return 0, false; }
    // Queries that only inherit others differ in the empty lines before them.
    var blank = 0;
    while blank < source.len && source[blank] == '\n' { blank += 1; }
    let text = source[blank..];
    let key = query::cache_key(grammar_file, text);
    if grammar_file.len == 0 || !query::restore(builder, key) {
        let error, offset = query::compile(builder, lang, text);
        if error != 0 {
            queries.present[slot] = false;
            number(error);
            number(offset + blank);
            return BAD_QUERY, true;
        }
        if grammar_file.len > 0 { unsaved = key; }
    }
    let q = query::view(builder);
    query::store(queries, slot, q);
    return OK, true;
}

// Answer one request. False ends the worker, after a malformed request or
// once the editor has gone. A source that is given does not arrive.
fn answer(layered: bool&, given: const u8[:] = "") -> bool {
    var request: i64[6] = [0; 6];
    if !receive_numbers(request[..]) { return false; }
    let slot = request[0] & ~HIGH;
    let first = request[1];
    let past = request[2];
    let size = request[3];
    if slot >= query::SLOTS { return false; }
    reply.clear();
    full = false;
    if size != KEEP_SOURCE && size >= HIGH {
        if layered || !replace_parts(size - HIGH, request[5]) { return false; }
        parse_text([]);
    } else if size != KEEP_SOURCE {
        var ranges: sitter::Range[>..] = [];
        let layers = request[5] != 0;
        if layered || layers { sitter::delete_tree(forest, tree); }
        var unchanged = false;
        if size > MAX_SOURCE || !replace_text(size, given, unchanged) { return false; }
        if (layered || layers) && !receive_ranges(request[5], ranges) { return false; }
        layered = layers;
        var early = EarlyLook {};
        if request[0] >= HIGH && !receive_early_look(early) { return false; }
        if !unchanged { parse_text(ranges, early); }
    }
    var status = OK;
    if slot == MOTION_SLOT {
        if !answer_question(request[4] / 4) { return false; }
    } else if request[4] > 0 {
        let result, open = receive_query(slot, request[4]);
        if !open { return false; }
        status = result;
    }
    if tree.root == 0 { status = NO_TREE; }
    if status == OK {
        if slot == 0 && past >= HIGH { put_branch(first + origin, past - HIGH); }
        else if slot == 0 { put_nodes(first + origin, past + origin); }
        else if slot == MOTION_SLOT {}
        else if !queries.present[slot] { status = BAD_QUERY; }
        else {
            if slot == INJECTIONS { put_injections(first + origin, past + origin); }
            else { put_captures(slot, first + origin, past + origin); }
            if cursor.timed_out { status = NO_TREE; }
        }
    }
    if full { status = TOO_LARGE; }
    if full || cursor.timed_out { reply.clear(); }
    cursor.timed_out = false;
    if !send_reply(status) { return false; }
    save_query();
    true
}

fn save_query() {
    if unsaved.name == 0 { return; }
    query::save(builder, unsaved);
    unsaved = query::CacheKey {};
}

fn serve(fd: i64, source: const u8[:] = "") {
    channel = fd;
    var layered = false;
    var open = answer(layered, source);
    while open {
        prepare_search();
        open = answer(layered);
    }
}

// Mark a new tree for find_combined() while the editor asks for nothing, so
// that the first view with such content does not wait for it.
fn prepare_search() {
    let combined = any(contents) { it.combined };
    if !combined || tree.root == 0 || taken < inbox.len || sitter::has(forest, sitter::tree_root(forest, tree), sitter::SEARCHED) ||
       unix::hx_poll(channel, -1, 1, QUIET_MS) != 0 { return; }
    let _ = query::mark_fertile(forest, lang, combining, sitter::tree_root(forest, tree));
}

// The body of a forked child. It gets the socket to the editor and shares
// nothing else with it. The first request is in its memory already, as the
// numbers, the complete source, and the ranges and query in the usual form.
// Diagnostics of a runtime error must not reach the terminal, and a signal
// can stop it although the editor blocks them.
fn run(fd: i64, grammar: const u8[:], numbers: const u8[:], source: const u8[:], rest: const u8[:]) {
    for i in 3 {
        if i == fd { continue; }
        let _ = unix::hx_close(i);
        let _ = unix::hx_open("/dev/null", 2, 0);
    }
    let _ = unix::hx_signals(0);
    let _ = unix::hx_skip_core_dump();
    if language::load(lang, grammar) {
        let _ = unix::hx_worker_isolate(fd);
        grammar_file.append(grammar);
        inbox.append(numbers);
        inbox.append(rest);
        serve(fd, source);
    }
    unix::hx_writer_exit(0);
    abort("parser did not exit");
}
