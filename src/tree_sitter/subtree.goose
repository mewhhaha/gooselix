// Port of Tree-sitter's subtree.c and subtree.h, see LICENSE-tree-sitter.
// C allocates every tree by itself. Here a Forest owns all of them in flat
// arrays, so a tree is an index and dropping one costs no allocator call.
//
// A subtree is a u64 handle: zero for none, an inline leaf if bit 0 is set,
// or else twice the index of a HeapSubtree. An inline leaf has C's layout:
//   0..6 flags, 8 symbol, 16 parse state, 32 padding columns,
//   40 padding rows (4 bits), 44 lookahead bytes (4 bits),
//   48 padding bytes, 56 size bytes
namespace sitter;

import std;
import platform.linux;
import tree_sitter.language;
import tree_sitter.length;

const INLINE = 1;
const VISIBLE = 2;
const NAMED = 4;
const EXTRA = 8;
const HAS_CHANGES = 16;
const MISSING = 32;
const KEYWORD = 64;
// The rest exist only in heap subtrees.
const FRAGILE_LEFT = 128;
const FRAGILE_RIGHT = 256;
const EXTERNAL_TOKENS = 512;
const EXTERNAL_STATE_CHANGE = 1024;
const DEPENDS_ON_COLUMN = 2048;
// Set by queries: whether a search for injections knows if one can start in
// this subtree, and if so.
const SEARCHED = 4096;
const FERTILE = 8192;

const NO_STATE = 0xffff;    // TS_TREE_STATE_NONE

const ERROR_STATE = 0;
const COST_PER_RECOVERY: u32 = 500;
const COST_PER_MISSING_TREE: u32 = 110;
const COST_PER_SKIPPED_TREE: u32 = 100;
const COST_PER_SKIPPED_LINE: u32 = 30;
const COST_PER_SKIPPED_CHAR: u32 = 1;

struct HeapSubtree {
    refs: u32 = 1,                  // the next free entry while unused
    padding: Length = Length {},
    size: Length = Length {},
    lookahead_bytes: u32 = 0,
    error_cost: u32 = 0,
    child_count: u32 = 0,
    // First of the children in Forest.slots. An external token has an index
    // into Forest.scanner_states here.
    children: u32 = 0,
    symbol: u16 = 0,
    parse_state: u16 = 0,
    flags: u16 = 0,
    // The remaining fields describe parents.
    repeat_depth: u16 = 0,
    production_id: u16 = 0,
    first_leaf_symbol: u16 = 0,
    first_leaf_state: u16 = 0,
    visible_child_count: u32 = 0,
    named_child_count: u32 = 0,
    visible_descendant_count: u32 = 0,
    dynamic_precedence: i32 = 0,
}

// The serialized state of an external scanner after a token. Consecutive
// tokens usually leave it unchanged and then share one entry.
struct ScannerState { refs: u32 = 1, start: u32 = 0, len: u32 = 0 }

const RUN_CLASSES = 60;
const NODES_AT_ONCE = 64;

struct EditEntry { slot: i64, start: Length, old_end: Length, new_end: Length }

root struct Forest {
    // Entry zero is no node, no run, and the empty scanner state.
    nodes: HeapSubtree[>..] = [HeapSubtree {}],
    slots: u64[>..] = [0],
    scanner_states: ScannerState[>..] = [ScannerState {}],
    scanner_bytes: u8[>..] = [],
    // Heads of the lists of free entries.
    free_node: u32 = 0,
    free_state: u32 = 0,
    free_slots: u32[RUN_CLASSES] = [0; RUN_CLASSES],
    free_bytes: u32[RUN_CLASSES] = [0; RUN_CLASSES],
    live: i64 = 0,                  // nodes and roots in use
    work: u64[>..<] = [],
    edits: EditEntry[>..<] = [],
}

// ---- storage -------------------------------------------------------------

// Free runs are reused only for the same class, so nothing has to be
// merged. Runs of up to 32 elements have a class for each length. Longer
// ones, of which there are few, are rounded up to a power of two.
fn run_class(n: i64) -> i64 { if n <= 32 { n } else { 28+ilog2(n-1) } }
fn run_size(class: i64) -> i64 { if class <= 32 { class } else { 1 << (class-27) } }

