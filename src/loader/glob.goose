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
enum Fast { Program, Exact, PathEnd, Component, Span, Basename, Subpath }
enum Check { Prefix, Suffix, Anywhere }
struct Pattern {
    check: Check = Check.Prefix,
    start: i64 = 0,
    end: i64 = 0,
    prefix: i64 = 0,
    stop: i64 = 0,
    middle: i64 = 0,
    fast: Fast = Fast.Program,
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
            if recursive_star && p < pattern.len && pattern[p] == '/' {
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

// The common byte globs need only literal comparisons. Inspect the
// instructions so escapes, recursive stars and the globset dialect have
// already been resolved. Keep the general automaton for alternatives,
// classes, and sequences with more than one variable-length wildcard.
fn simplify(g: Set&, m: Mark, mode: Mode) -> Pattern {
    let code = g.code[m.code..];
    // Consecutive recursive directory prefixes coalesce in globset.
    // A glob consisting solely of those prefixes matches any path.
    var at = 0;
    while at+1 < code.len && code[at].op == Op.Dir { at += 2; }
    let anywhere = at > 0;
    if anywhere && at == code.len { return Pattern { fast:Fast.Span,mode:mode, .. }; }
    var middle = -1;
    var across = mode == Mode.Language;
    var slash = false;
    while at < code.len {
        let op = code[at].op;
        if op == Op.Literal {
            g.bytes.push(code[at].a as u8);
            if code[at].a == '/' { slash = true; }
        } else if middle < 0 && (op == Op.Star || op == Op.Recursive) {
            middle = g.bytes.len;
            if op == Op.Recursive { across = true; }
        } else if middle < 0 && op == Op.Dir && at+3 == code.len && code[at+2].op == Op.Star {
            // A trailing **/* covers the same paths as a recursive star.
            middle = g.bytes.len;
            across = true;
            break;
        } else { return Pattern {}; }
        at += 1;
    }
    var fast = Fast.Exact;
    if middle < 0 {
        if anywhere { fast = Fast.PathEnd; }
        middle = g.bytes.len;
    } else if anywhere {
        if across { fast = Fast.Subpath; }
        else if slash { return Pattern {}; }
        else { fast = Fast.Basename; }
    } else { fast = if across { Fast.Span } else { Fast.Component }; }
    return Pattern { prefix:m.bytes, middle:middle, stop:g.bytes.len, fast:fast, mode:mode, .. };
}

// Relative language globs begin with */. For a pattern that still
// needs the automaton, reject paths missing a required literal before
// scanning them one byte at a time. Never use literals that a branch
// could skip. The targets of all forward jumps delimit those regions.
fn language_check(g: Set&, m: Mark) -> Check {
    var required = m.code;
    var start = m.code;
    var first = m.code;
    var last = m.code;
    for i in m.code..g.code.len {
        let inst = g.code[i];
        if inst.op == Op.Split || inst.op == Op.Jump { required = max(required,inst.a); }
        if i < required || inst.op != Op.Literal {
            start = i+1;
        } else if i+1 == g.code.len || i+1-start > last-first {
            // Prefer a fixed suffix, even if a longer infix exists.
            first = start;
            last = i+1;
        }
    }
    let check = if first == m.code { Check.Prefix } else if last == g.code.len { Check.Suffix }
                else { Check.Anywhere };
    // Bound the cost of the substring search on repetitive paths.
    if check == Check.Anywhere { last = min(first+16,last); }
    for i in first..last { g.bytes.push(g.code[i].a as u8); }
    return check;
}

fn compile(g: Set&, pattern: const u8[:], editor: bool, mode: Mode = Mode.Scalar) -> Pattern, bool {
    let m = mark(g);
    if !compile_code(g,pattern,editor,mode) {
        restore(g,m);
        return Pattern {},false;
    }
    var check = Check.Prefix;
    if mode != Mode.Scalar {
        let simple = simplify(g,m,mode);
        if simple.fast != Fast.Program {
            g.code.pop_n(g.code.len-m.code);
            return simple,true;
        }
        g.bytes.pop_n(g.bytes.len-m.bytes);
        if mode == Mode.Language {
            check = language_check(g,m);
        } else {
            // Reject unrelated subtrees before visiting the full automaton.
            for ins in g.code[m.code..] {
                if ins.op != Op.Literal { break; }
                g.bytes.push(ins.a as u8);
            }
        }
    }
    g.code.push(Instruction { op:Op.End, .. });
    return Pattern { start:m.code,end:g.code.len,prefix:m.bytes,stop:g.bytes.len,check:check,mode:mode, .. },true;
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

fn path_end(name: const u8[:], suffix: const u8[:]) -> bool {
    if !ends_with(name,suffix) { return false; }
    return name.len == suffix.len || name[name.len-suffix.len-1] == '/';
}

fn simple_match(bytes: const u8[:], pattern: Pattern, name: const u8[:]) -> bool {
    let left = bytes[pattern.prefix..pattern.middle];
    if pattern.fast == Fast.Exact { return name == left; }
    if pattern.fast == Fast.PathEnd { return path_end(name,left); }
    let right = bytes[pattern.middle..pattern.stop];
    if name.len < left.len+right.len || !ends_with(name,right) { return false; }
    let end = name.len-right.len;
    if pattern.fast == Fast.Basename {
        var i = end;
        while i > 0 && name[i-1] != '/' { i -= 1; }
        return starts_with(name[i..end],left);
    }
    if pattern.fast == Fast.Subpath {
        if starts_with(name,left) { return true; }
        for i in end-left.len {
            if name[i] == '/' && starts_with(name[i+1..end],left) { return true; }
        }
        return false;
    }
    return starts_with(name,left) && (pattern.fast == Fast.Span || !contains(name[left.len..end],'/'));
}

// A successful match must contain this byte sequence. The second
// result is true if the sequence must be at the end of the path.
fn required_literal(g: const Set&, p: Pattern) -> const u8[:],bool {
    if p.fast == Fast.Program { return g.bytes[p.prefix..p.stop],p.check == Check.Suffix; }
    if p.fast == Fast.Exact || p.fast == Fast.PathEnd { return g.bytes[p.prefix..p.stop],true; }
    if p.stop > p.middle { return g.bytes[p.middle..p.stop],true; }
    return g.bytes[p.prefix..p.middle],false;
}

fn matches(g: Set&, pattern: Pattern, name: const u8[:]) -> bool {
    if pattern.fast != Fast.Program { return simple_match(g.bytes,pattern,name); }
    if pattern.stop > pattern.prefix {
        let literal = g.bytes[pattern.prefix..pattern.stop];
        if pattern.check == Check.Prefix {
            if !starts_with(name,literal) { return false; }
        } else if pattern.check == Check.Suffix {
            if !ends_with(name,literal) { return false; }
        } else if find(name,literal) < 0 { return false; }
    }
    let separator = pattern.mode != Mode.Language;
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
