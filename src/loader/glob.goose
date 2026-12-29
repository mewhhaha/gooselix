// Path globs shared by EditorConfig and the ignore-file walker. The
// compiled instructions support alternatives and recursive directories
// without recursively backtracking through a user's pattern.
namespace glob;

import std;
import core.chars;

enum Op { Literal, Any, Star, Recursive, Dir, DirBody, Class, Split, Jump, End }
struct Instruction { op: Op, a: i64 = 0, b: i64 = 0, negated: bool = false }
struct Interval { low: i64, high: i64 }
struct Group { branch: i64, jump: i64 = -1 }
struct Mark { code: i64, intervals: i64, bytes: i64 }
struct Pattern {
    start: i64 = 0,
    end: i64 = 0,
    prefix: i64 = 0,
    stop: i64 = 0,
    fast: i64 = 0,
}
root struct Set {
    code: Instruction[>..] = [],
    intervals: Interval[>..] = [],
    bytes: u8[>..] = [],
    current: i64[>..] = [],
    next: i64[>..] = [],
    seen: i64[>..] = [],
    generation: i64 = 0,
}

fn mark(g: const Set&) -> Mark { Mark { code:g.code.len, intervals:g.intervals.len, bytes:g.bytes.len } }
fn restore(g: Set&, m: Mark) {
    g.code.pop_n(g.code.len - m.code);
    g.intervals.pop_n(g.intervals.len - m.intervals);
    g.bytes.pop_n(g.bytes.len - m.bytes);
}

fn relative(pattern: const u8[:]) -> bool {
    var in_class = false;
    for c in pattern {
        if c == '[' { in_class = true; }
        else if c == ']' { in_class = false; }
        else if c == '/' && !in_class { return true; }
    }
    return false;
}

fn read_scalar(pattern: const u8[:], pos: i64&) -> i64 {
    if pattern[pos] == '\\' && pos + 1 < pattern.len { pos += 1; }
    let ch,p = hx::decode_char(pattern,pos);
    pos = p;
    return ch;
}

fn read_class(g: Set&, pattern: const u8[:], pos: i64&) -> bool {
    let start = g.intervals.len;
    let inverted = pos < pattern.len && (pattern[pos] == '!' || pattern[pos] == '^');
    if inverted { pos += 1; }
    while pos < pattern.len {
        if pattern[pos] == ']' && g.intervals.len > start {
            pos += 1;
            g.code.push(Instruction { op:Op.Class,a:start,b:g.intervals.len,negated:inverted });
            return true;
        }
        let low = read_scalar(pattern,pos);
        var high = low;
        if pos + 1 < pattern.len && pattern[pos] == '-' && pattern[pos + 1] != ']' {
            pos += 1;
            high = read_scalar(pattern,pos);
            if high < low { return false; }
        }
        g.intervals.push(Interval { low:low,high:high });
    }
    return false;
}

fn compile_code(g: Set&, pattern: const u8[:], editor: bool) -> bool {
    var braces: Group[>..] = [];
    var p = 0;
    while p < pattern.len {
        let c = pattern[p];
        let first = p;
        p += 1;
        if c == '*' {
            while p < pattern.len && pattern[p] == '*' { p += 1; }
            let recursive_star = p - first >= 2 && (first == 0 || pattern[first - 1] == '/');
            if recursive_star && p < pattern.len && pattern[p] == '/' {
                g.code.push(Instruction { op:Op.Dir, .. });
                g.code.push(Instruction { op:Op.DirBody, .. });
                p += 1;
            } else if recursive_star && (p == pattern.len || (editor && pattern[p] == '.')) {
                g.code.push(Instruction { op:Op.Recursive, .. });
            } else { g.code.push(Instruction { op:Op.Star, .. }); }
        } else if c == '?' { g.code.push(Instruction { op:Op.Any, .. }); }
        else if c == '[' {
            if !read_class(g,pattern,p) { return false; }
        } else if editor && c == '{' {
            braces.push(Group { branch:g.code.len, .. });
            g.code.push(Instruction { op:Op.Split, .. });
        } else if editor && c == ',' && braces.len > 0 {
            let group = braces.pop();
            let jump = g.code.len;
            g.code.push(Instruction { op:Op.Jump,a:group.jump, .. });
            g.code[group.branch].a = g.code.len;
            braces.push(Group { branch:g.code.len,jump:jump });
            g.code.push(Instruction { op:Op.Split, .. });
        } else if editor && c == '}' {
            if braces.len == 0 { return false; }
            let group = braces.pop();
            g.code[group.branch].a = group.branch + 1;
            var jump = group.jump;
            while jump >= 0 {
                let prior = g.code[jump].a;
                g.code[jump].a = g.code.len;
                jump = prior;
            }
        } else {
            if c == '\\' && p == pattern.len { return false; }
            p = first;
            let ch = read_scalar(pattern,p);
            g.code.push(Instruction { op:Op.Literal,a:ch, .. });
        }
    }
    return braces.len == 0;
}