// Room for `n` subtrees next to each other. Returns the first slot.
fn take_run(f: Forest&, n: i64) -> i64 {
    f.live += 1;
    let class = run_class(n);
    let at: i64 = f.free_slots[class];
    if at != 0 {
        f.free_slots[class] = f.slots[at] as! u32;
        return at;
    }
    let first = f.slots.len;
    for _ in run_size(class) { f.slots.push(0); }
    first
}

fn store_run(f: Forest&, trees: const u64[:]) -> i64 {
    let first = take_run(f,trees.len);
    f.slots[first..first+trees.len].copy_from(trees);
    first
}

fn free_slots(f: Forest&, at: i64, n: i64) {
    f.live -= 1;
    let class = run_class(n);
    f.slots[at] = f.free_slots[class];
    f.free_slots[class] = at as! u32;
}

fn take_node(f: Forest&) -> i64 {
    f.live += 1;
    if f.free_node == 0 { add_nodes(f); }
    let at: i64 = f.free_node;
    f.free_node = f.nodes[at].refs;
    at
}

// The array must not grow right before it is used: the processor then waits
// for its new length.
fn add_nodes(f: Forest&) {
    let first = f.nodes.len;
    for i in NODES_AT_ONCE { f.nodes.push(HeapSubtree { refs: (first+i+1) as! u32, .. }); }
    f.nodes[f.nodes.len-1].refs = 0;
    f.free_node = first as! u32;
}

fn free_node(f: Forest&, at: i64) {
    f.live -= 1;
    f.nodes[at].refs = f.free_node;
    f.free_node = at as! u32;
}

// Forget everything once no tree is left, so that runs of a size that is no
// longer needed do not pile up.
fn clear_forest(f: Forest&) {
    f.nodes.resize(1,HeapSubtree {});
    f.slots.resize(1,0);
    f.scanner_states.resize(1,ScannerState {});
    f.scanner_bytes.clear();
    f.free_node = 0;
    f.free_state = 0;
    f.free_slots = [0; RUN_CLASSES];
    f.free_bytes = [0; RUN_CLASSES];
}

// Whether the arrays are close to the address space reserved for them. The
// parser gives up then, as it does at a deadline. It creates few subtrees
// between two checks, but one of them may have very many children.
fn forest_full(f: const Forest&) -> bool {
    let limit = unix::document_limit()/4*3;
    f.nodes.len*76 > limit || f.slots.len*8 > limit || f.scanner_bytes.len > limit
}

// ---- external scanner states ----------------------------------------------

fn new_scanner_state(f: Forest&, bytes: const u8[:]) -> i64 {
    var at: i64 = f.free_state;
    if at == 0 {
        at = f.scanner_states.len;
        f.scanner_states.push(ScannerState {});
    } else { f.free_state = f.scanner_states[at].refs; }
    f.scanner_states[at] = ScannerState { refs: 1, start: store_bytes(f,bytes), len: bytes.len as! u32 };
    at
}

// Every run has room for the four bytes that link it when it is free.
fn byte_class(n: i64) -> i64 { ilog2(max(n,4)-1)+1 }

fn store_bytes(f: Forest&, bytes: const u8[:]) -> u32 {
    if bytes.len == 0 { return 0; }
    let class = byte_class(bytes.len);
    var at: i64 = f.free_bytes[class];
    if at != 0 {
        at -= 1;
        f.free_bytes[class] = read_u32(f.scanner_bytes[at..]);
    } else {
        at = f.scanner_bytes.len;
        f.scanner_bytes.append(bytes);
        for _ in bytes.len..1 << class { f.scanner_bytes.push(0); }
        return at as! u32;
    }
    f.scanner_bytes[at..at+bytes.len].copy_from(bytes);
    at as! u32
}

fn read_u32(b: const u8[:]) -> u32 { b[0] | (b[1] as u32) << 8 | (b[2] as u32) << 16 | (b[3] as u32) << 24 }

// The empty state at zero stays and does not count its owners.
fn release_scanner_state(f: Forest&, at: i64) {
    if at == 0 { return; }
    let state .= f.scanner_states[at];
    state.refs -= 1;
    if state.refs > 0 { return; }
    if state.len > 0 {
        let class = byte_class(state.len);
        let next = f.free_bytes[class];
        for i in 4 { f.scanner_bytes[state.start+i] = (next >> (i*8)) as! u8; }
        f.free_bytes[class] = state.start+1;
    }
    state.refs = f.free_state;
    f.free_state = at as! u32;
}

