// Recursive descent for expressions and nested classes. Repetitions and
// sequences are iterative. Parser depth and compiled work are bounded.
namespace hxre;

import std;
import core.chars;
import core.search.classes;
import core.search.program;

fn hex_escape(p: Program&, src: const u8[:], c: i64) -> i64 {
    let braced = eat(p, src, '{');
    let digits = if braced { 8 } else if c == 'x' { 2 } else if c == 'u' { 4 } else { 8 };
    var value = 0;
    var n = 0;
    while n < digits && p.at < src.len {
        let v = ascii::hex_value(src[p.at]);
        if v < 0 { break; }
        value = value * 16 + v;
        n += 1;
        p.at += 1;
    }
    if n == 0 || (!braced && n != digits) || (braced && !eat(p, src, '}')) ||
       (value >= 0xD800 && value <= 0xDFFF) || value > 0x10FFFF {
        fail(p,"invalid hexadecimal escape");
        return 0;
    }
    return value;
}

// A plain scalar is also a valid endpoint of a range. A property or a
// Perl class cannot be used as an endpoint.
fn escaped_member(p: Program&, src: const u8[:], flags: i64) -> Member {
    let c = take_char(p, src);
    if c < 0 { fail(p,"incomplete escape"); return char_range(0,0); }
    if c == 'd' || c == 'D' || c == 'w' || c == 'W' || c == 's' || c == 'S' {
        let id = if c == 'w' || c == 'W' { WORD } else if c == 'd' || c == 'D' { DIGIT } else { SPACE };
        var m = property(id);
        m.invert = c >= 'A' && c <= 'Z';
        if m.invert && (flags & ASCII) != 0 { fail(p,"class can match invalid UTF-8"); }
        return m;
    }
    if c == 'p' || c == 'P' {
        if (flags & ASCII) != 0 { fail(p,"Unicode class in ASCII mode"); }
        let braced = eat(p, src, '{');
        let start = p.at;
        if braced {
            while p.at < src.len && src[p.at] != '}' { p.at += 1; }
        } else { p.at = hx::next_char(src, start); }
        var m = unicode_property(p,src[start..p.at]);
        if braced && !eat(p, src, '}') { fail(p, "unterminated Unicode class"); }
        m.invert = (c == 'P') != m.invert;
        return m;
    }
    var ch = c;
    if c == 'n' { ch = '\n'; }
    else if c == 'r' { ch = '\r'; }
    else if c == 't' { ch = '\t'; }
    else if c == 'f' { ch = 12; }
    else if c == 'a' { ch = 7; }
    else if c == 'v' { ch = 11; }
    else if c == 'x' || c == 'u' || c == 'U' {
        let byte = c == 'x' && peek(p,src) != '{';
        ch = hex_escape(p, src, c);
        if byte && ch > 127 && (flags & ASCII) != 0 { fail(p,"escape can match invalid UTF-8"); }
    }
    else if c >= '0' && c <= '9' { fail(p,"backreferences are unsupported"); }
    else if hx::char_is_alphabetic(c) { fail(p,"unrecognized escape"); }
    return char_range(ch,ch);
}

fn class_atom(p: Program&, src: const u8[:], flags: i64) -> Member {
    if eat(p,src,'\\') { return escaped_member(p,src,flags); }
    let ch = take_char(p,src);
    if ch < 0 { fail(p,"unterminated character class"); }
    return char_range(ch,ch);
}

fn posix_class(p: Program&, src: const u8[:]) -> Member, bool {
    let start = p.at;
    p.at += 2;
    let inverse = eat(p,src,'^');
    let first = p.at;
    while p.at < src.len && src[p.at] != ':' && src[p.at] != ']' { p.at += 1; }
    if peek_two(p,src,':',']') {
        for name, id in POSIX_NAMES {
            if name == src[first..p.at] {
                p.at += 2;
                return Member { kind: Test.Posix, a: id, invert: inverse, .. }, true;
            }
        }
    }
    p.at = start;
    return property(ANY), false;
}

fn class_union(p: Program&, chain: i64) -> i64 {
    if chain < 0 { return member(p,char_range(1,0)); }
    if p.members[chain].next == -1 { return chain; }
    return member(p, Member { kind: Test.Union, a: chain, .. });
}

