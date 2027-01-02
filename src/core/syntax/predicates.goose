// Interpret TSQuery predicate steps after the native tree walk. Matches stay
// in cursor order, but are linked by pattern so each regular expression is
// compiled only once per query, independent of how many nodes it matches.
namespace ts;
import std;
import core.syntax;
import core.line_ending;
import platform.linux;
import core.syntax.query;
import core.syntax.transport;
import core.search.matcher;
import core.search.compiler;

// The steps of a predicate are its name and arguments. Each predicate has an
// end, and the worker sends the kinds as numbers in this order.
enum StepKind { End, Capture, Text }
struct Step { kind: StepKind, id: i64 = -1, text: const u8[:] = "" }

enum Operation { Equal, Match, OneOf, OtherKind, SameLine, OneLine, Set, Is, IsNot }

// Kind is the only kind of query with this operator, and Nodes stands for any.
// Arguments: a capture, a string or either one, then an optional string or any
// number of strings. With `any` one node is both enough and necessary.
struct Operator {
    name: const u8[:], arguments: const u8[:], operation: Operation,
    negated: bool = false, any: bool = false, kind: Kind = Kind.Nodes,
}

let OPERATORS = [
    Operator { name: "eq?", arguments: "c.", operation: Operation.Equal, .. },
    Operator { name: "not-eq?", arguments: "c.", operation: Operation.Equal, negated: true, .. },
    Operator { name: "any-eq?", arguments: "c.", operation: Operation.Equal, any: true, .. },
    // tree-house reads it as any-eq?.
    Operator { name: "any-not-eq?", arguments: "c.", operation: Operation.Equal, any: true, .. },
    Operator { name: "match?", arguments: "cs", operation: Operation.Match, .. },
    Operator { name: "not-match?", arguments: "cs", operation: Operation.Match, negated: true, .. },
    Operator { name: "any-match?", arguments: "cs", operation: Operation.Match, any: true, .. },
    Operator { name: "any-not-match?", arguments: "cs", operation: Operation.Match, negated: true, any: true, .. },
    Operator { name: "any-of?", arguments: "c*", operation: Operation.OneOf, any: true, .. },
    Operator { name: "not-any-of?", arguments: "c*", operation: Operation.OneOf, negated: true, any: true, .. },
    Operator { name: "set!", arguments: "s?", operation: Operation.Set, .. },
    Operator { name: "is?", arguments: "s?", operation: Operation.Is, .. },
    Operator { name: "is-not?", arguments: "s?", operation: Operation.IsNot, .. },
    Operator { name: "not-kind-eq?", arguments: "cs", operation: Operation.OtherKind, kind: Kind.Indents, .. },
    Operator { name: "same-line?", arguments: "cc", operation: Operation.SameLine, kind: Kind.Indents, .. },
    Operator { name: "not-same-line?", arguments: "cc", operation: Operation.SameLine, negated: true, kind: Kind.Indents, .. },
    Operator { name: "one-line?", arguments: "c", operation: Operation.OneLine, kind: Kind.Indents, .. },
    Operator { name: "not-one-line?", arguments: "c", operation: Operation.OneLine, negated: true, kind: Kind.Indents, .. },
];

fn operator_named(name: const u8[:], kind: Kind) -> const Operator? {
    for &o in OPERATORS { if o.name == name && (o.kind == Kind.Nodes || o.kind == kind) { return o; } }
    null
}

struct RawCapture {
    id: i64, start: i64, end: i64, kind: const u8[:], subtree: i64 = 1,
    child_first: i64, child_end: i64,
    parent_start: i64 = 0, parent_subtree: i64 = -1,
}
struct Group {
    pattern: i64, first: i64, past: i64, next: i64, keep: bool = true,
}
struct Pattern {
    first: i64, past: i64, tail: i64 = -1,
    injection: i64 = -1, header: bool = false, inherit: bool = true,
    combined: bool = false, include_children: bool = false, include_unnamed: bool = false,
    negative_local: bool = false,
}

fn is_one_of(word: const u8[:], args: const Step[:]) -> bool {
    for arg in args { if word == arg.text { return true; } }
    false
}

fn has_break(text: const u8[:], first: i64, past: i64) -> bool { find(text[first..past], "\n") >= 0 }

// Capture i itself, or the next one with the same name, or the end.
fn next_operand(raw: const RawCapture[:], group: const Group&, id: i64, i: i64) -> i64 {
    var at = i;
    while at < group.past && raw[at].id != id { at += 1; }
    at
}

