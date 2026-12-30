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
        if p.work > MAX_NODES * 2 { fail_size(p); return -1; }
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

// regex-automata's two Thompson builders have separate 10 MiB limits.
// A forward sparse state costs 32 bytes plus 8 per transition. Reverse
// Unicode classes use a union, an exit and a byte state per shared UTF-8
// prefix. Simple-fold classes have at most four scalar members.
inline fn scalar_size(ch: i64) -> i64 {
    if ch < 128 { return 1; }
    if ch < 2048 { return 2; }
    if ch < 65536 { return 3; }
    return 4;
}

fn literal_cost(ch: i64, flags: i64) -> i64, i64 {
    let literal = 32*scalar_size(ch);
    if (flags & IGNORE_CASE) == 0 { return literal,literal; }
    if ch < 128 {
        if ch < 'a' || ch > 'z' { return literal,literal; }
        if (flags & ASCII) == 0 {
            if ch == 'k' { return 168,236; }
            if ch == 's' { return 128,204; }
        }
        return 80,80;
    }
    if (flags & ASCII) != 0 || next_fold(ch) == ch { return literal,literal; }
    var ranges = 1;
    var edges = scalar_size(ch);
    var prev = ch;
    // fold() chose the lowest non-ASCII member. next_fold visits the
    // equivalence class in ascending order, wrapping at its last member.
    var item = next_fold(ch);
    while item != ch {
        let width = scalar_size(item);
        let diff = prev^item;
        if item != prev+1 || diff >= 64 {
            ranges += 1;
            var bytes = width;
            if scalar_size(prev) == width {
                while bytes > 1 && (diff >> (6*(bytes-1))) == 0 { bytes -= 1; }
            }
            edges += bytes;
        }
        prev = item;
        item = next_fold(item);
    }
    return 64+40*edges-32*ranges,64+32*edges+4*ranges;
}

fn literal_fits(p: const Program&, flags: i64) -> bool {
    if p.workspace || p.ops.len <= 16384 { return true; }
    var forward = 208;
    var reverse = 144;
    var last = -1;
    var f = 0;
    var r = 0;
    for op in p.ops {
        if op.kind == Kind.Accept { continue; }
        if op.kind == Kind.Look { forward += 32; reverse += 32; continue; }
        if op.value != last {
            last = op.value;
            f,r = literal_cost(last,flags);
        }
        forward += f;
        reverse += r;
        if forward > NFA_LIMIT || reverse > NFA_LIMIT { return false; }
    }
    return true;
}

fn failure_links<T>(pattern: const T[:], failures: i64[>..]&) {
    failures.push(0);
    var n = 0;
    for i in 1..pattern.len {
        while n > 0 && pattern[n] != pattern[i] { n = failures[n-1]; }
        if pattern[n] == pattern[i] { n += 1; }
        failures.push(n);
    }
}

// Use Knuth–Morris–Pratt for a uniform literal with optional word
// boundaries. Unicode-insensitive patterns may match scalars with
// different UTF-8 lengths. Preserve a scalar plan for those searches.
fn literal_plan(p: Program&) -> bool {
    var pc = p.entry;
    let initial = p.ops[pc];
    var boundaries = 0;
    if initial.kind == Kind.Look && initial.value == BOUNDARY {
        boundaries = 1;
        pc = initial.next;
    }
    let first = pc;
    if p.ops[pc].kind != Kind.Literal { return false; }
    let flags = p.ops[pc].flags;
    if boundaries != 0 && (flags & ASCII) != (initial.flags & ASCII) { return false; }
    let unicode_fold = (flags & (IGNORE_CASE|ASCII)) == IGNORE_CASE;
    var scalar = false;
    var special = false;
    while p.ops[pc].kind == Kind.Literal {
        let op = p.ops[pc];
        if flags != op.flags { return false; }
        if unicode_fold {
            if op.value > 127 { scalar = true; }
            // Only Kelvin sign and long s have non-ASCII encodings
            // that fold to ASCII with Unicode simple case folding.
            if op.value == 'k' || op.value == 's' { special = true; }
        }
        pc = op.next;
    }
    let last = p.ops[pc];
    if last.kind == Kind.Look && last.value == BOUNDARY && (flags & ASCII) == (last.flags & ASCII) {
        boundaries |= 2;
        pc = last.next;
    }
    if p.ops[pc].kind != Kind.Accept { return false; }
    if !literal_fits(p,flags) { fail_size(p); return false; }

    p.literal_flags = flags;
    p.boundaries = boundaries;
    pc = first;
    if scalar || (special && boundaries != 0) {
        p.leading = [false;256];
        add_leading(p,p.ops[first]);
        while p.ops[pc].kind == Kind.Literal {
            p.symbols.push(p.ops[pc].value);
            pc = p.ops[pc].next;
        }
        failure_links(p.symbols[..],p.failures);
    } else {
        p.ascii_fold = (flags & IGNORE_CASE) != 0;
        p.extended_fold = special;
        while p.ops[pc].kind == Kind.Literal {
            let op = p.ops[pc];
            if (op.flags & BYTE_MATCH) != 0 { p.literal.push(op.value as u8); }
            else { push_utf8(p.literal,op.value); }
            pc = op.next;
        }
        failure_links(p.literal[..],p.failures);
    }
    return true;
}

