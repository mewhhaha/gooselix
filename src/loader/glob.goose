// Path globs shared by EditorConfig, language detection and file walkers. The
// compiled instructions support alternatives and recursive directories
// without recursively backtracking through a user's pattern.
namespace glob;

import std;
import core.chars;

// Only workspace trust uses the original Unicode scalar dialect. The
// others reproduce the distinct globset options used in the Rust code.
enum Mode { Scalar, Ignore, EditorConfig, Language, Lsp }
enum Op { Never, Literal, Any, Star, Recursive, Dir, DirBody, Class, Split, Jump, End }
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
    mode: Mode = Mode.Scalar,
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

// globset constructs classes using scalar ranges, then escapes each
// endpoint as UTF-8 bytes for a byte-mode regular expression.
fn byte_range(g: Set&, low: const u8[:], high: const u8[:]) -> bool {
    if low == high {
        for c in low { g.intervals.push(Interval { low:c,high:c }); }
        return true;
    }
    let a,b = low[low.len - 1],high[0];
    if a > b { return false; }
    for c in low[..low.len - 1] { g.intervals.push(Interval { low:c,high:c }); }
    g.intervals.push(Interval { low:a,high:b });
    for c in high[1..] { g.intervals.push(Interval { low:c,high:c }); }
    return true;
}

fn read_set_class(g: Set&, pattern: const u8[:], pos: i64&, unclosed: bool&, mode: Mode) -> bool {
    let start = g.intervals.len;
    var at = pos;
    let inverted = at < pattern.len && (pattern[at] == '!' || pattern[at] == '^');
    if inverted { at += 1; }
    var lower = -1;
    var upper = -1;
    var range_end = false;
    while !unclosed && at < pattern.len {
        let c = pattern[at];
        if c == ']' && lower >= 0 {
            if !byte_range(g,pattern[lower..hx::next_char(pattern,lower)],pattern[upper..hx::next_char(pattern,upper)]) { return false; }
            if range_end { g.intervals.push(Interval { low:'-',high:'-' }); }
            pos = at+1;
            g.code.push(Instruction { op:Op.Class,a:start,b:g.intervals.len,negated:inverted });
            return true;
        }
        if range_end {
            if hx::char_at(pattern,lower) > hx::char_at(pattern,at) { return false; }
            upper = at;
            range_end = false;
        } else if c == '-' && lower >= 0 { range_end = true; }
        else {
            if lower >= 0 && !byte_range(g,pattern[lower..hx::next_char(pattern,lower)],pattern[upper..hx::next_char(pattern,upper)]) { return false; }
            lower = at;
            upper = at;
        }
        at = hx::next_char(pattern,at);
    }
    if mode != Mode.Ignore { return false; }
    // Git treats an unmatched opening bracket as a literal. No remaining
    // opening bracket can close, so avoid rescanning the same suffix.
    unclosed = true;
    g.intervals.pop_n(g.intervals.len-start);
    g.code.push(Instruction { op:Op.Literal,a:'[', .. });
    return true;
}

