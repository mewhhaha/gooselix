// Port of Tree-sitter's stack.c, see LICENSE-tree-sitter. The parse stack
// is a graph. Each version of the stack is a head that points to a node,
// and versions share the nodes below the point where they diverged.
//
// Nodes are indices into a pool. The iterators of C carry growing arrays of
// subtrees, which it copies at each fork. Here an iterator has the last
// entry of a linked path, which forks for free. Following it from the
// deepest subtree back also yields the subtrees in source order.
namespace sitter;

import std;
import tree_sitter.length;
import tree_sitter.subtree;

const MAX_LINKS = 8;
const MAX_ITERATORS = 64;

const ACTIVE = 0;
const PAUSED = 1;
const HALTED = 2;

const NO_VERSION = -1;

// What a visitor wants to happen to an iterator.
const STEP = 0;
const STOP = 1;
const POP = 2;

struct StackLink { node: u32 = 0, pending: bool = false, subtree: u64 = 0 }

struct StackNode {
    refs: u32 = 1,          // the next free node while unused
    state: u16 = 0,
    link_count: u16 = 0,
    position: Length = Length {},
    error_cost: u32 = 0,
    node_count: u32 = 0,
    dynamic_precedence: i32 = 0,
    links: StackLink[MAX_LINKS] = [StackLink {}; MAX_LINKS],
}

struct StackHead {
    node: u32 = 0,
    status: u32 = ACTIVE,
    node_count_at_last_error: u32 = 0,
    last_external_token: u64 = 0,
    lookahead_when_paused: u64 = 0,
    // The run of Stack.summaries recorded when this version had an error.
    summary: i64 = 0,
    summary_len: i64 = 0,
}

struct SummaryEntry { position: Length, depth: i64, state: i64 }

struct PathEntry { subtree: u64, previous: i64 }

struct StackIterator { node: i64, path: i64 = 0, subtree_count: i64 = 0, pending: bool = true }

// The subtrees Stack.popped[first..past] came off `version`.
struct StackSlice { first: i64, past: i64, version: i64 }

root struct Stack {
    nodes: StackNode[>..] = [StackNode {}],     // entry zero is unused
    free_node: u32 = 0,
    base_node: i64 = 0,
    heads: StackHead[>..<] = [],
    iterators: StackIterator[>..<] = [],
    paths: PathEntry[>..<] = [],
    slices: StackSlice[>..<] = [],
    popped: u64[>..<] = [],
    summaries: SummaryEntry[>..<] = [],
}

// ---- nodes ---------------------------------------------------------------

recursive fn release_stack_node(s: Stack&, f: Forest&, node: i64) {
    let n .= s.nodes[node];
    n.refs -= 1;
    if n.refs == 0 { free_stack_node(s, f, node); }
}

recursive fn free_stack_node(s: Stack&, f: Forest&, first: i64) {
    var at = first;
    loop {
        let n .= s.nodes[at];
        var i: i64 = n.link_count;
        let below: i64 = if i > 0 { n.links[0].node } else { 0 };
        while i > 0 {
            i -= 1;
            release(f, n.links[i].subtree);
            if i > 0 { release_stack_node(s, f, n.links[i].node); }
        }
        n.refs = s.free_node;
        s.free_node = at as! u32;
        if below == 0 { return; }
        s.nodes[below].refs -= 1;
        if s.nodes[below].refs > 0 { return; }
        at = below;
    }
}

// Progress of a version, in nodes. Skipped tokens count as well, since this
// tells whether anything has happened since the last error.
fn progress_count(f: const Forest&, t: u64) -> u32 {
    if t == 0 { return 0; }
    var count = subtree_visible_descendant_count(f, t);
    if has(f, t, VISIBLE) { count += 1; }
    if subtree_symbol(f, t) == language::ERROR_REPEAT { count += 1; }
    count
}

