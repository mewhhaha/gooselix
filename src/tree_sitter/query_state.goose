// The state of the query cursor of tree-sitter/lib/src/query.c, and its
// CaptureListPool. Every match in progress has a list of captures. The
// number of lists bounds the matches, and lists are used again.
namespace query;

import std;
import tree_sitter.cursor;

const NO_LIST = -1;

struct Capture { node: sitter::Node, index: i64 }

// Blocks of one shared array with room for 4 << class captures.
struct CaptureList { start: i64 = 0, len: i64 = 0, class: i64 = -1 }

const NO_ID = 0xffffffff;

// Small, since adding and removing states moves all later ones.
struct QueryState {
    id: u32 = NO_ID,
    list: i32 = NO_LIST,
    // Order of discovery among finished states.
    order: u32 = 0,
    start_depth: u16,
    step: u16,
    pattern: u16,
    consumed: u32 = 0,
    // The next step must match the very next sibling.
    seeking_immediate: bool = true,
    // Another state has the same captures at another step, so this one must
    // wait for the longest match.
    has_alternatives: bool = false,
    dead: bool = false,
    needs_parent: bool,
}

fn whole() -> sitter::Range {
    sitter::Range { end_byte: sitter::MAX_BYTE, end: sitter::Point { row: sitter::MAX_BYTE, column: sitter::MAX_BYTE }, .. }
}

root struct QueryCursor {
    tree: sitter::TreeCursor = sitter::TreeCursor {},
    states: QueryState[>..] = [],
    // The first `heap` finished states form a min-heap by the position of
    // their next capture. Only next_capture maintains it.
    finished: QueryState[>..] = [],
    heap: i64 = 0,
    captures: Capture[>..] = [],
    lists: CaptureList[>..] = [],
    unused_lists: i64[>..] = [],
    // First free block of each class. Its first capture links to the next.
    blocks: i64[32] = [-1; 32],
    // At most this many matches in progress can have captures.
    match_limit: i64 = 0xffffffff,
    depth: i64 = 0,
    max_start_depth: i64 = 0xffffffff,
    // Matches must intersect the first range, and all their nodes must lie
    // in the second one.
    included: sitter::Range = whole(),
    // Disjoint parts of the first range to which matches are confined, if any.
    windows: sitter::Range[>..] = [],
    // Parts that an earlier search had as its windows. No match that it could
    // find starts again.
    searched: sitter::Range[>..] = [],
    containing: sitter::Range = whole(),
    next_id: i64 = 0,
    next_order: i64 = 0,
    // Give up at this time on the monotonic clock.
    deadline: i64 = 0x7fffffffffffffff,
    operations: i64 = 0,
    on_visible: bool = true,
    ascending: bool = false,
    halted: bool = false,
    exceeded_limit: bool = false,
    // Look only for some of the patterns. Empty means all.
    only: bool[>..] = [],
    // The flag of subtrees in which a pattern starts, see query_marks.goose,
    // or zero if it is not known.
    fertile: i64 = 0,
    timed_out: bool = false,
}

fn reset_captures(c: QueryCursor&) {
    c.captures.clear();
    c.lists.clear();
    c.unused_lists.clear();
    c.blocks = [-1; 32];
}

fn exhausted(c: const QueryCursor&) -> bool { c.unused_lists.len == 0 && c.lists.len >= c.match_limit }

fn acquire(c: QueryCursor&) -> i64 {
    if c.unused_lists.len > 0 {
        let id = c.unused_lists.pop();
        c.lists[id].len = 0;
        return id;
    }
    if c.lists.len >= c.match_limit { return NO_LIST; }
    c.lists.push(CaptureList {});
    c.lists.len - 1
}

fn release(c: QueryCursor&, id: i64) { if id != NO_LIST { c.unused_lists.push(id); } }

fn captured(c: const QueryCursor&, id: i64) -> const Capture[:] {
    if id == NO_LIST { return c.captures[..0]; }
    let list = c.lists[id];
    c.captures[list.start..list.start + list.len]
}

fn take_block(c: QueryCursor&, class: i64) -> i64 {
    let first = c.blocks[class];
    if first >= 0 { c.blocks[class] = c.captures[first].index; return first; }
    let start = c.captures.len;
    c.captures.resize(start + (4 << class), Capture { node: sitter::Node {}, index: 0 });
    start
}

fn reserve(c: QueryCursor&, id: i64, len: i64) {
    let old = c.lists[id];
    var class = max(old.class, 0);
    while len > 4 << class { class += 1; }
    if class == old.class { return; }
    let start = take_block(c, class);
    c.captures[start..start + old.len].copy_from(c.captures[old.start..old.start + old.len]);
    if old.class >= 0 {
        c.captures[old.start].index = c.blocks[old.class];
        c.blocks[old.class] = old.start;
    }
    c.lists[id] = CaptureList { start: start, len: old.len, class: class };
}

fn capture(c: QueryCursor&, id: i64, item: Capture) {
    reserve(c, id, c.lists[id].len + 1);
    let list .= c.lists[id];
    c.captures[list.start + list.len] = item;
    list.len += 1;
}

fn copy_captures(c: QueryCursor&, id: i64, source: i64) {
    let len = c.lists[source].len;
    reserve(c, id, len);
    let from = c.lists[source].start;
    c.captures[c.lists[id].start..c.lists[id].start + len].copy_from(c.captures[from..from + len]);
    c.lists[id].len = len;
}