fn compile_code(g: Set&, pattern: const u8[:], editor: bool, mode: Mode) -> bool {
    let bytewise = mode != Mode.Scalar;
    let empty_alternates = mode == Mode.EditorConfig || !bytewise;
    var unclosed = false;
    var braces: Group[>..] = [];
    var p = 0;
    while p < pattern.len {
        let c = pattern[p];
        let first = p;
        p += 1;
        if c == '*' {
            while p < pattern.len && pattern[p] == '*' { p += 1; }
            let branch_start = braces.len > 0 && g.code.len == braces[braces.len - 1].branch + 1;
            let separator = first == 0 || pattern[first - 1] == '/' || (bytewise && branch_start);
            let recursive_star = separator && (if bytewise { p - first == 2 } else { p - first >= 2 });
            let branch_end = braces.len > 0 && p < pattern.len && (pattern[p] == ',' || pattern[p] == '}');
            if bytewise && first == 0 && p == 2 && pattern == "**/" {
                g.code.push(Instruction { op:Op.Recursive, .. });
                p += 1;
            } else if recursive_star && p < pattern.len && pattern[p] == '/' {
                g.code.push(Instruction { op:Op.Dir, .. });
                g.code.push(Instruction { op:Op.DirBody, .. });
                p += 1;
            } else if recursive_star && (p == pattern.len || (bytewise && branch_end && !branch_start) || (!bytewise && editor && pattern[p] == '.')) {
                g.code.push(Instruction { op:Op.Recursive, .. });
            } else { g.code.push(Instruction { op:Op.Star, .. }); }
        } else if c == '?' { g.code.push(Instruction { op:Op.Any, .. }); }
        else if c == '[' {
            if bytewise {
                if !read_set_class(g,pattern,p,unclosed,mode) { return false; }
            } else if !read_class(g,pattern,p) { return false; }
        } else if editor && c == '{' {
            braces.push(Group { branch:g.code.len, .. });
            g.code.push(Instruction { op:Op.Split, .. });
        } else if editor && c == ',' && braces.len > 0 {
            if !empty_alternates && braces[braces.len - 1].branch+1 == g.code.len { continue; }
            let group = braces.pop();
            let jump = g.code.len;
            g.code.push(Instruction { op:Op.Jump,a:group.jump, .. });
            g.code[group.branch].a = g.code.len;
            braces.push(Group { branch:g.code.len,jump:jump });
            g.code.push(Instruction { op:Op.Split, .. });
        } else if editor && c == '}' {
            if braces.len == 0 { return false; }
            let group = braces.pop();
            if !empty_alternates && group.branch+1 == g.code.len && group.jump >= 0 {
                g.code[group.branch].op = Op.Never;
            } else { g.code[group.branch].a = group.branch + 1; }
            var jump = group.jump;
            while jump >= 0 {
                let prior = g.code[jump].a;
                g.code[jump].a = g.code.len;
                jump = prior;
            }
        } else {
            if c == '\\' && p == pattern.len { return false; }
            if bytewise {
                let b = if c == '\\' { pattern[p] } else { c };
                if c == '\\' { p += 1; }
                g.code.push(Instruction { op:Op.Literal,a:b, .. });
            } else {
                p = first;
                let ch = read_scalar(pattern,p);
                g.code.push(Instruction { op:Op.Literal,a:ch, .. });
            }
        }
    }
    return braces.len == 0;
}

fn compile_set(g: Set&, pattern: const u8[:], mode: Mode) -> Pattern, bool {
    return compile(g,pattern,true,mode);
}

fn compile(g: Set&, pattern: const u8[:], editor: bool, mode: Mode = Mode.Scalar) -> Pattern, bool {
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
        return Pattern { prefix:m.bytes,stop:g.bytes.len,fast:fast,mode:mode, .. },true;
    }
    if !compile_code(g,pattern,editor,mode) {
        restore(g,m);
        return Pattern {},false;
    }
    g.code.push(Instruction { op:Op.End, .. });
    return Pattern { start:m.code,end:g.code.len,mode:mode, .. },true;
}

fn in_class(g: const Set&, inst: Instruction, ch: i64) -> bool {
    for pair in g.intervals[inst.a..inst.b] {
        if ch >= pair.low && ch <= pair.high { return !inst.negated; }
    }
    return inst.negated;
}

fn unit(name: const u8[:], p: i64, mode: Mode) -> i64,i64 {
    if mode == Mode.Scalar { return hx::decode_char(name,p); }
    if p == name.len { return -1,p; }
    return name[p],p+1;
}

fn matches(g: Set&, pattern: Pattern, name: const u8[:]) -> bool {
    let separator = pattern.mode != Mode.Language;
    if pattern.fast > 0 {
        let literal = g.bytes[pattern.prefix..pattern.stop];
        if pattern.fast == 1 { return name == literal; }
        if pattern.fast == 2 { return ends_with(name,literal) && (!separator || !contains(name,'/')); }
        return starts_with(name,literal) && (!separator || !contains(name,'/'));
    }
    while g.seen.len < pattern.end - pattern.start { g.seen.push(0); }
    g.current.clear();
    g.current.push(pattern.start);
    var p = 0;
    while g.current.len > 0 {
        let ch,q = unit(name,p,pattern.mode);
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
                if ch >= 0 && (!separator || ch != '/' || ins.op == Op.Recursive) { g.next.push(pc); }
            } else if ins.op == Op.Dir {
                g.current.push(pc + 2);
                g.current.push(pc + 1);
            } else if ins.op == Op.DirBody {
                if ch >= 0 { g.next.push(if ch == '/' { pc - 1 } else { pc }); }
            } else if ch >= 0 && ((ins.op == Op.Literal && ins.a == ch) ||
                      (ins.op == Op.Any && (!separator || ch != '/')) || (ins.op == Op.Class && in_class(g,ins,ch))) {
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
