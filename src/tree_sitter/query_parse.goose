// The parser part of tree-sitter/lib/src/query.c. Patterns become steps in
// one flat state machine. Error kinds and byte offsets match the original.
namespace query;

import tree_sitter.query;
import tree_sitter.query_stream;
import tree_sitter.query_quantifiers;

// A closing bracket where a pattern could start. Only the callers of
// parse_pattern see it.
const PARENT_DONE = -1;

root struct QueryBuilder {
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
    literal: u8[>..] = [],
    // Starts of the branches of every enclosing alternation.
    branches: u32[>..] = [],
    wildcard_roots: i64 = 0,
}

fn clear(b: QueryBuilder&) {
    b.steps.clear();
    b.pattern_map.clear();
    b.patterns.clear();
    b.predicates.clear();
    b.step_offsets.clear();
    b.negated_fields.clear();
    b.rootless_repeats.clear();
    b.capture_names.clear();
    b.strings.clear();
    b.text.clear();
    b.quantifiers.clear();
    b.quantifier_rows.clear();
    b.literal.clear();
    b.branches.clear();
    b.wildcard_roots = 0;
}

fn view(b: const QueryBuilder&) -> Query {
    Query {
        steps: b.steps[..], pattern_map: b.pattern_map[..], patterns: b.patterns[..],
        predicates: b.predicates[..], step_offsets: b.step_offsets[..],
        negated_fields: b.negated_fields[..], rootless_repeats: b.rootless_repeats[..],
        capture_names: b.capture_names[..], strings: b.strings[..], text: b.text[..],
        quantifiers: b.quantifiers[..], quantifier_rows: b.quantifier_rows[..],
        wildcard_roots: b.wildcard_roots,
    }
}

// Never start the pattern again. Its steps stay, so that the numbers of all
// others remain valid.
fn disable_pattern(b: QueryBuilder&, pattern: i64) {
    var keep = 0;
    var wildcards = 0;
    for entry, i in b.pattern_map {
        if entry.pattern == pattern { continue; }
        if i < b.wildcard_roots { wildcards += 1; }
        b.pattern_map[keep] = entry;
        keep += 1;
    }
    b.pattern_map.pop_n(b.pattern_map.len - keep);
    b.wildcard_roots = wildcards;
}

// Match as before, but leave out all captures of this name.
fn disable_capture(b: QueryBuilder&, name: const u8[:]) {
    let id = find_name(b.capture_names, b.text, name);
    if id < 0 { return; }
    for &step in b.steps {
        var keep = 0;
        for capture in step.captures {
            if capture == id { continue; }
            step.captures[keep] = capture;
            keep += 1;
        }
        step.captures[keep..].fill(NONE as u16);
    }
}

fn find_name(names: const QuerySlice[:], text: const u8[:], name: const u8[:]) -> i64 {
    for item, i in names {
        let start: i64 = item.offset;
        if item.len == name.len && text[start..start + item.len] == name { return i; }
    }
    -1
}

fn intern(names: QuerySlice[>..]&, text: u8[>..]&, name: const u8[:]) -> i64 {
    let found = find_name(names, text, name);
    if found >= 0 { return found; }
    names.push(QuerySlice { offset: text.len as u32, len: name.len as u32 });
    text.append(name);
    names.len - 1
}

fn new_step(symbol: i64, depth: i64, immediate: bool) -> QueryStep {
    QueryStep { symbol: symbol as u16, depth: depth as u16, flags: if immediate { STEP_IMMEDIATE } else { 0 }, .. }
}

fn add_capture(step: QueryStep&, id: i64) {
    for i in MAX_STEP_CAPTURES {
        if step.captures[i] == NONE { step.captures[i] = id as u16; return; }
    }
}

// Lists of fields that must be absent are separated by zeros. Share a list
// that already exists, with the original's exact matching rules.
fn add_negated_fields(b: QueryBuilder&, step: i64, fields: const u16[:]) {
    var failed = false;
    var matched = 0;
    var start = 0;
    for field, i in b.negated_fields {
        if field == 0 {
            if matched == fields.len {
                b.steps[step].negated_fields = start as u16;
                return;
            }
            start = i + 1;
            matched = 0;
            failed = false;
        } else if matched < fields.len && field == fields[matched] && !failed {
            matched += 1;
        } else {
            matched = 0;
            failed = true;
        }
    }
    b.steps[step].negated_fields = b.negated_fields.len as u16;
    b.negated_fields.append(fields);
    b.negated_fields.push(0);
}