// Index of the state that a token carries, or zero. Entry zero is empty.
fn scanner_state(f: const Forest&, t: u64) -> i64 {
    if t == 0 || is_inline(t) { return 0; }
    let n .= f.nodes[t >> 1];
    if n.child_count > 0 || n.flags & EXTERNAL_TOKENS == 0 { 0 } else { n.children }
}

fn scanner_state_bytes(f: const Forest&, t: u64) -> const u8[:] {
    let state = f.scanner_states[scanner_state(f,t)];
    f.scanner_bytes[state.start..state.start+state.len]
}

fn scanner_state_eq(f: const Forest&, a: u64, b: u64) -> bool {
    scanner_state(f,a) == scanner_state(f,b) || scanner_state_bytes(f,a) == scanner_state_bytes(f,b)
}

// Give a new external token the state that the scanner is in after it.
fn set_scanner_state(f: Forest&, t: u64, bytes: const u8[:]) {
    if bytes.len > 0 { f.nodes[t >> 1].children = new_scanner_state(f,bytes) as! u32; }
}

// The same if the token has not changed the state.
fn share_scanner_state(f: Forest&, t: u64, previous: u64) {
    let at = scanner_state(f,previous);
    if at == 0 { return; }
    f.scanner_states[at].refs += 1;
    f.nodes[t >> 1].children = at as! u32;
}

// ---- accessors -----------------------------------------------------------

inline fn is_inline(t: u64) -> bool { t & 1 != 0 }
inline fn heap(node: i64) -> u64 { (node << 1) as! u64 }

inline fn subtree_flags(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { (t & 127) as i64 } else { f.nodes[t >> 1].flags }
}
inline fn subtree_symbol(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { ((t >> 8) & 255) as i64 } else { f.nodes[t >> 1].symbol }
}
inline fn subtree_parse_state(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { ((t >> 16) & 0xffff) as i64 } else { f.nodes[t >> 1].parse_state }
}
inline fn subtree_lookahead_bytes(f: const Forest&, t: u64) -> u32 {
    if is_inline(t) { ((t >> 44) & 15) as u32 } else { f.nodes[t >> 1].lookahead_bytes }
}
inline fn inline_padding_bytes(t: u64) -> u32 { ((t >> 48) & 255) as u32 }
inline fn inline_padding_row(t: u64) -> u32 { ((t >> 40) & 15) as u32 }
inline fn inline_padding_column(t: u64) -> u32 { ((t >> 32) & 255) as u32 }
inline fn inline_size_bytes(t: u64) -> u32 { (t >> 56) as u32 }
inline fn inline_padding(t: u64) -> Length {
    Length { bytes: inline_padding_bytes(t), row: inline_padding_row(t), column: inline_padding_column(t) }
}
inline fn inline_size(t: u64) -> Length { Length { bytes: inline_size_bytes(t), row: 0, column: inline_size_bytes(t) } }
inline fn subtree_padding(f: const Forest&, t: u64) -> Length {
    if is_inline(t) { inline_padding(t) } else { f.nodes[t >> 1].padding }
}
inline fn subtree_size(f: const Forest&, t: u64) -> Length {
    if is_inline(t) { inline_size(t) } else { f.nodes[t >> 1].size }
}
inline fn subtree_total_size(f: const Forest&, t: u64) -> Length { length_add(subtree_padding(f,t),subtree_size(f,t)) }
inline fn subtree_total_bytes(f: const Forest&, t: u64) -> u32 {
    if is_inline(t) { return ((t >> 48) & 255) as u32+((t >> 56) as u32); }
    let n .= f.nodes[t >> 1];
    n.padding.bytes+n.size.bytes
}

inline fn has(f: const Forest&, t: u64, flag: i64) -> bool { subtree_flags(f,t) & flag != 0 }

inline fn subtree_child_count(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { 0 } else { f.nodes[t >> 1].child_count }
}
// The caller has made sure that this is a heap subtree with children.
inline fn subtree_children(f: const Forest&, t: u64) -> const u64[:] {
    let n .= f.nodes[t >> 1];
    f.slots[n.children..n.children as i64+n.child_count]
}
inline fn subtree_child(f: const Forest&, t: u64, i: i64) -> u64 { f.slots[f.nodes[t >> 1].children+i] }