// Takes over the reference to `t`, which is zero for a discontinuity, and
// the one to the node below.
fn new_stack_node(s: Stack&, f: const Forest&, below: i64, t: u64, pending: bool, state: i64) -> i64 {
    var at: i64 = s.free_node;
    if at == 0 {
        at = s.nodes.len;
        s.nodes.push(StackNode {});
    } else { s.free_node = s.nodes[at].refs; }
    let n .= s.nodes[at];
    n.refs = 1;
    n.state = state as! u16;
    if below == 0 {
        n.link_count = 0;
        n.position = Length {};
        n.error_cost = 0;
        n.node_count = 0;
        n.dynamic_precedence = 0;
        return at;
    }
    n.link_count = 1;
    let link .= n.links[0];
    link.node = below as! u32;
    link.pending = pending;
    link.subtree = t;
    sum_up(f, n, s.nodes[below], t);
    at
}

// What a node knows about all that is below it, from the next one and the
// subtree in between. It runs for every node, so it copies no structures.
fn sum_up(f: const Forest&, n: StackNode&, below: const StackNode&, t: u64) {
    var bytes = below.position.bytes;
    var row = below.position.row;
    var column = below.position.column;
    var cost = below.error_cost;
    var count = below.node_count;
    var precedence = below.dynamic_precedence;
    if is_inline(t) {
        let rows = inline_padding_row(t);
        let size = inline_size_bytes(t);
        bytes += inline_padding_bytes(t)+size;
        row += rows;
        column = (if rows > 0 { 0 } else { column })+inline_padding_column(t)+size;
        if t & MISSING != 0 { cost += COST_PER_MISSING_TREE+COST_PER_RECOVERY; }
        if t & VISIBLE != 0 { count += 1; }
    } else if t != 0 {
        let c .= f.nodes[t >> 1];
        let rows = c.padding.row+c.size.row;
        bytes += c.padding.bytes+c.size.bytes;
        row += rows;
        let start = if c.padding.row > 0 { 0 } else { column };
        column = if c.size.row > 0 { c.size.column } else { start+c.padding.column+c.size.column };
        cost += if c.flags & MISSING != 0 { COST_PER_MISSING_TREE+COST_PER_RECOVERY } else { c.error_cost };
        count += progress_count(f, t);
        precedence += c.dynamic_precedence;
    }
    set_length(n.position, bytes, row, column);
    n.error_cost = cost;
    n.node_count = count;
    n.dynamic_precedence = precedence;
}

fn is_equivalent(f: const Forest&, a: u64, b: u64) -> bool {
    if a == b { return true; }
    if a == 0 || b == 0 || subtree_symbol(f, a) != subtree_symbol(f, b) { return false; }
    // Do not bother to keep two trees with errors.
    if subtree_error_cost(f, a) > 0 && subtree_error_cost(f, b) > 0 { return true; }
    subtree_padding(f, a).bytes == subtree_padding(f, b).bytes &&
        subtree_size(f, a).bytes == subtree_size(f, b).bytes &&
        subtree_child_count(f, a) == subtree_child_count(f, b) &&
        has(f, a, EXTRA) == has(f, b, EXTRA) && scanner_state_eq(f, a, b)
}

recursive fn add_link(s: Stack&, f: Forest&, node: i64, link: StackLink) {
    if link.node == node { return; }
    let n .= s.nodes[node];
    let below .= s.nodes[link.node];
    let precedence = below.dynamic_precedence+subtree_dynamic_precedence(f, link.subtree);
    for i in n.link_count {
        let existing .= n.links[i];
        if !is_equivalent(f, existing.subtree, link.subtree) { continue; }
        // Ambiguities stay on the stack until a pop. If two links join the
        // same pair of nodes, one can be dropped now without any effect.
        if existing.node == link.node {
            if subtree_dynamic_precedence(f, link.subtree) > subtree_dynamic_precedence(f, existing.subtree) {
                retain(f, link.subtree);
                release(f, existing.subtree);
                existing.subtree = link.subtree;
                n.dynamic_precedence = precedence;
            }
            return;
        }
        // Merge the nodes below if they can be merged.
        let other .= s.nodes[existing.node];
        if other.state == below.state && other.position.bytes == below.position.bytes &&
           other.error_cost == below.error_cost {
            for j in below.link_count { add_link(s, f, existing.node, below.links[j]); }
            n.dynamic_precedence = max(n.dynamic_precedence, precedence);
            return;
        }
    }
    if n.link_count == MAX_LINKS { return; }
    below.refs += 1;
    retain(f, link.subtree);
    n.links[n.link_count] = link;
    n.link_count += 1;
    n.node_count = max(n.node_count, below.node_count+progress_count(f, link.subtree));
    n.dynamic_precedence = max(n.dynamic_precedence, precedence);
}