fn push_string(b: QueryBuilder&, value: const u8[:]) {
    let id = intern(b.strings, b.text, value);
    b.predicates.push(PredicateStep { kind: PREDICATE_STRING, value: id as u32 });
}

fn parse_predicate(b: QueryBuilder&, s: QueryStream&) -> i64 {
    if !at_identifier(s) { return QUERY_SYNTAX; }
    let start = s.at;
    scan_identifier(s);
    if s.next != '?' && s.next != '!' { return QUERY_SYNTAX; }
    advance(s);
    push_string(b, s.source[start..s.at]);
    skip_whitespace(s);
    while s.next != ')' {
        if s.next == '@' {
            advance(s);
            if !at_identifier(s) { return QUERY_SYNTAX; }
            let at = s.at;
            let id = find_name(b.capture_names, b.text, scan_identifier(s));
            if id < 0 { rewind(s, at); return QUERY_CAPTURE; }
            b.predicates.push(PredicateStep { kind: PREDICATE_CAPTURE, value: id as u32 });
        } else if s.next == '"' {
            if !string_literal(s, b.literal) { return QUERY_SYNTAX; }
            push_string(b, b.literal);
        } else if at_identifier(s) {
            push_string(b, scan_identifier(s));
        } else { return QUERY_SYNTAX; }
        skip_whitespace(s);
    }
    advance(s);
    skip_whitespace(s);
    b.predicates.push(PredicateStep { kind: PREDICATE_DONE, value: 0 });
    0
}

// [a b c]: every branch but the last starts with a jump to the next one
// and ends with a jump behind the alternation.
recursive fn parse_alternation(b: QueryBuilder&, lang: const language::Language&, s: QueryStream&,
                               depth: i64, immediate: bool) -> i64 {
    advance(s);
    skip_whitespace(s);
    let first = b.steps.len;
    let mark = b.branches.len;
    let own = b.quantifiers.len;
    loop {
        let start = b.steps.len;
        let branch = b.quantifiers.len;
        var error = parse_pattern(b, lang, s, depth, immediate, true);
        if error == PARENT_DONE {
            if s.next == ']' && b.branches.len > mark { advance(s); break; }
            error = QUERY_SYNTAX;
        }
        if error != 0 { return error; }
        if start != first { join_quantifiers(b.quantifiers, own, branch); }
        b.branches.push(start as u32);
        b.steps.push(new_step(0, depth, false));
    }
    b.steps.pop();
    for i in mark..b.branches.len - 1 {
        let next: i64 = b.branches[i + 1];
        b.steps[b.branches[i]].alternative = next as u16;
        b.steps[next - 1].alternative = b.steps.len as u16;
        set(b.steps[next - 1], STEP_DEAD_END);
    }
    b.branches.pop_n(b.branches.len - mark);
    0
}

recursive fn parse_group(b: QueryBuilder&, lang: const language::Language&, s: QueryStream&,
                         depth: i64, first_immediate: bool, in_alternation: bool) -> i64 {
    let own = b.quantifiers.len;
    var immediate = first_immediate;
    loop {
        if s.next == '.' {
            immediate = true;
            advance(s);
            skip_whitespace(s);
        }
        let child = b.quantifiers.len;
        let error = parse_pattern(b, lang, s, depth, immediate, in_alternation);
        if error == PARENT_DONE {
            if s.next != ')' { return QUERY_SYNTAX; }
            advance(s);
            return 0;
        }
        if error != 0 { return error; }
        add_quantifiers(b.quantifiers, own, child);
        immediate = false;
    }
}

// The name after "(". Return its symbol, or -1 after a failure.
fn parse_node_name(b: QueryBuilder&, lang: const language::Language&, s: QueryStream&, error: i64&) -> i64, bool {
    error = QUERY_SYNTAX;
    if !at_identifier(s) { return -1, false; }
    let start = s.at;
    let name = scan_identifier(s);
    if name == "_" { return WILDCARD, false; }
    // The original compares only as many characters as the name has.
    if !starts_with("MISSING", name) { return named_symbol(lang, s, name, start, error), false; }
    skip_whitespace(s);
    if at_identifier(s) {
        let at = s.at;
        return named_symbol(lang, s, scan_identifier(s), at, error), true;
    }
    if s.next == '"' {
        let at = s.at;
        if !string_literal(s, b.literal) { return -1, true; }
        let symbol = language::symbol_for_name(lang, b.literal, false);
        if symbol != 0 { return symbol, true; }
        rewind(s, at + 1);
        error = QUERY_NODE_TYPE;
        return -1, true;
    }
    return if s.next == ')' { WILDCARD } else { -1 }, true;
}