inline fn subtree_leaf_symbol(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { return subtree_symbol(f,t); }
    let n .= f.nodes[t >> 1];
    if n.child_count == 0 { n.symbol } else { n.first_leaf_symbol }
}
fn subtree_leaf_parse_state(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { return subtree_parse_state(f,t); }
    let n .= f.nodes[t >> 1];
    if n.child_count == 0 { n.parse_state } else { n.first_leaf_state }
}
inline fn subtree_repeat_depth(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { 0 } else { f.nodes[t >> 1].repeat_depth }
}
inline fn subtree_visible_descendant_count(f: const Forest&, t: u64) -> u32 {
    if is_inline(t) { 0 } else { f.nodes[t >> 1].visible_descendant_count }
}
inline fn subtree_visible_child_count(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { 0 } else { f.nodes[t >> 1].visible_child_count }
}
inline fn subtree_error_cost(f: const Forest&, t: u64) -> u32 {
    if has(f,t,MISSING) { return COST_PER_MISSING_TREE+COST_PER_RECOVERY; }
    if is_inline(t) { 0 } else { f.nodes[t >> 1].error_cost }
}
inline fn subtree_dynamic_precedence(f: const Forest&, t: u64) -> i32 {
    if is_inline(t) { 0 } else { f.nodes[t >> 1].dynamic_precedence }
}
inline fn subtree_production_id(f: const Forest&, t: u64) -> i64 {
    if is_inline(t) { 0 } else { f.nodes[t >> 1].production_id }
}
fn is_error(f: const Forest&, t: u64) -> bool { subtree_symbol(f,t) == language::ERROR }
fn is_eof(f: const Forest&, t: u64) -> bool { subtree_symbol(f,t) == language::END }

// The last external token in a tree, or zero.
fn last_external_token(f: const Forest&, t: u64) -> u64 {
    var at = t;
    if !has(f,at,EXTERNAL_TOKENS) { return 0; }
    while subtree_child_count(f,at) > 0 {
        let children = subtree_children(f,at);
        var i = children.len-1;
        while !has(f,children[i],EXTERNAL_TOKENS) { i -= 1; }
        at = children[i];
    }
    at
}

// ---- construction --------------------------------------------------------

fn metadata_flags(lang: const language::Language&, symbol: i64) -> i64 {
    (language::symbol_metadata(lang,symbol) & (language::VISIBLE|language::NAMED)) << 1
}

fn can_inline(padding: const Length&, size: const Length&, lookahead_bytes: u32) -> bool {
    padding.bytes < 255 && padding.row < 16 && padding.column < 255 &&
        size.bytes < 255 && size.row == 0 && size.column < 255 && lookahead_bytes < 16
}

fn inline_measures(padding: const Length&, size: const Length&) -> u64 {
    (padding.column as u64) << 32 | (padding.row as u64) << 40 |
        (padding.bytes as u64) << 48 | (size.bytes as u64) << 56
}

// The caller may pass KEYWORD, MISSING, EXTERNAL_TOKENS and
// DEPENDS_ON_COLUMN as flags.
fn new_leaf(f: Forest&, lang: const language::Language&, symbol: i64, padding: const Length&, size: const Length&,
            lookahead_bytes: u32, parse_state: i64, given: i64) -> u64 {
    var flags = given | metadata_flags(lang,symbol);
    if symbol == language::END { flags |= EXTRA; }
    if symbol <= 255 && given & EXTERNAL_TOKENS == 0 && can_inline(padding,size,lookahead_bytes) {
        return ((flags & 127) | INLINE | symbol << 8 | parse_state << 16) as u64 |
            (lookahead_bytes as u64) << 44 | inline_measures(padding,size);
    }
    let at = take_node(f);
    let n .= f.nodes[at];
    n = HeapSubtree {
        lookahead_bytes: lookahead_bytes,
        symbol: symbol as! u16, parse_state: parse_state as! u16, flags: flags as! u16, ..
    };
    copy_length(n.padding,padding);
    copy_length(n.size,size);
    heap(at)
}

fn new_error(f: Forest&, lang: const language::Language&, padding: const Length&, size: const Length&,
             lookahead_bytes: u32, parse_state: i64) -> u64 {
    new_leaf(f,lang,language::ERROR,padding,size,lookahead_bytes,parse_state,FRAGILE_LEFT|FRAGILE_RIGHT)
}

