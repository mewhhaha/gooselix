// Lower the parsed expression to a prioritized Thompson NFA. Split.next
// is always pursued before Split.value. This one ordering covers both
// greedy and lazy repetitions and preserves alternation preference.
namespace hxre;

import std;
import core.chars;
import core.search.classes;
import core.search.literal;
import core.search.parser;
import core.search.program;
import core.search.size;

fn branch(preferred: i64, other: i64, greedy: bool) -> Op {
    if greedy { return Op { kind: Kind.Split, next: preferred, value: other, .. }; }
    return Op { kind: Kind.Split, next: other, value: preferred, .. };
}

recursive fn nullable(p: const Program&, seq: i64) -> bool {
    var id = seq;
    while id >= 0 {
        let n = p.nodes[id];
        if n.kind == Kind.Group {
            if !nullable(p, n.value) { return false; }
        } else if n.kind == Kind.Choice {
            var choice = n.value;
            while choice >= 0 && !nullable(p, p.nodes[choice].value) { choice = p.nodes[choice].next; }
            if choice < 0 { return false; }
        } else if n.kind == Kind.Repeat {
            if n.low > 0 && !nullable(p, n.value) { return false; }
        } else if n.kind != Kind.Look { return false; }
        id = n.next;
    }
    return true;
}

recursive fn compile_sequence(p: Program&, head: i64, target: i64, depth: i64 = 0) -> i64 {
    if depth > MAX_DEPTH*3 { fail(p, "pattern too deeply nested"); return -1; }
    var id = head;
    var continuation = target;
    while id >= 0 && p.error.len == 0 {
        p.work += 1;
        if p.work > 20*MAX_STATES { fail_size(p); return -1; }
        let node = p.nodes[id];
        if node.kind == Kind.Group {
            if node.group > 0 {
                continuation = emit(p, Op { kind: Kind.Save, value: node.group*2+1, next: continuation, .. });
            }
            continuation = compile_sequence(p, node.value, continuation, depth+1);
            if node.group > 0 {
                continuation = emit(p, Op { kind: Kind.Save, value: node.group*2, next: continuation, .. });
            }
        } else if node.kind == Kind.Choice {
            var choice = node.value;
            var combined = -1;
            while choice >= 0 && p.error.len == 0 {
                let seq = p.nodes[choice];
                let arm = compile_sequence(p, seq.value, continuation, depth+1);
                if combined < 0 { combined = arm; }
                else { combined = emit(p, branch(arm, combined, true)); }
                choice = seq.next;
            }
            continuation = combined;
        } else if node.kind == Kind.Repeat {
            let stop = continuation;
            var required = node.low;
            if node.high < 0 {
                let loop_id = emit(p, Op { kind: Kind.Split, .. });
                if loop_id < 0 { return -1; }
                let body = compile_sequence(p, node.value, loop_id, depth+1);
                if p.error.len > 0 { return -1; }
                p.ops[loop_id] = branch(body, stop, node.greedy);
                // Reuse the final mandatory copy as the loop body. A
                // separate optional entry for x* (= (x+)?) preserves
                // capture priority when x can accept the empty string.
                if required == 0 {
                    continuation = loop_id;
                    if nullable(p, node.value) {
                        continuation = emit(p, branch(body, stop, node.greedy));
                    }
                }
                else { continuation = body; required -= 1; }
            } else {
                for _ in node.low..node.high {
                    if p.error.len > 0 { return -1; }
                    let body = compile_sequence(p, node.value, continuation, depth+1);
                    continuation = emit(p, branch(body, stop, node.greedy));
                }
            }
            for _ in required {
                if p.error.len > 0 { return -1; }
                continuation = compile_sequence(p, node.value, continuation, depth+1);
            }
        } else {
            // Only build end-window metadata for patterns that can use it.
            if node.kind == Kind.Look && (node.value == END_TEXT ||
                (node.value == END_LINE && (node.flags & MULTILINE) == 0)) { p.end_window = 0; }
            let value = if node.kind == Kind.Literal { fold(node.value, node.flags) } else { node.value };
            continuation = emit(p, Op { kind: node.kind, value: value, next: continuation, flags: node.flags });
        }
        id = node.next;
    }
    return continuation;
}

fn has_uppercase(text: const u8[:]) -> bool {
    var at = 0;
    while at < text.len {
        let c, next = hx::decode_char(text, at);
        if hx::char_is_uppercase(c) { return true; }
        at = next;
    }
    return false;
}