// Each nested class is a union of ranges and predicates. Binary set
// operators act on complete unions, in left-to-right order.
recursive fn parse_class(p: Program&, src: const u8[:], flags: i64, depth: i64) -> i64 {
    if depth > MAX_DEPTH { fail(p,"too many nested character classes"); return -1; }
    skip_extended(p,src,flags);
    let inverse = eat(p,src,'^');
    if inverse && (flags & ASCII) != 0 { fail(p,"class can match invalid UTF-8"); }
    var chain = -1;
    var left = -1;
    var op = Test.Union;
    var combos = 0;
    while p.error.len == 0 {
        skip_extended(p,src,flags);
        if p.at >= src.len { fail(p,"unterminated character class"); break; }
        if (chain >= 0 || left >= 0) && eat(p,src,']') {
            var result = class_union(p,chain);
            if left >= 0 { result = member(p,Member { kind: op, a: left, b: result, .. }); }
            if inverse && result >= 0 { p.members[result].invert = !p.members[result].invert; }
            return result;
        }
        if chain >= 0 && (peek_two(p,src,'&','&') || peek_two(p,src,'-','-') || peek_two(p,src,'~','~')) {
            let right = class_union(p,chain);
            if left >= 0 { left = member(p,Member { kind: op, a: left, b: right, .. }); }
            else { left = right; }
            chain = -1;
            combos += 1;
            if combos + depth > MAX_DEPTH { fail(p,"too many set operators"); return -1; }
            op = if src[p.at] == '&' { Test.Intersect } else if src[p.at] == '-' { Test.Subtract } else { Test.Xor };
            p.at += 2;
            continue;
        }
        var idx = -1;
        if peek_two(p,src,'[',':') {
            let item, ok = posix_class(p,src);
            if ok {
                if item.invert && (flags & ASCII) != 0 { fail(p,"class can match invalid UTF-8"); }
                idx = member(p,item);
            }
        }
        if idx < 0 {
            if eat(p,src,'[') {
                idx = parse_class(p,src,flags,depth + 1);
            } else {
                var item = class_atom(p,src,flags);
                skip_extended(p,src,flags);
                if peek(p,src) == '-' && !peek_two(p,src,'-',']') && !peek_two(p,src,'-','-') {
                    p.at += 1;
                    skip_extended(p,src,flags);
                    let end = class_atom(p,src,flags);
                    if item.kind != Test.Range || end.kind != Test.Range || end.a < item.a {
                        fail(p,"invalid character class range");
                    }
                    item.b = end.a;
                }
                if item.kind == Test.Range && item.b >= 128 && (flags & ASCII) != 0 {
                    fail(p,"non-ASCII range in byte mode");
                }
                idx = member(p,item);
            }
        }
        if idx < 0 { break; }
        p.members[idx].next = chain;
        chain = idx;
    }
    return -1;
}

fn escaped_node(p: Program&, src: const u8[:], flags: i64) -> Node {
    let c = peek(p,src);
    if c == 'A' || c == 'z' || c == 'b' || c == 'B' || c == '<' || c == '>' {
        p.at += 1;
        var assertion = if c == 'A' { BEGIN_TEXT } else if c == 'z' { END_TEXT }
                        else if c == 'b' { BOUNDARY } else if c == 'B' { NOT_BOUNDARY }
                        else if c == '<' { BEGIN_WORD } else { END_WORD };
        if c == 'b' && p.at + 1 < src.len && src[p.at] == '{' && hx::char_is_alphabetic(src[p.at+1]) {
            p.at += 1;
            let start = p.at;
            while p.at < src.len && src[p.at] != '}' { p.at += 1; }
            let name = src[start..p.at];
            if name == "start" { assertion = BEGIN_WORD; }
            else if name == "end" { assertion = END_WORD; }
            else if name == "start-half" { assertion = BEGIN_HALF; }
            else if name == "end-half" { assertion = END_HALF; }
            else { fail(p,"invalid word boundary"); }
            if !eat(p,src,'}') { fail(p,"unterminated word boundary"); }
        }
        return Node { kind: Kind.Look, value: assertion, flags: flags, .. };
    }
    let m = escaped_member(p,src,flags);
    if m.kind == Test.Range { return Node { kind: Kind.Literal, value: m.a, flags: flags, .. }; }
    return Node { kind: Kind.Class, value: member(p,m), flags: flags, .. };
}

fn flag_bit(c: i64) -> i64 {
    return match c {
        'i' => IGNORE_CASE,
        'm' => MULTILINE,
        's' => DOT_ALL,
        'R' => CRLF,
        'U' => UNGREEDY,
        'x' => EXTENDED,
        'u' => ASCII,
        _ => 0,
    };
}