// Takes over the references that `children` holds.
fn new_node(f: Forest&, lang: const language::Language&, symbol: i64, children: const u64[:],
            production_id: i64) -> u64 {
    let first = if children.len > 0 { store_run(f,children) } else { 0 };
    new_parent(f,lang,symbol,first,children.len,production_id)
}

// The same for children that are in their slots already.
fn new_parent(f: Forest&, lang: const language::Language&, symbol: i64, first: i64, count: i64,
              production_id: i64) -> u64 {
    var flags = metadata_flags(lang,symbol);
    if symbol >= language::ERROR_REPEAT { flags |= FRAGILE_LEFT|FRAGILE_RIGHT; }
    let at = take_node(f);
    f.nodes[at] = HeapSubtree {
        child_count: count as! u32, children: first as! u32,
        symbol: symbol as! u16, flags: flags as! u16, production_id: production_id as! u16, ..
    };
    summarize_children(f,lang,at);
    heap(at)
}

fn set_flag(f: Forest&, t: u64, flag: i64, on: bool) -> u64 {
    if is_inline(t) { return if on { t | (flag as u64) } else { t & ~(flag as u64) }; }
    let flags .= f.nodes[t >> 1].flags;
    flags = (if on { flags | flag } else { flags & ~flag }) as! u16;
    t
}

fn set_symbol(f: Forest&, lang: const language::Language&, t: u64, symbol: i64) -> u64 {
    let flags = metadata_flags(lang,symbol);
    if is_inline(t) {
        return t & ~((0xff00|VISIBLE|NAMED) as u64) | (symbol << 8 | flags) as u64;
    }
    let n .= f.nodes[t >> 1];
    n.symbol = symbol as! u16;
    n.flags = (n.flags & ~(VISIBLE|NAMED) | flags) as! u16;
    t
}

// ---- ownership -----------------------------------------------------------

inline fn retain(f: Forest&, t: u64) { if t != 0 && !is_inline(t) { f.nodes[t >> 1].refs += 1; } }

inline fn release(f: Forest&, t: u64) {
    if t == 0 || is_inline(t) { return; }
    let refs .= f.nodes[t >> 1].refs;
    refs -= 1;
    if refs == 0 { free_tree(f,t); }
}

fn free_tree(f: Forest&, root: u64) {
    var t = root;
    loop {
        let at = (t >> 1) as i64;
        let n .= f.nodes[at];
        let count: i64 = n.child_count;
        if count > 0 {
            for child in f.slots[n.children..n.children+count] {
                if is_inline(child) { continue; }
                let refs .= f.nodes[child >> 1].refs;
                refs -= 1;
                if refs == 0 { f.work.push(child); }
            }
            free_slots(f,n.children,count);
        } else if n.flags & EXTERNAL_TOKENS != 0 { release_scanner_state(f,n.children); }
        free_node(f,at);
        if f.work.len == 0 { break; }
        t = f.work.pop();
    }
}

fn clone(f: Forest&, t: u64) -> u64 {
    var copy = f.nodes[t >> 1];
    copy.refs = 1;
    let count: i64 = copy.child_count;
    if count > 0 {
        let children = subtree_children(f,t);
        for child in children { retain(f,child); }
        copy.children = store_run(f,children) as! u32;
    } else if copy.flags & EXTERNAL_TOKENS != 0 { f.scanner_states[copy.children].refs += 1; }
    let at = take_node(f);
    f.nodes[at] = copy;
    heap(at)
}

// Takes over one reference. A tree with other owners is copied.
fn make_mut(f: Forest&, t: u64) -> u64 {
    if is_inline(t) || f.nodes[t >> 1].refs == 1 { return t; }
    let copy = clone(f,t);
    release(f,t);
    copy
}

// ---- summaries -----------------------------------------------------------