// A single scalar predicate, possibly repeated and anchored on either
// side, needs just one active window rather than a thread per repetition.
// Walk through nested parentheses, tracking which groups lie inside the
// quantifier. Assertions within the repeated body still require the NFA.
fn run_plan(p: Program&, expression: i64) -> bool {
    var id = expression;
    var run = Run {};
    var group = 1;
    while id >= 0 {
        let item = p.nodes[id];
        if item.kind == Kind.Look {
            if run.last_group >= 0 || run.after >= 0 { return false; }
            run.after = item.value;
            run.after_flags = item.flags;
            id = item.next;
            continue;
        }
        if item.next >= 0 {
            let first = p.nodes[item.next];
            if run.last_group >= 0 || run.before >= 0 ||
               first.kind != Kind.Look || first.next >= 0 { return false; }
            run.before = first.value;
            run.before_flags = first.flags;
        }
        if item.kind == Kind.Group {
            if item.group > 0 {
                if item.group != group { return false; }
                group += 1;
            }
        } else if item.kind == Kind.Repeat {
            if run.last_group >= 0 || item.high == 0 { return false; }
            run.low = item.low;
            run.high = item.high;
            run.greedy = item.greedy;
            run.last_group = group;
        } else {
            if group != p.groups.len || (item.kind != Kind.Literal &&
               item.kind != Kind.Class && item.kind != Kind.Dot) { return false; }
            for op, i in p.ops {
                if op.kind == item.kind {
                    run.atom = i;
                    p.run = run;
                    return true;
                }
            }
            return false;
        }
        id = item.value;
    }
    false
}

fn same_atom(p: const Program&, a: Op, b: Op) -> bool {
    if a.kind != b.kind || a.flags != b.flags { return false; }
    if a.value == b.value { return true; }
    if a.kind != Kind.Class { return false; }
    let left = p.sets[a.value];
    let right = p.sets[b.value];
    return p.ranges[left.first..left.past] == p.ranges[right.first..right.past];
}

// Fixed blocks such as ((.{2}){8}) have one path through the program.
fn fixed_run_plan(p: Program&) {
    var run = Run {};
    var pc = p.entry;
    var count = 0;
    while p.ops[pc].kind != Kind.Accept {
        let op = p.ops[pc];
        if op.kind == Kind.Look {
            if count == 0 && run.before < 0 {
                run.before = op.value;
                run.before_flags = op.flags;
            } else if count > 0 && run.after < 0 {
                run.after = op.value;
                run.after_flags = op.flags;
            } else { return; }
        } else if op.kind != Kind.Save {
            if run.after >= 0 { return; }
            if op.kind != Kind.Literal && op.kind != Kind.Class && op.kind != Kind.Dot { return; }
            if count == 0 { run.atom = pc; }
            else if !same_atom(p, p.ops[run.atom], op) { return; }
            count += 1;
        }
        pc = op.next;
    }
    if count == 0 { return; }
    run.low = count;
    run.high = count;
    p.run = run;
}

// The table also handles large classes. For one or two possible
// starts, keep a copy of each byte in all eight lanes of a word.
fn mark_start(p: Program&, b: i64) {
    if p.leading[b] { return; }
    p.leading[b] = true;
    if p.prefix_filter.count < 2 {
        p.prefix_filter.words[p.prefix_filter.count] = (b as u64)*0x0101010101010101;
    }
    p.prefix_filter.count += 1;
}

// The low six bits of each possible following byte form a small filter.
// A collision can only make us try a full match at an extra position.
fn following_bytes(p: const Program&, op: Op, ch: i64) -> u64 {
    if (op.flags & BYTE_MATCH) == 0 && ch >= 128 {
        let shift = 6*(scalar_size(ch)-2);
        return (1 as u64) << ((ch >> shift)&63);
    }
    let next = p.ops[op.next];
    if next.kind != Kind.Literal { return ANY_BYTE; }
    var mask: u64 = 0;
    var other = next.value;
    loop {
        let b = if (next.flags & BYTE_MATCH) != 0 { other } else { leading_byte(other) };
        mask |= (1 as u64) << (b&63);
        if (next.flags & IGNORE_CASE) == 0 { break; }
        other = next_fold(other);
        if other == next.value { break; }
    }
    mask
}