// ---- versions ------------------------------------------------------------

fn delete_head(s: Stack&, f: Forest&, head: StackHead) {
    release(f, head.last_external_token);
    release(f, head.lookahead_when_paused);
    release_stack_node(s, f, head.node);
}

fn erase_head(s: Stack&, version: i64) {
    for i in version..s.heads.len-1 { s.heads[i] = s.heads[i+1]; }
    s.heads.pop();
}

fn add_version(s: Stack&, f: Forest&, original: i64, node: i64) -> i64 {
    let from = s.heads[original];
    s.nodes[node].refs += 1;
    retain(f, from.last_external_token);
    s.heads.push(StackHead {
        node: node as! u32, node_count_at_last_error: from.node_count_at_last_error,
        last_external_token: from.last_external_token, ..
    });
    s.heads.len-1
}

inline fn version_count(s: const Stack&) -> i64 { s.heads.len }

fn halted_version_count(s: const Stack&) -> i64 {
    var count = 0;
    for head in s.heads { if head.status == HALTED { count += 1; } }
    count
}

inline fn stack_state(s: const Stack&, version: i64) -> i64 { s.nodes[s.heads[version].node].state }
inline fn stack_position(s: const Stack&, version: i64) -> Length { s.nodes[s.heads[version].node].position }

fn set_last_external_token(s: Stack&, f: Forest&, version: i64, token: u64) {
    let head .= s.heads[version];
    retain(f, token);
    release(f, head.last_external_token);
    head.last_external_token = token;
}

fn stack_error_cost(s: const Stack&, version: i64) -> u32 {
    let head .= s.heads[version];
    let n .= s.nodes[head.node];
    let at_discontinuity = n.state == ERROR_STATE && (n.link_count == 0 || n.links[0].subtree == 0);
    if head.status == PAUSED || at_discontinuity { n.error_cost+COST_PER_RECOVERY } else { n.error_cost }
}

fn node_count_since_error(s: Stack&, version: i64) -> u32 {
    let head .= s.heads[version];
    let count = s.nodes[head.node].node_count;
    head.node_count_at_last_error = min(head.node_count_at_last_error, count);
    count-head.node_count_at_last_error
}

fn stack_dynamic_precedence(s: const Stack&, version: i64) -> i32 {
    s.nodes[s.heads[version].node].dynamic_precedence
}

fn has_advanced_since_error(s: const Stack&, f: const Forest&, version: i64) -> bool {
    let head = s.heads[version];
    var node: i64 = head.node;
    if s.nodes[node].error_cost == 0 { return true; }
    while node != 0 {
        let n .= s.nodes[node];
        if n.link_count == 0 { return false; }
        let t = n.links[0].subtree;
        if t == 0 { return false; }
        if subtree_total_bytes(f, t) > 0 { return true; }
        if n.node_count <= head.node_count_at_last_error || subtree_error_cost(f, t) != 0 { return false; }
        node = n.links[0].node;
    }
    false
}

// Takes over the reference to `t`. Zero marks a discontinuity.
fn stack_push(s: Stack&, f: const Forest&, version: i64, t: u64, pending: bool, state: i64) {
    let head .= s.heads[version];
    let node = new_stack_node(s, f, head.node, t, pending, state);
    if t == 0 { head.node_count_at_last_error = s.nodes[node].node_count; }
    head.node = node as! u32;
}

fn remove_version(s: Stack&, f: Forest&, version: i64) {
    delete_head(s, f, s.heads[version]);
    erase_head(s, version);
}