// Derive all that a parent knows about its children. It runs for every
// parent, so it copies no structures.
fn summarize_children(f: Forest&, lang: const language::Language&, at: i64) {
    let n .= f.nodes[at];
    let children = f.slots[n.children..n.children as i64+n.child_count];
    let aliases = language::alias_sequence(lang,n.production_id);
    let in_error = n.symbol >= language::ERROR_REPEAT;
    var padding_bytes: u32 = 0;
    var bytes: u32 = 0;
    // C reads the size of the previous summary for the first child.
    var row = n.size.row;
    var column: u32 = 0;
    var flags: i64 = n.flags & ~(EXTERNAL_TOKENS|EXTERNAL_STATE_CHANGE|DEPENDS_ON_COLUMN|SEARCHED|FERTILE);
    var visible: u32 = 0;
    var named: u32 = 0;
    var descendants: u32 = 0;
    var cost: u32 = 0;
    var precedence: i32 = 0;
    var lookahead_end: u32 = 0;
    var structural = 0;
    for child, i in children {
        var child_flags = 0;
        var child_symbol = 0;
        var before_bytes: u32 = 0;
        var before_row: u32 = 0;
        var before_column: u32 = 0;
        var child_bytes: u32 = 0;
        var child_row: u32 = 0;
        var child_column: u32 = 0;
        var child_lookahead: u32 = 0;
        var child_cost: u32 = 0;
        var grandchildren: u32 = 0;
        var visible_grandchildren: u32 = 0;
        var named_grandchildren: u32 = 0;
        if is_inline(child) {
            child_flags = (child & 127) as i64;
            child_symbol = ((child >> 8) & 255) as i64;
            before_bytes = inline_padding_bytes(child);
            before_row = inline_padding_row(child);
            before_column = inline_padding_column(child);
            child_bytes = inline_size_bytes(child);
            child_column = child_bytes;
            child_lookahead = ((child >> 44) & 15) as u32;
        } else {
            let c .= f.nodes[child >> 1];
            child_flags = c.flags;
            child_symbol = c.symbol;
            before_bytes = c.padding.bytes;
            before_row = c.padding.row;
            before_column = c.padding.column;
            child_bytes = c.size.bytes;
            child_row = c.size.row;
            child_column = c.size.column;
            child_lookahead = c.lookahead_bytes;
            child_cost = c.error_cost;
            grandchildren = c.child_count;
            visible_grandchildren = c.visible_child_count;
            named_grandchildren = c.named_child_count;
            precedence += c.dynamic_precedence;
            descendants += c.visible_descendant_count;
        }
        if child_flags & MISSING != 0 { child_cost = COST_PER_MISSING_TREE+COST_PER_RECOVERY; }
        flags |= child_flags & (EXTERNAL_TOKENS|EXTERNAL_STATE_CHANGE);
        if row == 0 { flags |= child_flags & DEPENDS_ON_COLUMN; }

        if i == 0 {
            padding_bytes = before_bytes;
            set_length(n.padding,before_bytes,before_row,before_column);
            bytes = child_bytes;
            row = child_row;
            column = child_column;
        } else {
            bytes += before_bytes+child_bytes;
            row += before_row+child_row;
            if before_row > 0 { column = 0; }
            column = if child_row > 0 { child_column } else { column+before_column+child_column };
        }
        let child_end = padding_bytes+bytes+child_lookahead;
        if child_end > lookahead_end { lookahead_end = child_end; }

        if child_symbol != language::ERROR_REPEAT { cost += child_cost; }
        if in_error && child_flags & EXTRA == 0 && !(child_symbol == language::ERROR && grandchildren == 0) {
            if child_flags & VISIBLE != 0 { cost += COST_PER_SKIPPED_TREE; }
            else { cost += COST_PER_SKIPPED_TREE*visible_grandchildren; }
        }

        let has_alias = child_flags & EXTRA == 0 && child_symbol != 0 && structural < aliases.len;
        let alias = if has_alias { aliases[structural] } else { 0 };
        let shown = if alias != 0 { metadata_flags(lang,alias) | VISIBLE } else { child_flags };
        if shown & VISIBLE != 0 {
            descendants += 1;
            visible += 1;
            if shown & NAMED != 0 { named += 1; }
        } else {
            visible += visible_grandchildren;
            named += named_grandchildren;
        }

        if child_symbol == language::ERROR {
            flags |= FRAGILE_LEFT|FRAGILE_RIGHT;
            n.parse_state = NO_STATE;
        }
        if child_flags & EXTRA == 0 { structural += 1; }
    }
    if in_error { cost += COST_PER_RECOVERY+COST_PER_SKIPPED_CHAR*bytes+COST_PER_SKIPPED_LINE*row; }
    n.repeat_depth = 0;
    if children.len > 0 {
        let first = children[0];
        let last = children[children.len-1];
        n.first_leaf_symbol = subtree_leaf_symbol(f,first) as! u16;
        n.first_leaf_state = subtree_leaf_parse_state(f,first) as! u16;
        flags |= subtree_flags(f,first) & FRAGILE_LEFT | subtree_flags(f,last) & FRAGILE_RIGHT;
        if children.len >= 2 && flags & (VISIBLE|NAMED) == 0 && subtree_symbol(f,first) == n.symbol {
            n.repeat_depth = (max(subtree_repeat_depth(f,first),subtree_repeat_depth(f,last))+1) as! u16;
        }
        set_length(n.size,bytes,row,column);
    } else { set_length(n.padding,0,0,0); }
    n.lookahead_bytes = lookahead_end-bytes-padding_bytes;
    n.flags = flags as! u16;
    n.visible_child_count = visible;
    n.named_child_count = named;
    n.visible_descendant_count = descendants;
    n.error_cost = cost;
    n.dynamic_precedence = precedence;
}