fn add_leading(p: Program&, op: Op) {
    var ch = op.value;
    loop {
        if ch == op.value || (op.flags & ASCII) == 0 || ch < 128 {
            mark_start(p, if (op.flags & BYTE_MATCH) != 0 { ch } else { leading_byte(ch) });
            if p.prefix_filter.following != ANY_BYTE {
                p.prefix_filter.following |= following_bytes(p, op, ch);
            }
        }
        if (op.flags & IGNORE_CASE) == 0 { break; }
        ch = next_fold(ch);
        if ch == op.value { break; }
    }
}

// Instructions are emitted continuation first. A split that jumps to
// a later instruction is a loop entry. Its exit is the shortest path.
// A lower bound in bytes avoids launching a new candidate on every
// character of an input shorter than a long mandatory prefix.
fn minimum_bytes(p: const Program&) -> i64 {
    var widths: i64[>..] = [];
    for op, i in p.ops {
        if op.kind == Kind.Accept { widths.push(0); }
        else if op.kind == Kind.Split {
            if op.next >= i { widths.push(widths[op.value]); }
            else if op.value >= i { widths.push(widths[op.next]); }
            else { widths.push(min(widths[op.next], widths[op.value])); }
        } else {
            var width = widths[op.next];
            if op.kind == Kind.Class {
                let set = p.sets[op.value];
                width += if set.first < set.past && (op.flags & BYTE_MATCH) == 0 {
                    scalar_size(p.ranges[set.first].low)
                } else { 1 };
            } else if op.kind == Kind.Dot { width += 1; }
            else if op.kind == Kind.Literal {
                width += if (op.flags & (IGNORE_CASE|BYTE_MATCH)) == 0 { scalar_size(op.value) } else { 1 };
            }
            widths.push(width);
        }
    }
    return widths[p.entry];
}

// Away from byte zero, an absolute start assertion cannot succeed.
// An absolute end assertion fixes the current position. Walk the emitted
// continuations backwards to bound the number of bytes before such an
// assertion. A loop or any unanchored alternative disables the shortcut.
fn end_window(p: const Program&) -> i64 {
    var widths: i32[>..] = [];
    for op, i in p.ops {
        var width: i32 = -1;
        if op.kind == Kind.Look && (op.value == BEGIN_TEXT || op.value == END_TEXT ||
            ((op.flags & MULTILINE) == 0 && (op.value == BEGIN_LINE || op.value == END_LINE))) {
            width = 0;
        } else if op.kind == Kind.Split {
            if op.next < i && op.value < i && widths[op.next] >= 0 && widths[op.value] >= 0 {
                width = max(widths[op.next], widths[op.value]);
            }
        } else if op.kind != Kind.Accept {
            width = widths[op.next];
            if width >= 0 && op.kind != Kind.Save && op.kind != Kind.Look {
                // Even a folded literal may match a four-byte scalar.
                width += if (op.flags & BYTE_MATCH) != 0 { 1 } else { 4 };
            }
        }
        widths.push(width);
    }
    return widths[p.entry];
}

// An empty path or a dot can start at any position. A literal and a
// bracketed class each contribute a finite set of possible initial bytes.
fn initial_bytes(p: Program&, op: Op) -> bool {
    if op.kind == Kind.Literal {
        add_leading(p, op);
    } else if op.kind == Kind.Class {
        p.prefix_filter.following = ANY_BYTE;
        let set = p.sets[op.value];
        let byte = (op.flags & BYTE_MATCH) != 0;
        for span in p.ranges[set.first..set.past] {
            let first = if byte { span.low } else { leading_byte(span.low) };
            let last = if byte { span.high-1 } else { leading_byte(span.high-1) };
            for i in first..last+1 { mark_start(p, i); }
        }
    } else { return false; }
    true
}

// Walk only transitions that do not consume input. Visiting a state at
// most once handles cycles through nullable repeats. Every branch must
// have a known first byte before the matcher can skip over any input.
fn branched_start(p: Program&, entry: i64) -> bool {
    var seen: bool[>..] = [];
    var pending: i32[>..] = [];
    seen.resize(p.ops.len, false);
    var pc = entry;
    loop {
        if !seen[pc] {
            seen[pc] = true;
            let op = p.ops[pc];
            if op.kind == Kind.Split { pending.push(op.value as i32); }
            if op.kind == Kind.Split || op.kind == Kind.Look || op.kind == Kind.Save {
                pc = op.next;
                continue;
            }
            if !initial_bytes(p, op) { return false; }
        }
        if pending.len == 0 { return true; }
        pc = pending.pop() as i64;
    }
}