// Replace version `to` with the later version `from`.
fn renumber_version(s: Stack&, f: Forest&, from: i64, to: i64) {
    if from == to { return; }
    let old = s.heads[to];
    var head = s.heads[from];
    if head.summary_len == 0 {
        head.summary = old.summary;
        head.summary_len = old.summary_len;
    }
    delete_head(s, f, old);
    s.heads[to] = head;
    erase_head(s, from);
}

fn swap_versions(s: Stack&, a: i64, b: i64) {
    let head = s.heads[a];
    s.heads[a] = s.heads[b];
    s.heads[b] = head;
}

fn copy_version(s: Stack&, f: Forest&, version: i64) -> i64 {
    var head = s.heads[version];
    head.summary_len = 0;
    s.nodes[head.node].refs += 1;
    retain(f, head.last_external_token);
    s.heads.push(head);
    s.heads.len-1
}

fn can_merge(s: const Stack&, f: const Forest&, a: i64, b: i64) -> bool {
    let x .= s.heads[a];
    let y .= s.heads[b];
    if x.status != ACTIVE || y.status != ACTIVE { return false; }
    let m .= s.nodes[x.node];
    let n .= s.nodes[y.node];
    m.state == n.state && m.position.bytes == n.position.bytes && m.error_cost == n.error_cost &&
        scanner_state_eq(f, x.last_external_token, y.last_external_token)
}

// Merge version `b` into `a` if both have reached the same state.
fn merge_versions(s: Stack&, f: Forest&, a: i64, b: i64) -> bool {
    if !can_merge(s, f, a, b) { return false; }
    let target: i64 = s.heads[a].node;
    let source .= s.nodes[s.heads[b].node];
    for i in source.link_count { add_link(s, f, target, source.links[i]); }
    if s.nodes[target].state == ERROR_STATE {
        s.heads[a].node_count_at_last_error = s.nodes[target].node_count;
    }
    remove_version(s, f, b);
    true
}

inline fn is_active(s: const Stack&, version: i64) -> bool { s.heads[version].status == ACTIVE }
inline fn is_paused(s: const Stack&, version: i64) -> bool { s.heads[version].status == PAUSED }
inline fn is_halted(s: const Stack&, version: i64) -> bool { s.heads[version].status == HALTED }

fn halt(s: Stack&, version: i64) { s.heads[version].status = HALTED; }

fn pause(s: Stack&, version: i64, lookahead: u64) {
    let head .= s.heads[version];
    head.status = PAUSED;
    head.lookahead_when_paused = lookahead;
    head.node_count_at_last_error = s.nodes[head.node].node_count;
}

fn resume(s: Stack&, version: i64) -> u64 {
    let head .= s.heads[version];
    let lookahead = head.lookahead_when_paused;
    head.status = ACTIVE;
    head.lookahead_when_paused = 0;
    lookahead
}

// Leave a single version at the start state, with no references to trees.
fn clear_stack(s: Stack&, f: Forest&) {
    if s.base_node == 0 { s.base_node = new_stack_node(s, f, 0, 0, false, 1); }
    s.nodes[s.base_node].refs += 1;
    while s.heads.len > 0 { delete_head(s, f, s.heads.pop()); }
    s.heads.push(StackHead { node: s.base_node as! u32, .. });
    s.summaries.clear();
}

// ---- pops ----------------------------------------------------------------

fn slice_subtrees(s: const Stack&, slice: StackSlice) -> const u64[:] { s.popped[slice.first..slice.past] }

// Slices of the same version stay together, in the order they were found.
fn add_slice(s: Stack&, f: Forest&, original: i64, node: i64, first: i64) {
    let past = s.popped.len;
    var i = s.slices.len-1;
    while i >= 0 {
        let version = s.slices[i].version;
        if s.heads[version].node == node {
            s.slices.push(StackSlice { first: first, past: past, version: version });
            var at = s.slices.len-1;
            while at > i+1 {
                swap(s.slices[at], s.slices[at-1]);
                at -= 1;
            }
            return;
        }
        i -= 1;
    }
    let version = add_version(s, f, original, node);
    s.slices.push(StackSlice { first: first, past: past, version: version });
}