// Whether `t` is the next link in a left-recursive chain of repetitions.
fn is_chain_link(f: const Forest&, t: u64, symbol: i64) -> bool {
    if is_inline(t) { return false; }
    let n .= f.nodes[t >> 1];
    n.child_count >= 2 && n.refs == 1 && n.symbol == symbol
}

// Rotate a left-recursive chain `count` times to make it shallower. The
// rotated parents wait on `stack` until their children are final.
fn compress(f: Forest&, lang: const language::Language&, t: u64, count: i64, stack: u64[>..<]&) {
    let base = stack.len;
    let symbol: i64 = f.nodes[t >> 1].symbol;
    var tree = t;
    for _ in count {
        let n .= f.nodes[tree >> 1];
        if n.refs > 1 || n.child_count < 2 { break; }
        let child_slot: i64 = n.children;
        let child = f.slots[child_slot];
        if !is_chain_link(f,child,symbol) { break; }
        let grandchild_slot: i64 = f.nodes[child >> 1].children;
        let grandchild = f.slots[grandchild_slot];
        if !is_chain_link(f,grandchild,symbol) { break; }
        let g .= f.nodes[grandchild >> 1];
        let last_slot = g.children as i64+g.child_count-1;
        f.slots[child_slot] = grandchild;
        f.slots[grandchild_slot] = f.slots[last_slot];
        f.slots[last_slot] = child;
        stack.push(tree);
        tree = grandchild;
    }
    while stack.len > base {
        tree = stack.pop();
        let child = subtree_child(f,tree,0);
        let grandchild = subtree_child(f,child,subtree_child_count(f,child)-1);
        summarize_children(f,lang,(grandchild >> 1) as i64);
        summarize_children(f,lang,(child >> 1) as i64);
        summarize_children(f,lang,(tree >> 1) as i64);
    }
}

// Order two trees by symbol and child count, from the root down.
fn compare_subtrees(f: Forest&, left: u64, right: u64) -> i64 {
    let base = f.work.len;
    f.work.push(left);
    f.work.push(right);
    while f.work.len > base {
        let b = f.work.pop();
        let a = f.work.pop();
        var order = subtree_symbol(f,a)-subtree_symbol(f,b);
        let n = subtree_child_count(f,a);
        if order == 0 { order = n-subtree_child_count(f,b); }
        if order != 0 {
            f.work.resize(base,0);
            return if order < 0 { -1 } else { 1 };
        }
        for i in n {
            f.work.push(subtree_child(f,a,n-1-i));
            f.work.push(subtree_child(f,b,n-1-i));
        }
    }
    0
}

// ---- edits ---------------------------------------------------------------

// Rewrite the subtree in `slot` for a change to the source. Only the path
// to the change is copied, and only where another tree shares it.
fn edit_subtree(f: Forest&, slot: i64, edit: InputEdit) {
    f.edits.push(EditEntry {
        slot: slot,
        start: length_at(edit.start_byte,edit.start),
        old_end: length_at(edit.old_end_byte,edit.old_end),
        new_end: length_at(edit.new_end_byte,edit.new_end),
    });
    while f.edits.len > 0 {
        let entry = f.edits.pop();
        if edit_measures(f,entry) { edit_children(f,entry); }
    }
}