fn leading_byte(ch: i64) -> i64 {
    if ch < 128 { return ch; }
    if ch < 2048 { return 0xC0 | (ch >> 6); }
    if ch < 65536 { return 0xE0 | (ch >> 12); }
    return 0xF0 | (ch >> 18);
}

fn add_leading(p: Program&, op: Op) {
    let first = if (op.flags & BYTE_MATCH) != 0 { op.value } else { leading_byte(op.value) };
    p.leading[first] = true;
    if (op.flags & IGNORE_CASE) != 0 {
        var other = next_fold(op.value);
        while other != op.value {
            if (op.flags & ASCII) == 0 || other < 128 { p.leading[leading_byte(other)] = true; }
            other = next_fold(other);
        }
    }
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
        add_leading(p,op);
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

// Build Aho-Corasick failure links in breadth-first order. A state can
// depend on a shorter prefix that was inserted later in the expression.
fn prefix_links(p: Program&) {
    var children: i64[>..] = [];
    var sibling: i64[>..] = [];
    children.resize(p.prefixes.len,0);
    sibling.push(0);
    for id in 1..p.prefixes.len {
        let parent = p.prefixes[id].parent;
        sibling.push(children[parent]);
        children[parent] = id;
    }
    var order: i64[>..] = [0];
    var position = 0;
    while position < order.len {
        let parent = order[position];
        position += 1;
        var id = children[parent];
        while id != 0 {
            let fail = if parent == 0 { 0 }
                       else { prefix_step(p,p.prefixes[parent].failure,p.prefixes[id].symbol) };
            p.prefixes[id].failure = fail;
            p.prefixes[id].output = if p.prefixes[id].terminal >= 0 { id } else { p.prefixes[fail].output };
            order.push(id);
            id = sibling[id];
        }
    }
}

struct Alternative { first: i64, boundaries: i64 }

// A multi-selection * or Alt-* search can contain hundreds of literal
// alternatives. Validate the entire shape before allocating a trie.
// Other expressions keep using the prioritized Thompson program.
fn alternative_plan(p: Program&) -> bool {
    if p.groups.len != 1 || p.byte_mode { return false; }
    var branch = p.entry;
    let initial = p.ops[branch];
    let anchored = initial.kind == Kind.Look && initial.value == BOUNDARY;
    if anchored { branch = initial.next; }
    if p.ops[branch].kind != Kind.Split { return false; }
    var flags = -1;
    var total = 0;
    var arms: Alternative[>..] = [];
    while true {
        let split = p.ops[branch];
        var at = if split.kind == Kind.Split { split.next } else { branch };
        let begin = p.ops[at];
        var mask = if anchored { 1 } else { 0 };
        if begin.kind == Kind.Look && begin.value == BOUNDARY {
            mask = 1;
            at = begin.next;
        }
        let first = at;
        if p.ops[first].kind != Kind.Literal { return false; }
        if flags < 0 { flags = p.ops[first].flags; }
        if (anchored && (initial.flags & ASCII) != (flags & ASCII)) ||
                (mask == 1 && (begin.flags & ASCII) != (flags & ASCII)) { return false; }
        while p.ops[at].kind == Kind.Literal {
            // A common continuation can occur on multiple arms. Limit
            // expansion to twice the compiled size, including any loop.
            total += 1;
            if total > 2*p.ops.len || p.ops[at].flags != flags { return false; }
            at = p.ops[at].next;
        }
        let last = p.ops[at];
        if last.kind == Kind.Look && last.value == BOUNDARY {
            if (last.flags & ASCII) != (flags & ASCII) { return false; }
            mask |= 2;
            at = last.next;
        }
        if p.ops[at].kind != Kind.Accept { return false; }
        arms.push(Alternative { first:first,boundaries:mask });
        if split.kind != Kind.Split { break; }
        branch = split.value;
    }

    p.literal_flags = flags;
    p.leading = [false;256];
    p.prefixes.push(Prefix {});
    var slots = 8;
    while slots <= 2*total { slots *= 2; }
    p.edges.resize(slots,0);
    for arm,rank in arms {
        var at = arm.first;
        var state = 0;
        add_leading(p,p.ops[at]);
        while p.ops[at].kind == Kind.Literal {
            let op = p.ops[at];
            let slot = edge_slot(p,state,op.value);
            if p.edges[slot] == 0 {
                let depth = p.prefixes[state].depth+1;
                p.edges[slot] = p.prefixes.len;
                p.prefixes.push(Prefix { parent:state,symbol:op.value,depth:depth,earliest:rank, .. });
                p.longest = max(p.longest,depth);
            }
            state = p.edges[slot];
            at = op.next;
        }
        if p.prefixes[state].terminal < 0 {
            p.prefixes[state].terminal = p.endings.len;
            p.endings.push(Endings {});
        }
        let index = p.prefixes[state].terminal;
        if p.endings[index].ranks[arm.boundaries] < 0 { p.endings[index].ranks[arm.boundaries] = rank; }
    }
    prefix_links(p);
    return true;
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
    p.size_error = false;
    p.literal.clear();
    p.symbols.clear();
    p.boundaries = 0;
    p.failures.clear();
    p.prefixes.clear();
    p.edges.clear();
    p.endings.clear();
    p.longest = 0;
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
    if literal_plan(p) { return true; }
    if p.error.len > 0 { err.append(p.error); return false; }
    if !alternative_plan(p) {
        if p.ops.len > MAX_THREADS {
            fail_size(p);
            err.append(p.error);
            return false;
        }
        start_plan(p);
    }
    return true;
}