// Append the subtrees of a path to `popped`, deepest first, and own them.
fn take_path(s: Stack&, f: Forest&, path: i64) {
    var at = path;
    while at >= 0 {
        let entry = s.paths[at];
        retain(f, entry.subtree);
        s.popped.push(entry.subtree);
        at = entry.previous;
    }
}

// Visit the paths down from a version breadth-first. F(iterator) returns
// what to do with each: STEP, STOP, POP or STOP|POP.
fn walk_stack<F>(s: Stack&, f: Forest&, version: i64) {
    s.iterators.clear();
    s.paths.clear();
    s.iterators.push(StackIterator { node: s.heads[version].node, path: -1, .. });
    while s.iterators.len > 0 {
        var i = 0;
        var count = s.iterators.len;
        while i < count {
            let it = s.iterators[i];
            let action = F(it);
            let n .= s.nodes[it.node];
            if action & POP != 0 {
                let first = s.popped.len;
                take_path(s, f, it.path);
                add_slice(s, f, version, it.node, first);
            }
            if action & STOP != 0 || n.link_count == 0 {
                for j in i..s.iterators.len-1 { s.iterators[j] = s.iterators[j+1]; }
                s.iterators.pop();
                count -= 1;
                continue;
            }
            for j in 1..n.link_count as i64 {
                if s.iterators.len >= MAX_ITERATORS { break; }
                let next = follow_link(s, f, it, n.links[j]);
                s.iterators.push(next);
            }
            s.iterators[i] = follow_link(s, f, it, n.links[0]);
            i += 1;
        }
    }
}

fn follow_link(s: Stack&, f: const Forest&, it: StackIterator, link: StackLink) -> StackIterator {
    var next = it;
    next.node = link.node;
    if link.subtree != 0 {
        s.paths.push(PathEntry { subtree: link.subtree, previous: it.path });
        next.path = s.paths.len-1;
        if has(f, link.subtree, EXTRA) { return next; }
    }
    next.subtree_count += 1;
    if link.subtree == 0 || !link.pending { next.pending = false; }
    next
}

fn begin_pop(s: Stack&) {
    s.slices.clear();
    s.popped.clear();
}

// Pop `count` subtrees, not counting extras. Most stacks have one path.
fn pop_count(s: Stack&, f: Forest&, version: i64, count: i64) {
    begin_pop(s);
    let end = follow_single_path(s, f, s.heads[version].node, count);
    if end != 0 {
        for t in s.popped { retain(f, t); }
        add_slice(s, f, version, end, 0);
        return;
    }
    s.popped.clear();
    walk_stack(s, f, version) { if it.subtree_count == count { STOP|POP } else { STEP } };
}

// Collect the subtrees on the way down in source order. Returns zero if the
// way forks or is too short.
fn follow_single_path(s: Stack&, f: const Forest&, top: i64, count: i64) -> i64 {
    var node = top;
    var left = count;
    while left > 0 {
        let n .= s.nodes[node];
        if n.link_count != 1 { return 0; }
        let t = n.links[0].subtree;
        if t != 0 { s.popped.push(t); }
        if t == 0 || !has(f, t, EXTRA) { left -= 1; }
        node = n.links[0].node;
    }
    let trees = s.popped[..];
    for i in trees.len/2 { swap(trees[i], trees[trees.len-1-i]); }
    node
}

// How many subtrees a pop of `count` would take off if nothing but one
// version holds the nodes on the way down, there is no fork and no extra
// comes last. Otherwise -1.
fn owned_children(s: const Stack&, f: const Forest&, top: i64, count: i64) -> i64 {
    var node = top;
    var left = count;
    var children = 0;
    while left > 0 {
        let n .= s.nodes[node];
        let t = n.links[0].subtree;
        if n.refs != 1 || n.link_count != 1 || t == 0 { return -1; }
        if !has(f, t, EXTRA) { left -= 1; } else if children == 0 { return -1; }
        children += 1;
        node = n.links[0].node;
    }
    children
}

