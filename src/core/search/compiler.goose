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

recursive fn compile_sequence(p: Program&, head: i64, target: i64) -> i64 {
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
            continuation = compile_sequence(p,node.value,continuation);
            if node.group > 0 {
                continuation = emit(p, Op { kind: Kind.Save, value: node.group*2, next: continuation, .. });
            }
        } else if node.kind == Kind.Choice {
            var choice = node.value;
            var combined = -1;
            while choice >= 0 && p.error.len == 0 {
                let seq = p.nodes[choice];
                let arm = compile_sequence(p,seq.value,continuation);
                if combined < 0 { combined = arm; }
                else { combined = emit(p,branch(arm,combined,true)); }
                choice = seq.next;
            }
            continuation = combined;
        } else if node.kind == Kind.Repeat {
            let stop = continuation;
            if node.high < 0 {
                let loop_id = emit(p, Op { kind: Kind.Split, .. });
                if loop_id < 0 { return -1; }
                let body = compile_sequence(p,node.value,loop_id);
                p.ops[loop_id] = branch(body,stop,node.greedy);
                continuation = loop_id;
            } else {
                for _ in node.low..node.high {
                    if p.error.len > 0 { return -1; }
                    let body = compile_sequence(p,node.value,continuation);
                    continuation = emit(p,branch(body,stop,node.greedy));
                }
            }
            for _ in node.low {
                if p.error.len > 0 { return -1; }
                continuation = compile_sequence(p,node.value,continuation);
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

// Exact literal queries use Knuth–Morris–Pratt, including ASCII smart-case
// when no extended scalar can match (Kelvin sign and long s fold to k, s).
fn literal_plan(p: Program&) {
    var pc = p.entry;
    let flags = p.ops[pc].flags;
    let insensitive = (flags & IGNORE_CASE) != 0;
    while p.ops[pc].kind == Kind.Literal {
        let op = p.ops[pc];
        if flags != op.flags { break; }
        if insensitive && (op.value > 127 ||
           ((flags & ASCII) == 0 && (op.value == 'k' || op.value == 's'))) { break; }
        push_utf8(p.literal,op.value);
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

fn compile(p: Program&, src: const u8[:], smart_case: bool, crlf: bool, err: u8[>..]&) -> bool {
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
    let _ = add_group(p,"");
    var flags = MULTILINE;
    if smart_case && !has_uppercase(src) { flags |= IGNORE_CASE; }
    if crlf { flags |= CRLF; }
    let expression_id = expression(p,src,flags,0);
    if p.at != src.len { fail(p,"unopened group"); }
    if p.error.len == 0 {
        let accept = emit(p,Op { kind: Kind.Accept, .. });
        p.entry = compile_sequence(p,expression_id,accept);
    }
    if p.error.len > 0 { err.append(p.error); return false; }
    literal_plan(p);
    return true;
}
