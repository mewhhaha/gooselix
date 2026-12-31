// The compiled queries of a worker. Each table holds those of all slots
// one after another.
namespace query;

import std;
import tree_sitter.query;

const SLOTS = 16;
const TABLES = 12;

struct Extent { start: i64 = 0, end: i64 = 0 }

root struct QuerySet {
    steps: QueryStep[>..] = [],
    pattern_map: PatternEntry[>..] = [],
    patterns: QueryPattern[>..] = [],
    predicates: PredicateStep[>..] = [],
    step_offsets: StepOffset[>..] = [],
    negated_fields: u16[>..] = [],
    rootless_repeats: u16[>..] = [],
    capture_names: QuerySlice[>..] = [],
    strings: QuerySlice[>..] = [],
    text: u8[>..] = [],
    quantifiers: u8[>..] = [],
    quantifier_rows: QuerySlice[>..] = [],
    extents: Extent[SLOTS][TABLES] = [[Extent {}; SLOTS]; TABLES],
    wildcard_roots: i64[SLOTS] = [0; SLOTS],
    present: bool[SLOTS] = [false; SLOTS],
}

fn put<T>(table: T[>..]&, extents: Extent[SLOTS]&, slot: i64, items: const T[:]) {
    let old = extents[slot];
    let size = old.end - old.start;
    table[old.start..table.len - size].move_from(table[old.end..]);
    table.pop_n(size);
    for &extent in extents {
        if extent.start >= old.end && size > 0 { extent.start -= size; extent.end -= size; }
    }
    extents[slot] = Extent { start: table.len, end: table.len + items.len };
    table.append(items);
}

fn store(s: QuerySet&, slot: i64, q: const Query&) {
    put(s.steps, s.extents[0], slot, q.steps);
    put(s.pattern_map, s.extents[1], slot, q.pattern_map);
    put(s.patterns, s.extents[2], slot, q.patterns);
    put(s.predicates, s.extents[3], slot, q.predicates);
    put(s.step_offsets, s.extents[4], slot, q.step_offsets);
    put(s.negated_fields, s.extents[5], slot, q.negated_fields);
    put(s.rootless_repeats, s.extents[6], slot, q.rootless_repeats);
    put(s.capture_names, s.extents[7], slot, q.capture_names);
    put(s.strings, s.extents[8], slot, q.strings);
    put(s.text, s.extents[9], slot, q.text);
    put(s.quantifiers, s.extents[10], slot, q.quantifiers);
    put(s.quantifier_rows, s.extents[11], slot, q.quantifier_rows);
    s.wildcard_roots[slot] = q.wildcard_roots;
    s.present[slot] = true;
}

fn part<T>(table: const T[:], extent: Extent) -> const T[:] { table[extent.start..extent.end] }

fn stored(s: const QuerySet&, slot: i64) -> Query {
    Query {
        steps: part(s.steps, s.extents[0][slot]), pattern_map: part(s.pattern_map, s.extents[1][slot]),
        patterns: part(s.patterns, s.extents[2][slot]), predicates: part(s.predicates, s.extents[3][slot]),
        step_offsets: part(s.step_offsets, s.extents[4][slot]),
        negated_fields: part(s.negated_fields, s.extents[5][slot]),
        rootless_repeats: part(s.rootless_repeats, s.extents[6][slot]),
        capture_names: part(s.capture_names, s.extents[7][slot]), strings: part(s.strings, s.extents[8][slot]),
        text: part(s.text, s.extents[9][slot]), quantifiers: part(s.quantifiers, s.extents[10][slot]),
        quantifier_rows: part(s.quantifier_rows, s.extents[11][slot]), wildcard_roots: s.wildcard_roots[slot],
    }
}