// Free that many nodes and move their subtrees to the slots from `first`
// on. Returns the node below them.
fn move_subtrees(s: Stack&, f: Forest&, top: i64, first: i64, children: i64) -> i64 {
    var node = top;
    var at = first+children;
    while at > first {
        at -= 1;
        let n .= s.nodes[node];
        f.slots[at] = n.links[0].subtree;
        n.refs = s.free_node;
        s.free_node = node as! u32;
        node = n.links[0].node;
    }
    node
}

// Pop the topmost subtree if it was reused whole from an old tree.
fn pop_pending(s: Stack&, f: Forest&, version: i64) {
    begin_pop(s);
    walk_stack(s, f, version) {
        if it.subtree_count == 0 { STEP } else if it.pending { STOP|POP } else { STOP }
    };
    if s.slices.len == 0 { return; }
    // C renumbers only the first slice, so any others then refer to heads
    // that have moved or gone.
    let moved = s.slices[0].version;
    renumber_version(s, f, moved, version);
    for &slice in s.slices {
        if slice.version == moved { slice.version = version; }
        else if slice.version > moved { slice.version -= 1; }
    }
}

// Pop the error at the top of a version, or return zero. The slices of an
// earlier pop remain.
fn pop_error(s: Stack&, f: Forest&, version: i64) -> u64 {
    let top .= s.nodes[s.heads[version].node];
    var has_error = false;
    for i in top.link_count {
        let t = top.links[i].subtree;
        if t != 0 && is_error(f, t) { has_error = true; }
    }
    if !has_error { return 0; }
    var error: u64 = 0;
    var node = 0;
    walk_stack(s, f, version) {
        if it.path < 0 { STEP } else {
            let t = s.paths[it.path].subtree;
            if error == 0 && is_error(f, t) {
                error = t;
                node = it.node;
            }
            STOP
        }
    };
    if error != 0 {
        retain(f, error);
        renumber_version(s, f, add_version(s, f, version, node), version);
    }
    error
}

fn pop_all(s: Stack&, f: Forest&, version: i64) {
    begin_pop(s);
    walk_stack(s, f, version) { if s.nodes[it.node].link_count == 0 { POP } else { STEP } };
}

// ---- summaries -----------------------------------------------------------

// Record the distinct states down to a depth for error recovery.
fn record_summary(s: Stack&, f: Forest&, version: i64, max_depth: i64) {
    keep_live_summaries(s);
    let first = s.summaries.len;
    walk_stack(s, f, version) {
        let n .= s.nodes[it.node];
        let depth = it.subtree_count;
        if depth > max_depth { STOP } else {
            if !in_summary(s.summaries[first..], depth, n.state) {
                s.summaries.push(SummaryEntry { position: n.position, depth: depth, state: n.state });
            }
            STEP
        }
    };
    let head .= s.heads[version];
    head.summary = first;
    head.summary_len = s.summaries.len-first;
}

fn in_summary(entries: const SummaryEntry[:], depth: i64, state: i64) -> bool {
    var i = entries.len;
    while i > 0 {
        i -= 1;
        if entries[i].depth < depth { return false; }
        if entries[i].depth == depth && entries[i].state == state { return true; }
    }
    false
}

// Close the gaps left by removed versions. The runs of the live ones are
// moved down in the order of their positions.
fn keep_live_summaries(s: Stack&) {
    if s.summaries.len < 4096 { return; }
    var end = 0;
    var from = 0;
    loop {
        var next = -1;
        for head, i in s.heads {
            if head.summary_len > 0 && head.summary >= from &&
               (next < 0 || head.summary < s.heads[next].summary) { next = i; }
        }
        if next < 0 { break; }
        let head .= s.heads[next];
        from = head.summary+head.summary_len;
        for i in head.summary_len { s.summaries[end+i] = s.summaries[head.summary+i]; }
        head.summary = end;
        end += head.summary_len;
    }
    s.summaries.resize(end, s.summaries[0]);
}
