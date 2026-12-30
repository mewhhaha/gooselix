// A small Unicode Thompson engine for the search functionality used by
// Helix. Goose's byte regex library does not support ^, $, word boundaries
// or Unicode classes. Keep the immutable program separate from scan state.
namespace hxre;

import std;
import core.chars;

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

const MAX_NODES = 32768;
const MAX_DEPTH = 96;
const MAX_REPEAT = 10000;
const MAX_GROUPS = 1024;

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
    low: i64 = 1,
    high: i64 = 1,
    greedy: bool = true,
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
    next: i64 = -1,
}

struct Name { start: i64, end: i64 }

root struct Program {
    at: i64 = 0,
    nodes: Node[>..] = [],
    members: Member[>..] = [],
    ops: Op[>..] = [],
    names: u8[>..] = [],
    groups: Name[>..] = [],
    error: u8[>..] = [],
    entry: i64 = 0,
    work: i64 = 0,
    literal: u8[>..] = [],
    failures: i64[>..] = [],
    ascii_fold: bool = false,
    extended_fold: bool = false,
    filter_start: bool = false,
    workspace: bool = false,
    byte_mode: bool = false,
    leading: bool[256] = [false;256],
    anchored: bool = false,
    multiline: bool = false,
    crlf: bool = false,
}

fn fail(p: Program&, message: const u8[:]) {
    if p.error.len == 0 { format(p.error, "Invalid regex at byte ", p.at, ": ", message); }
}

fn add_node(p: Program&, node: Node) -> i64 {
    if p.nodes.len >= MAX_NODES { fail(p, "pattern too large"); return -1; }
    p.nodes.push(node);
    return p.nodes.len - 1;
}

fn member(p: Program&, item: Member) -> i64 {
    if p.members.len >= MAX_NODES { fail(p, "character class too large"); return -1; }
    p.members.push(item);
    return p.members.len - 1;
}

fn emit(p: Program&, op: Op) -> i64 {
    if p.ops.len >= MAX_NODES { fail(p, "compiled pattern too large"); return -1; }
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

fn name_index(p: const Program&, name: const u8[:]) -> i64 {
    if name.len == 0 { return -1; }
    for g, i in p.groups {
        if p.names[g.start..g.end] == name { return i; }
    }
    return -1;
}

fn add_group(p: Program&, name: const u8[:]) -> i64 {
    if p.groups.len > MAX_GROUPS { fail(p, "too many groups"); return -1; }
    if name_index(p, name) >= 0 { fail(p, "duplicate capture name"); return -1; }
    let start = p.names.len;
    p.names.append(name);
    p.groups.push(Name { start: start, end: p.names.len });
    return p.groups.len - 1;
}
