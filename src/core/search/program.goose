// A small Unicode Thompson engine for the search functionality used by
// Helix. Goose's byte regex library does not support ^, $, word boundaries
// or Unicode classes. Keep the immutable program separate from scan state.
namespace hxre;

import std;
import core.chars;
import platform.linux;

const IGNORE_CASE = 1;
const MULTILINE = 2;
const DOT_ALL = 4;
const CRLF = 8;
const UNGREEDY = 16;
const EXTENDED = 32;
const ASCII = 64;
// Workspace smart case is resolved from parsed literals. An explicit
// (?i) or (?-i) inside the expression overrides that inferred default.
const AUTO_CASE = 128;
const BYTE_MATCH = 256;

const NFA_LIMIT = 10*1024*1024;
const MAX_STATES = NFA_LIMIT/32;
const MAX_RANGES = 8*MAX_STATES;
const MAX_DEPTH = 250;

enum Kind { Literal, Dot, Class, Look, Sequence, Choice, Repeat, Group, Split, Save, Accept }

const BEGIN_TEXT = 0;
const END_TEXT = 1;
const BEGIN_LINE = 2;
const END_LINE = 3;
const BOUNDARY = 4;
const NOT_BOUNDARY = 5;
const BEGIN_WORD = 6;
const END_WORD = 7;
const BEGIN_HALF = 8;
const END_HALF = 9;

// Parser nodes store concatenations and alternatives in reverse so a
// single pass can thread each atom to its continuation.
struct Node {
    kind: Kind,
    value: i64 = 0,
    next: i64 = -1,
    flags: i64 = 0,
    group: i64 = 0,
    // Repeat count bounds, or byte offsets of a bracketed class.
    // Property escapes have low == high and use property IDs instead.
    low: i64 = 1,
    high: i64 = 1,
    greedy: bool = true,
}

const ANY_BYTE: u64 = ~(0 as u64);
struct PrefixFilter {
    count: i64 = 0,
    words: u64[2] = [0;2],
    following: u64 = 0,
}

struct Op {
    kind: Kind,
    value: i64 = 0,
    next: i64 = -1,
    flags: i64 = 0,
}

enum Test { Range, Property, Posix, Union, Intersect, Subtract, Xor }

struct Member {
    kind: Test,
    a: i64,
    b: i64 = 0,
    invert: bool = false,
    raw_byte: bool = false,
    compiled: i64 = -1,
    next: i64 = -1,
}

// Character classes compile to disjoint half-open scalar ranges.
struct Interval { low: i64, high: i64 }
struct CharSet {
    first: i64,
    past: i64,
    mask: i64[2] = [0;2],
}

struct Name { start: i64, end: i64 }

struct Run {
    // Groups outside the quantifier span the match. Groups at or above
    // this index capture the final scalar, if there was a repetition.
    last_group: i64 = -1,
    atom: i64 = -1,
    low: i64 = 1,
    high: i64 = 1,
    greedy: bool = true,
    before: i64 = -1,
    before_flags: i64 = 0,
    after: i64 = -1,
    after_flags: i64 = 0,
}

// What comes before a place in the expression: its largest size in bytes,
// or -1 without a limit, and whether it can include a line break.
struct Extent { bytes: i64 = 0, breaks: bool = false }

// The two rarest bytes at the start of the literal, and its first eight as a
// word. The fold bits select lower case.
struct Probe {
    a: i64 = 0, first: u64 = 0, first_fold: u64 = 0,
    b: i64 = 0, second: u64 = 0, second_fold: u64 = 0,
    head: u64 = 0, head_fold: u64 = 0, head_mask: u64 = 0,
}

// A text that every match contains, as a part of Program.literal.
struct Needle {
    first: i64 = 0, past: i64 = 0,
    before: Extent = Extent {},
    worth: i64 = 0,
    probe: Probe = Probe {},
}

root struct Program {
    // Tells machines that the program has changed.
    id: i64 = 0,
    run: Run = Run {},
    at: i64 = 0,
    nodes: Node[>..] = [],
    members: Member[>..] = [],
    ranges: Interval[>..] = [],
    sets: CharSet[>..] = [],
    ops: Op[>..] = [],
    names: u8[>..] = [],
    groups: Name[>..] = [],
    name_slots: i64[>..] = [],
    named: i64 = 0,
    error: u8[>..] = [],
    size_error: bool = false,
    entry: i64 = 0,
    work: i64 = 0,
    min_bytes: i64 = 0,
    end_window: i64 = -1,
    // The needles, best first, and their text. Bits in literal_folds make
    // upper case letters lower. An exact pattern is its only needle.
    needles: Needle[>..] = [],
    literal: u8[>..] = [],
    literal_folds: u8[>..] = [],
    exact: bool = false,
    filter_start: bool = false,
    prefix_filter: PrefixFilter = PrefixFilter {},
    workspace: bool = false,
    byte_mode: bool = false,
    leading: bool[256] = [false;256],
    anchored: bool = false,
    multiline: bool = false,
    crlf: bool = false,
}