fn named_symbol(lang: const language::Language&, s: QueryStream&, name: const u8[:], at: i64, error: i64&) -> i64 {
    let symbol = language::symbol_for_name(lang, name, true);
    if symbol != 0 { return symbol; }
    rewind(s, at);
    error = QUERY_NODE_TYPE;
    -1
}

// supertype/subtype: match only that kind of the supertype. The step keeps
// both symbols.
fn parse_subtype(b: QueryBuilder&, lang: const language::Language&, s: QueryStream&, step: i64, node: i64) -> i64 {
    let supertype: i64 = b.steps[step].supertype;
    if supertype == 0 { rewind(s, node); return QUERY_STRUCTURE; }
    advance(s);
    let at = s.at;
    var symbol = 0;
    if at_identifier(s) { symbol = language::symbol_for_name(lang, scan_identifier(s), true); }
    else if s.next == '"' {
        if !string_literal(s, b.literal) { return QUERY_SYNTAX; }
        symbol = language::symbol_for_name(lang, b.literal, false);
    } else { return QUERY_SYNTAX; }
    b.steps[step].symbol = symbol as u16;
    if symbol == 0 { rewind(s, at); return QUERY_NODE_TYPE; }
    if lang.abi_version >= 15 && !contains(language::subtypes(lang, supertype), symbol as u16) {
        rewind(s, node);
        return QUERY_STRUCTURE;
    }
    0
}

// An anchor before ")" applies to the last child and its alternatives.
fn mark_last_child(b: QueryBuilder&, first: i64) {
    var at = first;
    loop {
        set(b.steps[at], STEP_LAST_CHILD);
        let next: i64 = b.steps[at].alternative;
        if next == NONE || next >= b.steps.len { return; }
        at = next;
    }
}

recursive fn parse_node(b: QueryBuilder&, lang: const language::Language&, s: QueryStream&,
                        depth: i64, immediate: bool, in_alternation: bool) -> i64 {
    var error = 0;
    let name = s.at;
    let symbol, missing = parse_node_name(b, lang, s, error);
    if symbol < 0 { return error; }
    let own = b.steps.len;
    var step = new_step(symbol, depth, immediate);
    if (language::symbol_metadata(lang, symbol) & language::SUPERTYPE) != 0 {
        step.supertype = step.symbol;
        step.symbol = WILDCARD;
    }
    if missing { set(step, STEP_MISSING); }
    if symbol == WILDCARD { set(step, STEP_NAMED); }
    b.steps.push(step);
    if s.next == '/' {
        // Back to one byte before the name, whitespace or not.
        let failed = parse_subtype(b, lang, s, own, name - 1);
        if failed != 0 { return failed; }
    }
    skip_whitespace(s);

    var negated: u16[..MAX_NEGATED_FIELDS] = [];
    let quantifiers = b.quantifiers.len;
    var anchored = false;
    var last_child = 0;
    loop {
        if s.next == '!' {
            advance(s);
            skip_whitespace(s);
            if !at_identifier(s) { return QUERY_SYNTAX; }
            let at = s.at;
            let field = language::field_id_for_name(lang, scan_identifier(s));
            skip_whitespace(s);
            if field == 0 { rewind(s, at); return QUERY_FIELD; }
            if negated.len < MAX_NEGATED_FIELDS { negated.push(field as u16); }
            continue;
        }
        if s.next == '.' {
            anchored = true;
            advance(s);
            skip_whitespace(s);
        }
        var child = b.steps.len;
        let mark = b.quantifiers.len;
        let failed = parse_pattern(b, lang, s, depth + 1, anchored, in_alternation);
        if failed == PARENT_DONE {
            if s.next != ')' { return QUERY_SYNTAX; }
            if anchored {
                if last_child == 0 { return QUERY_SYNTAX; }
                mark_last_child(b, last_child);
            }
            if negated.len > 0 { add_negated_fields(b, own, negated); }
            advance(s);
            return 0;
        }
        // A predicate adds no step.
        if child == b.steps.len { child -= 1; }
        if failed != 0 { return failed; }
        add_quantifiers(b.quantifiers, quantifiers, mark);
        last_child = child;
        anchored = false;
    }
}