// Returns false if the edit cannot affect this subtree.
fn edit_measures(f: Forest&, e: EditEntry) -> bool {
    let t = f.slots[e.slot];
    let pure_insertion = e.old_end.bytes == e.start.bytes;
    let noop = pure_insertion && e.new_end.bytes == e.start.bytes;
    var size = subtree_size(f,t);
    var padding = subtree_padding(f,t);
    let total = length_add(padding,size);
    let lookahead_bytes = subtree_lookahead_bytes(f,t);
    let end_byte = total.bytes+lookahead_bytes;
    if e.start.bytes > end_byte || (noop && e.start.bytes == end_byte) { return false; }

    if e.old_end.bytes <= padding.bytes {
        // The edit is entirely in the space before this subtree.
        padding = length_add(e.new_end,length_sub(padding,e.old_end));
    } else if e.start.bytes < padding.bytes {
        // It starts there and extends into the subtree.
        size = length_saturating_sub(size,length_sub(e.old_end,padding));
        padding = e.new_end;
    } else if e.start.bytes < total.bytes || (e.start.bytes == total.bytes && pure_insertion) {
        size = length_add(length_sub(e.new_end,padding),length_saturating_sub(total,e.old_end));
    }

    let edited = make_mut(f,t);
    f.slots[e.slot] = with_measures(f,edited,padding,size,lookahead_bytes);
    true
}

// Every measured subtree is also marked as changed, except for an inline
// leaf: C clears the flag of one that outgrows the inline form and sets it
// right after, which comes to the same.
fn with_measures(f: Forest&, t: u64, padding: Length, size: Length, lookahead_bytes: u32) -> u64 {
    if !is_inline(t) {
        let n .= f.nodes[t >> 1];
        n.padding = padding;
        n.size = size;
        n.flags |= HAS_CHANGES;
        return t;
    }
    if can_inline(padding,size,lookahead_bytes) {
        return t & 0x0000f000ffffffff | inline_measures(padding,size) | HAS_CHANGES;
    }
    let at = take_node(f);
    f.nodes[at] = HeapSubtree {
        padding: padding, size: size, lookahead_bytes: lookahead_bytes,
        symbol: subtree_symbol(f,t) as! u16, parse_state: subtree_parse_state(f,t) as! u16,
        flags: ((t & (VISIBLE|NAMED|EXTRA|MISSING|KEYWORD)) | HAS_CHANGES) as! u16, ..
    };
    heap(at)
}

fn edit_children(f: Forest&, e: EditEntry) {
    let t = f.slots[e.slot];
    let count = subtree_child_count(f,t);
    if count == 0 { return; }
    let first: i64 = f.nodes[t >> 1].children;
    let padding_row = f.nodes[t >> 1].padding.row;
    let depends_on_column = has(f,t,DEPENDS_ON_COLUMN);
    let column_shifted = e.new_end.column != e.old_end.column;
    let pure_insertion = e.old_end.bytes == e.start.bytes;
    var new_end = e.new_end;
    var right = Length {};
    for i in count {
        let child = f.slots[first+i];
        let child_size = subtree_total_size(f,child);
        let left = right;
        right = length_add(left,child_size);
        // This child ends before the edit.
        if right.bytes+subtree_lookahead_bytes(f,child) < e.start.bytes { continue; }

        // Stop at the first child after the edit. Nodes whose validity
        // depends on their column stay affected up to the next line break.
        if (left.bytes > e.old_end.bytes ||
            (left.bytes == e.old_end.bytes && child_size.bytes > 0 && i > 0)) &&
           (!depends_on_column || left.row > padding_row) &&
           (!has(f,child,DEPENDS_ON_COLUMN) || !column_shifted || left.row > e.old_end.row) { break; }

        var entry = EditEntry {
            slot: first+i,
            start: length_saturating_sub(e.start,left),
            old_end: length_saturating_sub(e.old_end,left),
            new_end: length_saturating_sub(new_end,left),
        };
        // All inserted text belongs to the first child that touches the
        // edit. Later children only shrink. Those before it keep their size.
        if right.bytes > e.start.bytes || (right.bytes == e.start.bytes && pure_insertion) {
            new_end = e.start;
        } else {
            entry.old_end = entry.start;
            entry.new_end = entry.start;
        }
        f.edits.push(entry);
    }
}
