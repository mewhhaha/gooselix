// Lower the parsed expression to a prioritized Thompson NFA. Split.next
// is always pursued before Split.value. This one ordering covers both
// greedy and lazy repetitions and preserves alternation preference.
namespace hxre;

import std;
import core.chars;
import core.search.classes;
import core.search.parser;
import core.search.program;

fn branch(preferred: i64, other: i64, greedy: bool) -> Op {
    if greedy { return Op { kind: Kind.Split, next: preferred, value: other, .. }; }
    return Op { kind: Kind.Split, next: other, value: preferred, .. };
}

recursive fn nullable(p: const Program&, seq: i64) -> bool {
    var id = seq;
    while id >= 0 {
        let n = p.nodes[id];
        if n.kind == Kind.Group {
            if !nullable(p,n.value) { return false; }
        } else if n.kind == Kind.Choice {
            var choice = n.value;
            while choice >= 0 && !nullable(p,p.nodes[choice].value) { choice = p.nodes[choice].next; }
            if choice < 0 { return false; }
        } else if n.kind == Kind.Repeat {
            if n.low > 0 && !nullable(p,n.value) { return false; }
        } else if n.kind != Kind.Look { return false; }
        id = n.next;
    }
    return true;
}

recursive fn compile_sequence(p: Program&, head: i64, target: i64, depth: i64 = 0) -> i64 {
    if depth > MAX_DEPTH*3 { fail(p,"pattern too deeply nested"); return -1; }
    var id = head;
    var continuation = target;
    while id >= 0 && p.error.len == 0 {
        p.work += 1;
        if p.work > MAX_NODES * 2 { fail(p,"compiled pattern too large"); return -1; }
        let node = p.nodes[id];
        if node.kind == Kind.Group {
            if node.group > 0 {
                continuation = emit(p, Op { kind: Kind.Save, value: node.group*2+1, next: continuation, .. });
            }
            continuation = compile_sequence(p,node.value,continuation,depth+1);
            if node.group > 0 {
                continuation = emit(p, Op { kind: Kind.Save, value: node.group*2, next: continuation, .. });
            }
        } else if node.kind == Kind.Choice {
            var choice = node.value;
            var combined = -1;
            while choice >= 0 && p.error.len == 0 {
                let seq = p.nodes[choice];
                let arm = compile_sequence(p,seq.value,continuation,depth+1);
                if combined < 0 { combined = arm; }
                else { combined = emit(p,branch(arm,combined,true)); }
                choice = seq.next;
            }
            continuation = combined;
        } else if node.kind == Kind.Repeat {
            let stop = continuation;
            var required = node.low;
            if node.high < 0 {
                let loop_id = emit(p, Op { kind: Kind.Split, .. });
                if loop_id < 0 { return -1; }
                let body = compile_sequence(p,node.value,loop_id,depth+1);
                if p.error.len > 0 { return -1; }
                p.ops[loop_id] = branch(body,stop,node.greedy);
                // Reuse the final mandatory copy as the loop body. A
                // separate optional entry for x* (= (x+)?) preserves
                // capture priority when x can accept the empty string.
                if required == 0 {
                    continuation = if nullable(p,node.value) { emit(p,branch(body,stop,node.greedy)) }
                                   else { loop_id };
                }
                else { continuation = body; required -= 1; }
            } else {
                for _ in node.low..node.high {
                    if p.error.len > 0 { return -1; }
                    let body = compile_sequence(p,node.value,continuation,depth+1);
                    continuation = emit(p,branch(body,stop,node.greedy));
                }
            }
            for _ in required {
                if p.error.len > 0 { return -1; }
                continuation = compile_sequence(p,node.value,continuation,depth+1);
            }
        } else {
            let value = if node.kind == Kind.Literal { fold(node.value,node.flags) } else { node.value };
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

// Exact literal queries use Knuth–Morris–Pratt. Unicode simple folding
// has just two non-ASCII inputs with ASCII equivalents (K and ſ).
fn literal_plan(p: Program&) {
    var pc = p.entry;
    let flags = p.ops[pc].flags;
    let insensitive = (flags & IGNORE_CASE) != 0;
    while p.ops[pc].kind == Kind.Literal {
        let op = p.ops[pc];
        if flags != op.flags { break; }
        if insensitive && op.value > 127 { break; }
        if insensitive && (flags & ASCII) == 0 && (op.value == 'k' || op.value == 's') {
            p.extended_fold = true;
        }
        if (op.flags & BYTE_MATCH) != 0 { p.literal.push(op.value as u8); }
        else { push_utf8(p.literal,op.value); }
        pc = op.next;
    }
    if p.ops[pc].kind != Kind.Accept || p.literal.len == 0 {
        p.literal.clear();
        return;
    }
    p.ascii_fold = insensitive;
    p.failures.push(0);
    var n = 0;
    for i in 1..p.literal.len {
        while n > 0 && p.literal[n] != p.literal[i] { n = p.failures[n - 1]; }
        if p.literal[n] == p.literal[i] { n += 1; }
        p.failures.push(n);
    }
}

fn leading_byte(ch: i64) -> i64 {
    if ch < 128 { return ch; }
    if ch < 2048 { return 0xC0 | (ch >> 6); }
    if ch < 65536 { return 0xE0 | (ch >> 12); }
    return 0xF0 | (ch >> 18);
}

// Before the first branch, every matching path must pass the same
// assertions and consume the same literal or character class. Reject
// impossible starting bytes without entering the NFA at each scalar.
fn start_plan(p: Program&) {
    var op = p.ops[p.entry];
    while op.kind == Kind.Save || op.kind == Kind.Look {
        if op.kind == Kind.Look && (op.value == BEGIN_LINE || op.value == BEGIN_TEXT) {
            p.anchored = true;
            p.multiline = op.value == BEGIN_LINE && (op.flags & MULTILINE) != 0;
            p.crlf = (op.flags & CRLF) != 0;
        }
        op = p.ops[op.next];
    }
    if op.kind == Kind.Literal {
        p.leading = [false;256];
        let first = if (op.flags & BYTE_MATCH) != 0 { op.value } else { leading_byte(op.value) };
        p.leading[first] = true;
        if (op.flags & IGNORE_CASE) != 0 {
            var other = next_fold(op.value);
            while other != op.value {
                if (op.flags & ASCII) == 0 || other < 128 { p.leading[leading_byte(other)] = true; }
                other = next_fold(other);
            }
        }
        p.filter_start = true;
    } else if op.kind == Kind.Class && p.members.len <= 64 {
        p.leading = [false;256];
        let limit = if (op.flags & BYTE_MATCH) != 0 { 256 } else { 128 };
        for ch in limit { p.leading[ch] = member_matches(p,op.value,ch,op.flags); }
        // Unicode classes can contain non-ASCII scalars. Leave those
        // candidates to the full evaluator, excluding continuation bytes.
        if (op.flags & ASCII) == 0 {
            for byte in 194..245 { p.leading[byte] = true; }
        }
        p.filter_start = true;
    }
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

fn compile(p: Program&, src: const u8[:], smart_case: bool, crlf: bool, err: u8[>..]&,
           workspace: bool = false) -> bool {
    p.at = 0;
    p.entry = 0;
    p.work = 0;
    p.nodes.clear();
    p.members.clear();
    p.ops.clear();
    p.names.clear();
    p.groups.clear();
    p.error.clear();
    p.literal.clear();
    p.failures.clear();
    p.ascii_fold = false;
    p.extended_fold = false;
    p.filter_start = false;
    p.workspace = workspace;
    p.byte_mode = false;
    p.anchored = false;
    let _ = add_group(p,"");
    var flags = MULTILINE;
    if smart_case && workspace { flags |= AUTO_CASE; }
    else if smart_case && !has_uppercase(src) { flags |= IGNORE_CASE; }
    if crlf { flags |= CRLF; }
    let expression_id = expression(p,src,flags,0);
    if p.at != src.len { fail(p,"unopened group"); }
    if p.error.len == 0 && smart_case && workspace {
        let insensitive = smart_literals(p);
        for &node in p.nodes {
            if (node.flags & AUTO_CASE) == 0 { continue; }
            node.flags &= ~AUTO_CASE;
            if insensitive { node.flags |= IGNORE_CASE; }
        }
    }
    if p.error.len == 0 {
        let accept = emit(p,Op { kind: Kind.Accept, .. });
        p.entry = compile_sequence(p,expression_id,accept);
    }
    if p.error.len > 0 { err.append(p.error); return false; }
    // A zero-count repetition removes all captures inside its operand.
    // Keep holes in the numbering but trim unused trailing groups.
    if p.groups.len > 1 {
        var groups = 1;
        for op in p.ops { if op.kind == Kind.Save { groups = max(groups,op.value/2+1); } }
        p.groups.pop_n(p.groups.len-groups);
    }
    if workspace {
        for op in p.ops { if (op.flags & BYTE_MATCH) != 0 { p.byte_mode = true; break; } }
    }
    literal_plan(p);
    if p.literal.len == 0 { start_plan(p); }
    return true;
}