recursive fn parse_field(b: QueryBuilder&, lang: const language::Language&, s: QueryStream&,
                         depth: i64, immediate: bool, in_alternation: bool) -> i64 {
    let first = b.steps.len;
    let at = s.at;
    let name = scan_identifier(s);
    skip_whitespace(s);
    if s.next != ':' { rewind(s, at); return QUERY_SYNTAX; }
    advance(s);
    skip_whitespace(s);
    let error = parse_pattern(b, lang, s, depth, immediate, in_alternation);
    if error != 0 { return if error == PARENT_DONE { QUERY_SYNTAX } else { error }; }
    let field = language::field_id_for_name(lang, name);
    if field == 0 { rewind(s, at); return QUERY_FIELD; }
    each_alternative(b, first) { step => step.field = field as u16; }
    0
}

// Visit a step and the later steps it can be replaced by.
fn each_alternative<F>(b: QueryBuilder&, first: i64) {
    var at = first;
    loop {
        F(&b.steps[at]);
        let next: i64 = b.steps[at].alternative;
        if next == NONE || next <= at || next >= b.steps.len { return; }
        at = next;
    }
}

// Read one pattern. Its capture quantifiers go to the end of b.quantifiers.
recursive fn parse_pattern(b: QueryBuilder&, lang: const language::Language&, s: QueryStream&,
                           depth: i64, immediate: bool, in_alternation: bool) -> i64 {
    if s.next == 0 { return QUERY_SYNTAX; }
    if s.next == ')' || s.next == ']' { return PARENT_DONE; }
    let first = b.steps.len;
    let quantifiers = b.quantifiers.len;
    if b.step_offsets.len == 0 || b.step_offsets[b.step_offsets.len - 1].step != first {
        b.step_offsets.push(StepOffset { byte: s.at as u32, step: first as u16 });
    }

    var error = 0;
    if s.next == '[' { error = parse_alternation(b, lang, s, depth, immediate); }
    else if s.next == '(' {
        advance(s);
        skip_whitespace(s);
        if s.next == '(' || s.next == '"' || s.next == '[' {
            error = parse_group(b, lang, s, depth, immediate, in_alternation);
        } else if s.next == '.' || s.next == '#' {
            advance(s);
            return parse_predicate(b, s);
        } else { error = parse_node(b, lang, s, depth, immediate, in_alternation); }
    } else if s.next == '_' {
        advance(s);
        b.steps.push(new_step(WILDCARD, depth, immediate));
    } else if s.next == '"' {
        let at = s.at;
        if !string_literal(s, b.literal) { return QUERY_SYNTAX; }
        let symbol = language::symbol_for_name(lang, b.literal, false);
        if symbol == 0 { rewind(s, at + 1); return QUERY_NODE_TYPE; }
        b.steps.push(new_step(symbol, depth, immediate));
    } else if at_identifier(s) { error = parse_field(b, lang, s, depth, immediate, in_alternation); }
    else { return QUERY_SYNTAX; }
    if error != 0 { return error; }
    skip_whitespace(s);

    var quantifier = QUANTIFIER_ONE;
    loop {
        if s.next == '+' { quantifier = quantifier_join(QUANTIFIER_ONE_OR_MORE, quantifier); }
        else if s.next == '*' { quantifier = quantifier_join(QUANTIFIER_ZERO_OR_MORE, quantifier); }
        else if s.next == '?' { quantifier = quantifier_join(QUANTIFIER_ZERO_OR_ONE, quantifier); }
        else if s.next == '@' {
            advance(s);
            if !at_identifier(s) { return QUERY_SYNTAX; }
            let id = intern(b.capture_names, b.text, scan_identifier(s));
            skip_whitespace(s);
            add_quantifier(b.quantifiers, quantifiers, id, QUANTIFIER_ONE);
            each_alternative(b, first) { step => add_capture(step, id); }
            continue;
        } else { break; }
        advance(s);
        skip_whitespace(s);
    }
    repeat(b, first, depth, quantifier, in_alternation);
    for i in quantifiers..b.quantifiers.len {
        b.quantifiers[i] = quantifier_mul(b.quantifiers[i], quantifier) as u8;
    }
    0
}

// Close a repetition with a step that jumps back to its start. An optional
// pattern gets an alternative that jumps behind it.
fn repeat(b: QueryBuilder&, first: i64, depth: i64, quantifier: i64, in_alternation: bool) {
    let optional = quantifier == QUANTIFIER_ZERO_OR_MORE || quantifier == QUANTIFIER_ZERO_OR_ONE;
    // Do not follow a link to the repeating step itself or beyond.
    let end = b.steps.len;
    if quantifier == QUANTIFIER_ONE_OR_MORE || quantifier == QUANTIFIER_ZERO_OR_MORE {
        var step = new_step(WILDCARD, depth, false);
        if in_alternation { set(step, STEP_IN_ALTERNATION); }
        set(step, STEP_PASS_THROUGH);
        step.alternative = first as u16;
        b.steps.push(step);
    }
    if !optional { return; }
    var at = first;
    loop {
        let next: i64 = b.steps[at].alternative;
        if next == NONE || next >= end { break; }
        at = next;
    }
    b.steps[at].alternative = b.steps.len as u16;
}