// Return new flags, capture id, and whether a bare flag group ended here.
fn group_start(p: Program&, src: const u8[:], flags: i64) -> i64, i64, bool {
    if !eat(p,src,'?') { return flags, add_group(p,""), false; }
    if eat(p,src,':') { return flags, 0, false; }
    if peek_two(p,src,'P','<') { p.at += 1; }
    if eat(p,src,'<') {
        let start = p.at;
        while p.at < src.len && src[p.at] != '>' {
            let c = take_char(p,src);
            if c != '_' && !hx::char_is_alphabetic(c) &&
               (p.at - 1 == start || (!hx::char_is_numeric(c) && c != '.' && c != '[' && c != ']')) {
                fail(p,"invalid capture name");
                break;
            }
        }
        let name = src[start..p.at];
        if name.len == 0 || !eat(p,src,'>') { fail(p,"invalid capture name"); }
        return flags, add_group(p,name), false;
    }
    var mode = flags;
    var enable = true;
    var seen = 0;
    var trailing_minus = false;
    while p.at < src.len {
        let c = take_char(p,src);
        if c == ')' || c == ':' {
            if seen == 0 || trailing_minus { fail(p,"empty flags"); }
            return mode, 0, c == ')';
        }
        if c == '-' && enable { enable = false; trailing_minus = true; continue; }
        let bit = flag_bit(c);
        if bit == 0 { fail(p,"unrecognized flag or unsupported assertion"); break; }
        if (seen & bit) != 0 { fail(p,"duplicate flag"); break; }
        seen |= bit;
        trailing_minus = false;
        if enable != (bit == ASCII) { mode |= bit; } else { mode &= ~bit; }
    }
    fail(p,"unterminated flag group");
    return mode, 0, false;
}

fn repeat_count(p: Program&, src: const u8[:]) -> i64 {
    while hx::char_is_space(peek(p,src)) { let _ = take_char(p,src); }
    var count = 0;
    let start = p.at;
    while p.at < src.len && src[p.at] >= '0' && src[p.at] <= '9' {
        count = count * 10 + (src[p.at] - '0');
        p.at += 1;
        if count > MAX_REPEAT { fail(p,"repetition count too large"); return 0; }
    }
    if p.at == start { fail(p,"missing repetition count"); }
    while hx::char_is_space(peek(p,src)) { let _ = take_char(p,src); }
    return count;
}

fn quantify(p: Program&, src: const u8[:], flags: i64, child: i64) -> i64 {
    skip_extended(p,src,flags);
    let c = peek(p,src);
    if c != '*' && c != '+' && c != '?' && c != '{' { return child; }
    p.at += 1;
    var low = if c == '+' { 1 } else { 0 };
    var high = if c == '?' { 1 } else { -1 };
    if c == '{' {
        low = repeat_count(p,src);
        high = low;
        if eat(p,src,',') {
            if peek(p,src) == '}' { high = -1; } else { high = repeat_count(p,src); }
        }
        if !eat(p,src,'}') || (high != -1 && high < low) { fail(p,"invalid repetition range"); }
    }
    let greedy = eat(p,src,'?') == ((flags & UNGREEDY) != 0);
    return add_node(p,Node { kind: Kind.Repeat, value: child, low: low, high: high, greedy: greedy, .. });
}

recursive fn expression(p: Program&, src: const u8[:], inherited: i64, depth: i64) -> i64 {
    if depth > MAX_DEPTH { fail(p,"too many nested groups"); return -1; }
    var flags = inherited;
    var seq = -1;
    var alternatives = -1;
    while p.error.len == 0 {
        skip_extended(p,src,flags);
        let c = peek(p,src);
        if c < 0 || c == ')' || c == '|' {
            if c != '|' && alternatives < 0 { return seq; }
            alternatives = add_node(p,Node { kind: Kind.Sequence, value: seq, next: alternatives, .. });
            if c != '|' { return add_node(p,Node { kind: Kind.Choice, value: alternatives, .. }); }
            p.at += 1;
            seq = -1;
            continue;
        }
        let _ = take_char(p,src);
        var atom = Node { kind: Kind.Literal, value: c, flags: flags, .. };
        if c == '(' {
            let mode, group, flag_only = group_start(p,src,flags);
            if flag_only { flags = mode; continue; }
            let contents = expression(p,src,mode,depth+1);
            if !eat(p,src,')') { fail(p,"unclosed group"); break; }
            atom = Node { kind: Kind.Group, value: contents, group: group, .. };
        } else if c == '[' {
            atom.kind = Kind.Class;
            atom.value = parse_class(p,src,flags,1);
        } else if c == '\\' {
            atom = escaped_node(p,src,flags);
        } else if c == '.' {
            if (flags & ASCII) != 0 { fail(p,"dot can match invalid UTF-8"); }
            atom.kind = Kind.Dot;
        }
        else if c == '^' || c == '$' {
            atom.kind = Kind.Look;
            atom.value = if c == '^' { BEGIN_LINE } else { END_LINE };
        } else if c == '*' || c == '?' || c == '+' || c == '{' {
            fail(p,"repetition has no operand");
            break;
        }
        if p.error.len != 0 { break; }
        var node = add_node(p,atom);
        var count = 0;
        while node >= 0 && p.error.len == 0 {
            let next = quantify(p,src,flags,node);
            if next == node { break; }
            node = next;
            count += 1;
            if count > MAX_DEPTH { fail(p,"too many nested repetitions"); }
        }
        if node < 0 || p.error.len > 0 { break; }
        p.nodes[node].next = seq;
        seq = node;
    }
    return seq;
}