// Compare the nodes of two captures pairwise. Every node needs a partner,
// but tree-house overlooks a single surplus node of the first capture.
fn equal_operands(text: const u8[:], raw: const RawCapture[:], group: const Group&,
                  a: i64, b: i64, negated: bool, any: bool) -> bool {
    var i = next_operand(raw, group, a, group.first);
    var j = next_operand(raw, group, b, group.first);
    while i < group.past && j < group.past {
        let equal = text[raw[i].start..raw[i].end] == text[raw[j].start..raw[j].end];
        if (equal != negated) == any { return any; }
        i = next_operand(raw, group, a, i+1);
        j = next_operand(raw, group, b, j+1);
    }
    if any || j < group.past { return false; }
    i == group.past || next_operand(raw, group, a, i+1) == group.past
}

fn same_line(text: const u8[:], a: const RawCapture&, b: const RawCapture&, newline: i64) -> bool {
    let first = min(a.start, b.start);
    let last = max(a.start, b.start);
    !(first < newline && newline <= last) && !has_break(text, first, last)
}

// The predicates of tree-house. They test the text of every node with the
// first capture.
fn text_predicate(text: const u8[:], raw: const RawCapture[:], group: const Group&, op: const Operator&,
                  args: const Step[:], regex: const hxre::Program&, machine: hxre::Machine&) -> bool {
    if args.len == 2 && args[1].kind == StepKind.Capture {
        return equal_operands(text, raw, group, args[0].id, args[1].id, op.negated, op.any);
    }
    for c in raw[group.first..group.past] {
        if c.id != args[0].id { continue; }
        let word = text[c.start..c.end];
        let found = if op.operation == Operation.Match { hxre::find_match(regex, machine, word, 0, word.len, false).start >= 0 }
            else { is_one_of(word, args[1..]) };
        if (found != op.negated) == op.any { return op.any; }
    }
    !op.any
}

// The predicates of indent queries only look at the first node of a
// capture. They observe a hypothetical line break at `newline` before the
// editor has inserted it into the source document.
fn holds(text: const u8[:], raw: const RawCapture[:], group: const Group&, op: const Operator&, args: const Step[:],
         regex: const hxre::Program&, machine: hxre::Machine&, newline: i64) -> bool {
    match op.operation {
        Equal, Match, OneOf => text_predicate(text, raw, group, op, args, regex, machine),
        OtherKind => {
            let i = next_operand(raw, group, args[0].id, group.first);
            i == group.past || raw[i].kind != args[1].text
        },
        OneLine => {
            let i = next_operand(raw, group, args[0].id, group.first);
            if i == group.past { return false; }
            let c .= raw[i];
            ((c.start < newline && newline < c.end) || has_break(text, c.start, c.end)) == op.negated
        },
        SameLine => {
            let a = next_operand(raw, group, args[0].id, group.first);
            let b = next_operand(raw, group, args[1].id, group.first);
            a < group.past && b < group.past && same_line(text, raw[a], raw[b], newline) != op.negated
        },
        Set, Is, IsNot => true,
    }
}

fn set_property(pattern: Pattern&, key: const u8[:], value: const u8[:]) {
    if key == "injection.combined" { pattern.combined = true; }
    else if key == "injection.include-children" || key == "rainbow.include-children" { pattern.include_children = true; }
    else if key == "injection.include-unnamed-children" { pattern.include_unnamed = true; }
    else if key == "injection.language" { pattern.injection = syntax::language_id(value); }
    else if key == "scope" { pattern.header = value == "header"; }
    else if key == "local.scope-inherits" { pattern.inherit = value == "true"; }
}

// Call the block with the name and the arguments of each predicate.
fn each_predicate<F>(pattern: const Pattern&, steps: const Step[:]) {
    var first = pattern.first;
    for i in pattern.first..pattern.past {
        if steps[i].kind != StepKind.End { continue; }
        if first < i { F(steps[first].text, steps[first+1..i]); }
        first = i+1;
    }
}