fn start_plan(p: Program&) {
    var pc = p.entry;
    var op = p.ops[pc];
    while op.kind == Kind.Save || op.kind == Kind.Look {
        if op.kind == Kind.Look && (op.value == BEGIN_LINE || op.value == BEGIN_TEXT) {
            p.anchored = true;
            p.multiline = op.value == BEGIN_LINE && (op.flags & MULTILINE) != 0;
            p.crlf = (op.flags & CRLF) != 0;
        }
        pc = op.next;
        op = p.ops[pc];
    }
    p.leading = [false;256];
    p.filter_start = if op.kind == Kind.Split { branched_start(p, pc) } else { initial_bytes(p, op) };
}

// grep-regex/src/ast.rs inspects literal scalars and both ends of each
// character range. Flags, group names, escapes and property names do
// not contribute uppercase letters. A literal-free query stays sensitive.
fn smart_literals(p: const Program&) -> bool {
    var literal = false;
    for node in p.nodes {
        if node.kind != Kind.Literal { continue; }
        if hx::char_is_uppercase(node.value) { return false; }
        literal = true;
    }
    for item in p.members {
        if item.kind != Test.Range || item.b < item.a { continue; }
        if hx::char_is_uppercase(item.a) || hx::char_is_uppercase(item.b) { return false; }
        literal = true;
    }
    return literal;
}

var programs = 0;

fn compile(p: Program&, src: const u8[:], smart_case: bool, crlf: bool, err: u8[>..]&,
           workspace: bool = false, multiline: bool = true) -> bool {
    p.id = programs;
    programs += 1;
    p.at = 0;
    p.run = Run {};
    p.entry = 0;
    p.work = 0;
    p.min_bytes = 0;
    p.end_window = -1;
    p.nodes.clear();
    p.members.clear();
    p.ranges.clear();
    p.sets.clear();
    p.ops.clear();
    p.names.clear();
    p.groups.clear();
    p.name_slots.clear();
    p.named = 0;
    p.error.clear();
    p.size_error = false;
    p.literal.clear();
    p.literal_folds.clear();
    p.needles.clear();
    p.exact = false;
    p.filter_start = false;
    p.prefix_filter = PrefixFilter {};
    p.workspace = workspace;
    p.byte_mode = false;
    p.anchored = false;
    let _ = add_group(p, "");
    var flags = if multiline { MULTILINE } else { 0 };
    if smart_case && workspace { flags |= AUTO_CASE; }
    else if smart_case && !has_uppercase(src) { flags |= IGNORE_CASE; }
    if crlf { flags |= CRLF; }
    let expression_id, nesting, _ = expression(p, src, flags, 0);
    if p.at != src.len { fail(p, "unopened group"); }
    if nesting > MAX_DEPTH { fail(p, "pattern too deeply nested"); }
    if p.error.len == 0 && smart_case && workspace {
        let insensitive = smart_literals(p);
        for &node in p.nodes {
            if (node.flags & AUTO_CASE) == 0 { continue; }
            node.flags &= ~AUTO_CASE;
            if insensitive { node.flags |= IGNORE_CASE; }
        }
    }
    if p.error.len == 0 {
        // Ordinary short expressions do not justify allocating a table.
        if p.members.len >= 64 { share_classes(p, src); }
        if !pattern_fits(p, expression_id) { fail_size(p); }
    }
    if p.error.len == 0 {
        let accept = emit(p, Op { kind: Kind.Accept, .. });
        p.entry = compile_sequence(p, expression_id, accept);
    }
    if p.error.len > 0 { err.append(p.error); return false; }
    // A zero-count repetition removes all captures inside its operand.
    // Keep holes in the numbering but trim unused trailing groups.
    if p.groups.len > 1 {
        var groups = 1;
        for op in p.ops { if op.kind == Kind.Save { groups = max(groups, op.value/2+1); } }
        p.groups.pop_n(p.groups.len-groups);
    }
    if workspace {
        for op in p.ops { if (op.flags & BYTE_MATCH) != 0 { p.byte_mode = true; break; } }
    }
    if p.members.len > 0 && !compile_classes(p) { err.append(p.error); return false; }
    if !run_plan(p, expression_id) { fixed_run_plan(p); }
    if p.run.atom < 0 && p.ops.len > 16 { p.min_bytes = minimum_bytes(p); }
    if p.end_window == 0 { p.end_window = end_window(p); }
    start_plan(p);
    literal_plan(p, expression_id);
    return true;
}
