// tree-sitter/lib/src/query.c (MIT, see LICENSE). A compiled query is a set
// of flat tables. The compiler fills one QueryBuilder and the cursor reads
// a Query, which only borrows them.
namespace query;

import std;
import tree_sitter.language;

const NONE = 65535;
const PATTERN_DONE = 65535;
const WILDCARD = 0;
const MAX_STEP_CAPTURES = 3;
const MAX_NEGATED_FIELDS = 8;

// TSQueryError
const QUERY_SYNTAX = 1;
const QUERY_NODE_TYPE = 2;
const QUERY_FIELD = 3;
const QUERY_CAPTURE = 4;
const QUERY_STRUCTURE = 5;
const QUERY_LANGUAGE = 6;

const STEP_NAMED = 1;
const STEP_IMMEDIATE = 2;
const STEP_LAST_CHILD = 4;
const STEP_PASS_THROUGH = 8;
const STEP_DEAD_END = 16;
const STEP_IN_ALTERNATION = 32;
const STEP_CAPTURES = 64;
const STEP_ROOT_GUARANTEED = 128;
const STEP_PARENT_GUARANTEED = 256;
const STEP_MISSING = 512;

// One node of a pattern, or a jump between nodes. An alternative splits a
// match in progress, a dead end only redirects it, and a pass-through step
// splits it without looking at a node.
struct QueryStep {
    symbol: u16 = 0,
    supertype: u16 = 0,
    field: u16 = 0,
    captures: u16[MAX_STEP_CAPTURES] = [NONE; MAX_STEP_CAPTURES],
    depth: u16 = 0,
    alternative: u16 = NONE,
    negated_fields: u16 = 0,
    flags: u16 = 0,
}

// The pattern map is sorted by the symbol of the first step. Patterns with
// a wildcard root come first.
struct PatternEntry { step: u16, pattern: u16, rooted: bool }

struct QuerySlice { offset: u32, len: u32 }

struct QueryPattern {
    steps: QuerySlice,
    predicates: QuerySlice,
    start_byte: u32,
    end_byte: u32 = 0,
    non_local: bool = false,
}

const PREDICATE_DONE = 0;
const PREDICATE_CAPTURE = 1;
const PREDICATE_STRING = 2;
struct PredicateStep { kind: u32, value: u32 }

struct StepOffset { byte: u32, step: u16 }

const QUANTIFIER_ZERO = 0;
const QUANTIFIER_ZERO_OR_ONE = 1;
const QUANTIFIER_ZERO_OR_MORE = 2;
const QUANTIFIER_ONE = 3;
const QUANTIFIER_ONE_OR_MORE = 4;

struct Query {
    steps: const QueryStep[:] = [],
    pattern_map: const PatternEntry[:] = [],
    patterns: const QueryPattern[:] = [],
    predicates: const PredicateStep[:] = [],
    step_offsets: const StepOffset[:] = [],
    negated_fields: const u16[:] = [],
    // Symbols of hidden repetitions in which a pattern without a single
    // root can match. The cursor may not skip those outside its range.
    rootless_repeats: const u16[:] = [],
    capture_names: const QuerySlice[:] = [],
    strings: const QuerySlice[:] = [],
    text: const u8[:] = "",
    quantifiers: const u8[:] = [],
    quantifier_rows: const QuerySlice[:] = [],
    wildcard_roots: i64 = 0,
}

fn has(step: const QueryStep&, flag: i64) -> bool { (step.flags & flag) != 0 }
fn set(step: QueryStep&, flag: i64) { step.flags |= flag as u16; }
fn unset(step: QueryStep&, flag: i64) { step.flags &= (65535 - flag) as u16; }

fn name_at(q: const Query&, name: QuerySlice) -> const u8[:] {
    let start: i64 = name.offset;
    q.text[start..start + name.len]
}

fn capture_name(q: const Query&, id: i64) -> const u8[:] { name_at(q, q.capture_names[id]) }
fn string_value(q: const Query&, id: i64) -> const u8[:] { name_at(q, q.strings[id]) }

fn predicates_for(q: const Query&, pattern: i64) -> const PredicateStep[:] {
    let range = q.patterns[pattern].predicates;
    let start: i64 = range.offset;
    q.predicates[start..start + range.len]
}

fn capture_quantifier(q: const Query&, pattern: i64, capture: i64) -> i64 {
    let row = q.quantifier_rows[pattern];
    if capture >= row.len { return QUANTIFIER_ZERO; }
    q.quantifiers[row.offset + capture]
}

fn pattern_rooted(q: const Query&, pattern: i64) -> bool {
    for entry in q.pattern_map { if entry.pattern == pattern && !entry.rooted { return false; } }
    true
}

fn pattern_non_local(q: const Query&, pattern: i64) -> bool {
    pattern < q.patterns.len && q.patterns[pattern].non_local
}

fn guaranteed_at(q: const Query&, byte: i64) -> bool {
    var step = -1;
    for at in q.step_offsets {
        if at.byte > byte { break; }
        step = at.step;
    }
    step >= 0 && step < q.steps.len && has(q.steps[step], STEP_ROOT_GUARANTEED)
}

// Find where a symbol's entries start in the pattern map, or where the
// first one belongs.
fn search_patterns(q: const Query&, symbol: i64) -> i64, bool {
    var base = q.wildcard_roots;
    var size = q.pattern_map.len - base;
    if size == 0 { return base, false; }
    while size > 1 {
        let half = size / 2;
        if symbol > q.steps[q.pattern_map[base + half].step].symbol { base += half; }
        size -= half;
    }
    var found = q.steps[q.pattern_map[base].step].symbol;
    if symbol > found {
        base += 1;
        if base < q.pattern_map.len { found = q.steps[q.pattern_map[base].step].symbol; }
    }
    return base, symbol == found;
}