fn apply_predicates(text: const u8[:], raw: const RawCapture[:], groups: Group[:],
                    patterns: Pattern[:], steps: const Step[:], kind: Kind, newline: i64) {
    var regex = hxre::Program {};
    var machine = hxre::Machine {};
    var error: u8[>..] = [];
    for &pattern in patterns {
        if pattern.tail < 0 { continue; }
        each_predicate(pattern, steps) { name, args =>
            let op = operator_named(name, kind);
            if op && args.len > 0 {
                match op.operation {
                    Set => set_property(pattern, args[0].text, if args.len > 1 { args[1].text } else { "" }),
                    IsNot => { pattern.negative_local = pattern.negative_local || args[0].text == "local"; },
                    Is => {},
                    _ => {
                        if op.operation == Operation.Match && args.len >= 2 {
                            error.clear();
                            let _ = hxre::compile(regex, args[1].text, false, false, error, false, false);
                        }
                        var item = pattern.tail;
                        while item >= 0 {
                            let group .= groups[item];
                            group.keep = group.keep && holds(text, raw, group, op, args, regex, machine, newline);
                            item = group.next;
                        }
                    },
                }
            }
        };
    }
}

fn metadata(r: Read&, names: const u8[:][>..]&, patterns: Pattern[>..]&, steps: Step[>..]&) -> bool {
    let step_limit = unix::document_limit()/32;
    let count = number(r);
    if count > 65536 { return false; }
    for _ in count {
        names.push(bytes(r));
        if r.failed { return false; }
    }
    let total = number(r);
    if total > 65536 { return false; }
    for _ in total {
        let first = steps.len;
        let n = number(r);
        if n > 65536 || n > step_limit-steps.len { return false; }
        for _ in n {
            match number(r) {
                0 => { steps.push(Step { kind: StepKind.End, .. }); },
                1 => { steps.push(Step { kind: StepKind.Capture, id: number(r), .. }); },
                2 => { steps.push(Step { kind: StepKind.Text, text: bytes(r), .. }); },
                _ => { return false; },
            }
            if r.failed { return false; }
        }
        patterns.push(Pattern { first: first, past: steps.len, .. });
    }
    !r.failed
}

fn matches(text: const u8[:], names: const u8[:][>..]&, patterns: Pattern[>..]&,
           raw: RawCapture[>..]&, groups: Group[>..]&, order: i64[>..]&,
           kind: Kind, base: i64, newline: i64 = -1) -> bool {
    let parents = kind == Kind.Rainbows;
    let ranked = kind == Kind.Highlights || parents;
    children.clear();
    var steps: Step[>..] = [];
    var r = Read {};
    if !metadata(r, names, patterns, steps) { return false; }
    // RawCapture contains a borrowed kind slice, so bytes_of cannot be
    // applied to it. Budget eleven 64-bit words per raw record.
    let budget = unix::document_limit();
    let raw_limit = min(300000, budget/88);
    let group_limit = min(300000, budget/56);
    let span = [Span { .. }];
    let child_limit = budget/bytes_of(span).len;
    while r.at < reply.len {
        let id = number(r);
        let descriptor = number(r);
        var count = descriptor;
        if ranked {
            // Store cursor order separately so a quantified capture list
            // and its predicates need to be decoded and evaluated once.
            count = descriptor & 65535;
            let selected = descriptor >> 16;
            if order.len >= 300000 || r.failed { return false; }
            if (id & 0x80000000) != 0 {
                let prior = id & 0x7fffffff;
                if count != 0 || prior >= groups.len || selected >= groups[prior].past-groups[prior].first {
                    return false;
                }
                order.push((prior << 16) | selected);
                continue;
            }
            if selected >= count { return false; }
            order.push((groups.len << 16) | selected);
        }
        if id >= patterns.len || count > 65535 || groups.len >= group_limit || raw.len+count > raw_limit { return false; }
        let first = raw.len;
        for _ in count {
            var item = RawCapture { id: number(r), start: number(r), end: number(r),
                                    kind: bytes(r), subtree: number(r),
                                    child_first: children.len, child_end: children.len, .. };
            if parents {
                item.parent_start = number(r)+base;
                item.parent_subtree = number(r);
            }
            if kind == Kind.Injections {
                let length = number(r);
                if length > 1000000 || length > child_limit-children.len { return false; }
                for _ in length {
                    let child = Span { start: number(r) + base, end: number(r) + base, named: number(r) != 0, .. };
                    if r.failed || child.start > child.end || child.end > base + text.len { return false; }
                    children.push(child);
                }
                item.child_end = children.len;
            }
            if r.failed || item.id >= names.len || item.start > item.end || item.end > text.len { return false; }
            raw.push(item);
        }
        groups.push(Group { pattern: id, first: first, past: raw.len, next: patterns[id].tail, .. });
        patterns[id].tail = groups.len - 1;
    }
    if r.failed { return false; }
    apply_predicates(text, raw, groups, patterns, steps, kind, newline);
    true
}