fn compile(g: Set&, pattern: const u8[:], editor: bool) -> Pattern, bool {
    let m = mark(g);
    // Exact basenames, simple prefixes and suffixes are common in ignore
    // files. They need no state list and no Unicode decoding per entry.
    var fast = 1;
    var start = 0;
    var end = pattern.len;
    for c,i in pattern {
        if c == '*' && i == 0 && fast == 1 { fast = 2; start = 1; }
        else if c == '*' && i + 1 == end && fast == 1 { fast = 3; end -= 1; }
        else if c == '*' || c == '?' || c == '[' || c == '\\' || c == '/' ||
                (editor && (c == '{' || c == '}')) { fast = 0; break; }
    }
    if fast > 0 {
        g.bytes.append(pattern[start..end]);
        return Pattern { prefix:m.bytes,stop:g.bytes.len,fast:fast, .. },true;
    }
    if !compile_code(g,pattern,editor) {
        restore(g,m);
        return Pattern {},false;
    }
    g.code.push(Instruction { op:Op.End, .. });
    return Pattern { start:m.code,end:g.code.len, .. },true;
}

fn in_class(g: const Set&, inst: Instruction, ch: i64) -> bool {
    for pair in g.intervals[inst.a..inst.b] {
        if ch >= pair.low && ch <= pair.high { return !inst.negated; }
    }
    return inst.negated;
}

fn matches(g: Set&, pattern: Pattern, name: const u8[:]) -> bool {
    if pattern.fast > 0 {
        let literal = g.bytes[pattern.prefix..pattern.stop];
        if pattern.fast == 1 { return name == literal; }
        if pattern.fast == 2 { return ends_with(name,literal) && !contains(name,'/'); }
        return starts_with(name,literal) && !contains(name,'/');
    }
    while g.seen.len < pattern.end - pattern.start { g.seen.push(0); }
    g.current.clear();
    g.current.push(pattern.start);
    var p = 0;
    while g.current.len > 0 {
        let ch,q = hx::decode_char(name,p);
        g.generation += 1;
        g.next.clear();
        var i = 0;
        while i < g.current.len {
            let pc = g.current[i];
            i += 1;
            if g.seen[pc - pattern.start] == g.generation { continue; }
            g.seen[pc - pattern.start] = g.generation;
            let ins = g.code[pc];
            if ins.op == Op.End {
                if ch < 0 { return true; }
            } else if ins.op == Op.Split {
                g.current.push(pc + 1);
                g.current.push(ins.a);
            } else if ins.op == Op.Jump { g.current.push(ins.a); }
            else if ins.op == Op.Star || ins.op == Op.Recursive {
                g.current.push(pc + 1);
                if ch >= 0 && (ch != '/' || ins.op == Op.Recursive) { g.next.push(pc); }
            } else if ins.op == Op.Dir {
                g.current.push(pc + 2);
                g.current.push(pc + 1);
            } else if ins.op == Op.DirBody {
                if ch >= 0 { g.next.push(if ch == '/' { pc - 1 } else { pc }); }
            } else if ch >= 0 && ((ins.op == Op.Literal && ins.a == ch) ||
                      (ins.op == Op.Any && ch != '/') || (ins.op == Op.Class && in_class(g,ins,ch))) {
                g.next.push(pc + 1);
            }
        }
        if ch < 0 { break; }
        p = q;
        g.current.clear();
        g.current.append(g.next);
    }
    return false;
}