fn skip_saves(p: const Program&, input: i64) -> i64 {
    var pc = input;
    while p.ops[pc].kind == Kind.Save { pc = p.ops[pc].next; }
    return pc;
}

fn fail(p: Program&, message: const u8[:]) {
    if p.error.len == 0 { format(p.error, "Invalid regex at byte ", p.at, ": ", message); }
}

fn fail_size(p: Program&) {
    if p.error.len == 0 {
        p.size_error = true;
        fail(p, "compiled pattern too large");
    }
}

// A state takes at least 32 bytes in the fork. It shares the prefixes of
// literal alternatives, so an ordinary search can need a few instructions
// for each state. The larger budget of a workspace search leaves room.
fn has_room<T>(p: const Program&, items: const T[:]) -> bool {
    if items.len < 4096 { return true; }
    let most = (if p.workspace { 10 } else { 4 })*MAX_STATES;
    return items.len < min(most, unix::document_limit()/bytes_of(items[..1]).len);
}

fn add_node(p: Program&, node: Node) -> i64 {
    if !has_room(p, p.nodes) { fail_size(p); return -1; }
    p.nodes.push(node);
    return p.nodes.len - 1;
}

fn member(p: Program&, item: Member) -> i64 {
    if !has_room(p, p.members) { fail_size(p); return -1; }
    p.members.push(item);
    return p.members.len - 1;
}

fn emit(p: Program&, op: Op) -> i64 {
    if !has_room(p, p.ops) { fail_size(p); return -1; }
    p.ops.push(op);
    return p.ops.len - 1;
}

fn peek(p: const Program&, src: const u8[:]) -> i64 {
    hx::char_at(src, p.at)
}

fn take_char(p: Program&, src: const u8[:]) -> i64 {
    let c, end = hx::decode_char(src, p.at);
    p.at = end;
    return c;
}

fn eat(p: Program&, src: const u8[:], c: u8) -> bool {
    if p.at >= src.len || src[p.at] != c { return false; }
    p.at += 1;
    return true;
}

fn peek_two(p: const Program&, src: const u8[:], first: u8, second: u8) -> bool {
    p.at + 1 < src.len && src[p.at] == first && src[p.at + 1] == second
}

fn skip_extended(p: Program&, src: const u8[:], flags: i64) {
    if (flags & EXTENDED) == 0 { return; }
    while p.at < src.len {
        let c = peek(p, src);
        if hx::char_is_space(c) { p.at = hx::next_char(src, p.at); }
        else if c == '#' {
            while p.at < src.len && src[p.at] != '\n' { p.at += 1; }
        } else { break; }
    }
}

// Group zero always denotes the whole match and can never be named.
// The open-addressed index is allocated only for named captures.
fn group_slot(p: const Program&, name: const u8[:]) -> i64 {
    let mask = p.name_slots.len-1;
    var slot = (hash(name) & (mask as u64)) as i64;
    while p.name_slots[slot] != 0 {
        let index = p.name_slots[slot];
        // The compiler removes trailing groups under {0}. Keep following
        // their probe chains to find earlier, still reachable names.
        if index < p.groups.len {
            let g = p.groups[index];
            if p.names[g.start..g.end] == name { break; }
        }
        slot = (slot+1)&mask;
    }
    return slot;
}

fn name_index(p: const Program&, name: const u8[:]) -> i64 {
    if name.len == 0 || p.named == 0 { return -1; }
    let id = p.name_slots[group_slot(p, name)];
    return if id == 0 { -1 } else { id };
}

fn add_group(p: Program&, name: const u8[:]) -> i64 {
    if !has_room(p, p.groups) { fail_size(p); return -1; }
    if name.len > 0 {
        if 2*(p.named+1) > p.name_slots.len {
            let size = max(8, p.name_slots.len*2);
            p.name_slots.clear();
            p.name_slots.resize(size, 0);
            for i in p.groups.len {
                let g = p.groups[i];
                if g.start == g.end { continue; }
                let slot = group_slot(p, p.names[g.start..g.end]);
                p.name_slots[slot] = i;
            }
        }
        let slot = group_slot(p, name);
        if p.name_slots[slot] != 0 { fail(p, "duplicate capture name"); return -1; }
        p.name_slots[slot] = p.groups.len;
        p.named += 1;
    }
    let start = p.names.len;
    p.names.append(name);
    p.groups.push(Name { start: start, end: p.names.len });
    return p.groups.len - 1;
}