fn insert_pattern(b: QueryBuilder&, step: i64, pattern: i64, rooted: bool) {
    let symbol = b.steps[step].symbol;
    let q = view(b);
    var at, _ = search_patterns(q, symbol);
    // Keep earlier patterns first so that their matches start first.
    while at < b.pattern_map.len {
        let entry = b.pattern_map[at];
        if b.steps[entry.step].symbol != symbol || entry.pattern >= pattern { break; }
        at += 1;
    }
    insert_at(b.pattern_map, at, PatternEntry { step: step as u16, pattern: pattern as u16, rooted: rooted });
    if symbol == WILDCARD { b.wildcard_roots += 1; }
}

fn single_root(b: const QueryBuilder&, first: i64) -> bool {
    let depth = b.steps[first].depth;
    for i in first + 1..b.steps.len {
        if has(b.steps[i], STEP_DEAD_END) { break; }
        if b.steps[i].depth == depth { return false; }
    }
    depth == 0
}

// Enter each way a pattern can start into the pattern map. A wildcard root
// is skipped in favor of a known child. The cursor checks for the parent.
fn map_pattern(b: QueryBuilder&, pattern: i64, first: i64) {
    var at = first;
    var after_wildcard = NONE;
    loop {
        let root = b.steps[at];
        if root.symbol == WILDCARD && root.depth == 0 && root.field == 0 {
            let child = b.steps[at + 1];
            if child.symbol != WILDCARD && child.depth == 1 && !has(child, STEP_IMMEDIATE) {
                after_wildcard = root.alternative;
                at += 1;
            }
        }
        insert_pattern(b, at, pattern, single_root(b, at));
        if b.steps[at].alternative != NONE { at = b.steps[at].alternative; }
        else if after_wildcard != NONE {
            at = after_wildcard;
            after_wildcard = NONE;
        } else { return; }
    }
}

// A repeated branch of an alternation must not enter another branch after
// its first round. Loop back to a copy of its first step without the link.
fn separate_loops(b: QueryBuilder&, first: i64, end: i64) {
    for i in first..end {
        let step = b.steps[i];
        let target: i64 = step.alternative;
        if !has(step, STEP_PASS_THROUGH) || !has(step, STEP_IN_ALTERNATION) || target >= i { continue; }
        var copy = b.steps[target];
        if copy.alternative == NONE || copy.alternative <= target || copy.alternative >= end { continue; }
        b.steps[i].alternative = b.steps.len as u16;
        copy.alternative = NONE;
        b.steps.push(copy);
        var redirect = new_step(0, copy.depth, false);
        set(redirect, STEP_DEAD_END);
        redirect.alternative = (target + 1) as u16;
        b.steps.push(redirect);
    }
}

// Read every pattern of the source. Return an error kind and its offset.
fn parse_patterns(b: QueryBuilder&, lang: const language::Language&, source: const u8[:]) -> i64, i64 {
    var s = stream_new(source);
    skip_whitespace(s);
    while s.at < source.len {
        let index = b.patterns.len;
        let steps = b.steps.len;
        let predicates = b.predicates.len;
        let row = b.quantifiers.len;
        let start = s.at;
        var error = parse_pattern(b, lang, s, 0, false, false);
        b.steps.push(new_step(0, PATTERN_DONE, false));
        if error != 0 {
            return if error == PARENT_DONE { QUERY_SYNTAX } else { error }, s.at;
        }
        let end = b.steps.len;
        b.patterns.push(QueryPattern {
            steps: QuerySlice { offset: steps as u32, len: (end - steps) as u32 },
            predicates: QuerySlice { offset: predicates as u32, len: (b.predicates.len - predicates) as u32 },
            start_byte: start as u32, end_byte: s.at as u32, ..
        });
        b.quantifier_rows.push(QuerySlice { offset: row as u32, len: (b.quantifiers.len - row) as u32 });
        map_pattern(b, index, steps);
        separate_loops(b, steps, end - 1);
    }
    return 0, 0;
}
