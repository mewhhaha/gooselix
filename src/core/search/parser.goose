// Recursive descent for expressions and nested classes. Repetitions and
// sequences are iterative. Parser depth and compiled work are bounded.
namespace hxre;

import std;
import core.chars;
import core.search.classes;
import core.search.program;

fn hex_escape(p: Program&, src: const u8[:], c: i64, flags: i64) -> i64 {
    let braced = eat(p, src, '{');
    let digits = if c == 'x' { 2 } else if c == 'u' { 4 } else { 8 };
    var value = 0;
    var n = 0;
    skip_extended(p, src, flags);
    // A braced escape accepts any number of leading zeros.
    while (braced || n < digits) && p.at < src.len {
        let v = ascii::hex_value(src[p.at]);
        if v < 0 { break; }
        value = value * 16 + v;
        if value > 0x10FFFF { break; }
        n += 1;
        p.at += 1;
        skip_extended(p, src, flags);
    }
    if n == 0 || (!braced && n != digits) || (braced && !eat(p, src, '}')) ||
       (value >= 0xD800 && value <= 0xDFFF) || value > 0x10FFFF {
        fail(p, "invalid hexadecimal escape");
        return 0;
    }
    return value;
}

// A plain scalar is also a valid endpoint of a range. A property or a
// Perl class cannot be used as an endpoint.
fn escaped_member(p: Program&, src: const u8[:], flags: i64) -> Member {
    let c = take_char(p, src);
    if c < 0 { fail(p, "incomplete escape"); return char_range(0, 0); }
    if c == 'd' || c == 'D' || c == 'w' || c == 'W' || c == 's' || c == 'S' {
        let id = if c == 'w' || c == 'W' { WORD } else if c == 'd' || c == 'D' { DIGIT } else { SPACE };
        var m = property(id);
        m.invert = c >= 'A' && c <= 'Z';
        if m.invert && !p.workspace && (flags & ASCII) != 0 { fail(p, "class can match invalid UTF-8"); }
        return m;
    }
    if c == 'p' || c == 'P' {
        if (flags & ASCII) != 0 { fail(p, "Unicode class in ASCII mode"); }
        skip_extended(p, src, flags);
        let braced = eat(p, src, '{');
        var prop: u8[>..] = [];
        if braced {
            skip_extended(p, src, flags);
            while p.at < src.len && src[p.at] != '}' {
                let at = p.at;
                let _ = take_char(p, src);
                prop.append(src[at..p.at]);
                skip_extended(p, src, flags);
            }
        } else if p.at < src.len {
            let at = p.at;
            let _ = take_char(p, src);
            prop.append(src[at..p.at]);
        }
        var m = unicode_property(p, prop);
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
        skip_extended(p, src, flags);
        let byte = c == 'x' && peek(p, src) != '{';
        ch = hex_escape(p, src, c, flags);
        if byte && ch > 127 && (flags & ASCII) != 0 {
            if !p.workspace { fail(p, "escape can match invalid UTF-8"); }
            return Member { kind:Test.Range, a:ch, b:ch, raw_byte:true, .. };
        }
    }
    else if c >= '0' && c <= '9' { fail(p, "backreferences are unsupported"); }
    else if c > 127 || c == '<' || c == '>' || hx::char_is_alphabetic(c) { fail(p, "unrecognized escape"); }
    return char_range(ch, ch);
}

fn class_atom(p: Program&, src: const u8[:], flags: i64) -> Member {
    if eat(p, src, '\\') { return escaped_member(p, src, flags); }
    let ch = take_char(p, src);
    if ch < 0 { fail(p, "unterminated character class"); }
    return char_range(ch, ch);
}

fn posix_class(p: Program&, src: const u8[:]) -> Member, bool {
    let start = p.at;
    p.at += 2;
    let inverse = eat(p, src, '^');
    let first = p.at;
    while p.at < src.len && src[p.at] != ':' && src[p.at] != ']' { p.at += 1; }
    if peek_two(p, src, ':', ']') {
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
    if chain < 0 { return member(p, char_range(1, 0)); }
    if p.members[chain].next == -1 { return chain; }
    return member(p, Member { kind: Test.Union, a: chain, .. });
}

// regex-syntax checks the height of the parsed tree. Our parser stores
// concatenation, class unions and alternatives as linked sequences, so
// account for their implicit parent when there is more than one child.
struct Shape { parts: i64 = 0, depth: i64 = 0, consumes: bool = false }

fn add_part(s: Shape&, depth: i64, consumes: bool = false) {
    s.parts += 1;
    s.depth = max(s.depth, depth);
    s.consumes = s.consumes || consumes;
}

fn tree_height(s: Shape) -> i64 {
    if s.parts > 1 { return s.depth+1; }
    return s.depth;
}

fn set_height(left: i64, right: Shape) -> i64 {
    if left < 0 { return tree_height(right); }
    return max(left, tree_height(right))+1;
}

// regex-syntax 0.8.11 peek_space treats the first # as a marker,
// then examines the next non-space character, even inside a comment.
// Consuming the endpoint still skips complete comments.
fn range_follows(src: const u8[:], at: i64, flags: i64) -> bool {
    if at >= src.len || src[at] != '-' { return false; }
    var i = at+1;
    if (flags & EXTENDED) != 0 {
        var marker = false;
        while i < src.len {
            let c, next = hx::decode_char(src, i);
            if c == '#' && !marker { marker = true; }
            else if !hx::char_is_space(c) { break; }
            i = next;
        }
    }
    return i == src.len || (src[i] != ']' && src[i] != '-');
}

// Each nested class is a union of ranges and predicates. Binary set
// operators act on complete unions, in left-to-right order.
recursive fn parse_class(p: Program&, src: const u8[:], flags: i64, depth: i64) -> i64, i64 {
    if depth > MAX_DEPTH { fail(p, "too many nested character classes"); return -1, 0; }
    skip_extended(p, src, flags);
    let inverse = eat(p, src, '^');
    if inverse && !p.workspace && (flags & ASCII) != 0 { fail(p, "class can match invalid UTF-8"); }
    var chain = -1;
    var left = -1;
    var op = Test.Union;
    var left_depth = -1;
    var right_depth = Shape {};
    // Only the leading dashes and the very first closing bracket
    // are literals before range or set-operator parsing starts.
    skip_extended(p, src, flags);
    while eat(p, src, '-') {
        chain = member(p, char_range('-', '-'));
        add_part(right_depth, 0);
        skip_extended(p, src, flags);
    }
    if chain < 0 && eat(p, src, ']') { chain = member(p, char_range(']', ']')); add_part(right_depth, 0); }
    while p.error.len == 0 {
        skip_extended(p, src, flags);
        if p.at >= src.len { fail(p, "unterminated character class"); break; }
        if (chain >= 0 || left >= 0) && eat(p, src, ']') {
            var result = class_union(p, chain);
            if left >= 0 { result = member(p, Member { kind: op, a: left, b: result, .. }); }
            if inverse && result >= 0 { p.members[result].invert = !p.members[result].invert; }
            return result, set_height(left_depth, right_depth)+1;
        }
        if peek_two(p, src, '&', '&') || peek_two(p, src, '-', '-') || peek_two(p, src, '~', '~') {
            let right = class_union(p, chain);
            if left >= 0 { left = member(p, Member { kind: op, a: left, b: right, .. }); }
            else { left = right; }
            chain = -1;
            left_depth = set_height(left_depth, right_depth);
            right_depth = Shape {};
            if left_depth + depth > MAX_DEPTH { fail(p, "too many set operators"); return -1, 0; }
            op = if src[p.at] == '&' { Test.Intersect } else if src[p.at] == '-' { Test.Subtract } else { Test.Xor };
            p.at += 2;
            continue;
        }
        var idx = -1;
        var height = 0;
        if peek_two(p, src, '[', ':') {
            let item, ok = posix_class(p, src);
            if ok {
                if item.invert && !p.workspace && (flags & ASCII) != 0 { fail(p, "class can match invalid UTF-8"); }
                idx = member(p, item);
            }
        }
        if idx < 0 {
            if eat(p, src, '[') {
                idx, height = parse_class(p, src, flags, depth + 1);
            } else {
                var item = class_atom(p, src, flags);
                skip_extended(p, src, flags);
                if range_follows(src, p.at, flags) {
                    p.at += 1;
                    skip_extended(p, src, flags);
                    let end = class_atom(p, src, flags);
                    if item.kind != Test.Range || end.kind != Test.Range || end.a < item.a {
                        fail(p, "invalid character class range");
                    }
                    if (flags & ASCII) != 0 && item.a >= 128 && !item.raw_byte {
                        fail(p, "non-ASCII range in byte mode");
                    }
                    item.b = end.a;
                    item.raw_byte = end.raw_byte;
                }
                if item.kind == Test.Range && item.b >= 128 && !item.raw_byte && (flags & ASCII) != 0 {
                    fail(p, "non-ASCII range in byte mode");
                }
                idx = member(p, item);
            }
        }
        if idx < 0 { break; }
        add_part(right_depth, height);
        p.members[idx].next = chain;
        chain = idx;
    }
    return -1, 0;
}

fn escaped_node(p: Program&, src: const u8[:], flags: i64) -> Node {
    let c = peek(p, src);
    if c == 'A' || c == 'z' || c == 'b' || c == 'B' || c == '<' || c == '>' {
        p.at += 1;
        var assertion = if c == 'A' { BEGIN_TEXT } else if c == 'z' { END_TEXT }
                        else if c == 'b' { BOUNDARY } else if c == 'B' { NOT_BOUNDARY }
                        else if c == '<' { BEGIN_WORD } else { END_WORD };
        if c == 'b' && p.at < src.len && src[p.at] == '{' {
            let brace = p.at;
            p.at += 1;
            skip_extended(p, src, flags);
            var name: u8[>..] = [];
            while p.at < src.len && (hx::char_is_alphabetic(src[p.at]) || src[p.at] == '-') {
                name.push(src[p.at]);
                p.at += 1;
                skip_extended(p, src, flags);
            }
            if name.len == 0 {
                p.at = brace;
                return Node { kind: Kind.Look, value: assertion, flags: flags, .. };
            }
            if name == "start" { assertion = BEGIN_WORD; }
            else if name == "end" { assertion = END_WORD; }
            else if name == "start-half" { assertion = BEGIN_HALF; }
            else if name == "end-half" { assertion = END_HALF; }
            else { fail(p, "invalid word boundary"); }
            if !eat(p, src, '}') { fail(p, "unterminated word boundary"); }
        }
        return Node { kind: Kind.Look, value: assertion, flags: flags, .. };
    }
    let m = escaped_member(p, src, flags);
    if m.kind == Test.Range {
        let mode = if m.raw_byte { flags|BYTE_MATCH } else { flags };
        return Node { kind: Kind.Literal, value: m.a, flags: mode, .. };
    }
    return Node { kind: Kind.Class, value: member(p, m), flags: flags, .. };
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
    skip_extended(p, src, flags);
    if !eat(p, src, '?') { return flags, add_group(p, ""), false; }
    if eat(p, src, ':') { return flags, 0, false; }
    if peek_two(p, src, 'P', '<') { p.at += 1; }
    if eat(p, src, '<') {
        let start = p.at;
        while p.at < src.len && src[p.at] != '>' {
            let first = p.at == start;
            let c = take_char(p, src);
            if c != '_' && !hx::char_is_alphabetic(c) &&
               (first || (!hx::char_is_numeric(c) && c != '.' && c != '[' && c != ']')) {
                fail(p, "invalid capture name");
                break;
            }
        }
        let name = src[start..p.at];
        if name.len == 0 || !eat(p, src, '>') { fail(p, "invalid capture name"); }
        return flags, add_group(p, name), false;
    }
    var mode = flags;
    var enable = true;
    var seen = 0;
    var trailing_minus = false;
    while p.at < src.len {
        let c = take_char(p, src);
        if c == ')' || c == ':' {
            if seen == 0 || trailing_minus { fail(p, "empty flags"); }
            return mode, 0, c == ')';
        }
        if c == '-' && enable { enable = false; trailing_minus = true; continue; }
        let bit = flag_bit(c);
        if bit == 0 { fail(p, "unrecognized flag or unsupported assertion"); break; }
        if (seen & bit) != 0 { fail(p, "duplicate flag"); break; }
        seen |= bit;
        if bit == IGNORE_CASE { mode &= ~AUTO_CASE; }
        trailing_minus = false;
        if enable != (bit == ASCII) { mode |= bit; } else { mode &= ~bit; }
    }
    fail(p, "unterminated flag group");
    return mode, 0, false;
}

fn repeat_count(p: Program&, src: const u8[:], flags: i64) -> i64 {
    skip_extended(p, src, flags);
    while hx::char_is_space(peek(p, src)) { let _ = take_char(p, src); }
    var count = 0;
    let start = p.at;
    while p.at < src.len && src[p.at] >= '0' && src[p.at] <= '9' {
        count = count * 10 + (src[p.at] - '0');
        p.at += 1;
        skip_extended(p, src, flags);
        if count > 0xffffffff { fail(p, "invalid repetition count"); return 0; }
    }
    if p.at == start { fail(p, "missing repetition count"); }
    while hx::char_is_space(peek(p, src)) { let _ = take_char(p, src); }
    return count;
}

fn quantify(p: Program&, src: const u8[:], flags: i64, child: i64, consumes: bool) -> i64 {
    skip_extended(p, src, flags);
    let c = peek(p, src);
    if c != '*' && c != '+' && c != '?' && c != '{' { return child; }
    p.at += 1;
    var low = if c == '+' { 1 } else { 0 };
    var high = if c == '?' { 1 } else { -1 };
    if c == '{' {
        low = repeat_count(p, src, flags);
        high = low;
        if eat(p, src, ',') {
            skip_extended(p, src, flags);
            if peek(p, src) == '}' { high = -1; } else { high = repeat_count(p, src, flags); }
        }
        if !eat(p, src, '}') || (high != -1 && high < low) { fail(p, "invalid repetition range"); }
        skip_extended(p, src, flags);
    }
    let greedy = eat(p, src, '?') == ((flags & UNGREEDY) != 0);
    // Hir::repetition caps repetitions of a zero-width operand at one.
    // Preserve the optional versus required distinction for captures.
    if !consumes {
        low = min(low, 1);
        if high != 0 { high = 1; }
    }
    return add_node(p, Node { kind: Kind.Repeat, value: child, low: low, high: high, greedy: greedy, .. });
}

// An alternation of single characters is a class. Without this, a|b|c in a
// bounded repetition takes several instructions for each character.
fn choice_node(p: Program&, arms: i64) -> Node {
    let choice = Node { kind: Kind.Choice, value: arms, .. };
    var chain = -1;
    var flags = -1;
    var arm = arms;
    while arm >= 0 && p.error.len == 0 {
        if p.nodes[arm].value < 0 { return choice; }
        let node = p.nodes[p.nodes[arm].value];
        if flags < 0 { flags = node.flags; }
        if node.kind != Kind.Literal || node.next >= 0 || node.flags != flags ||
           (node.value > 127 && (flags & ASCII) != 0) { return choice; }
        chain = member(p, Member { kind: Test.Range, a: node.value, b: node.value, next: chain, .. });
        arm = p.nodes[arm].next;
    }
    return Node { kind: Kind.Class, value: class_union(p, chain), flags: flags, .. };
}

recursive fn expression(p: Program&, src: const u8[:], inherited: i64, depth: i64) -> i64, i64, bool {
    if depth > MAX_DEPTH { fail(p, "too many nested groups"); return -1, 0, false; }
    var flags = inherited;
    var seq = -1;
    var alternatives = -1;
    var concat = Shape {};
    var arms = Shape {};
    while p.error.len == 0 {
        skip_extended(p, src, flags);
        let c = peek(p, src);
        if c < 0 || c == ')' || c == '|' {
            add_part(arms, tree_height(concat), concat.consumes);
            if c != '|' && alternatives < 0 { return seq, tree_height(arms), arms.consumes; }
            alternatives = add_node(p, Node { kind: Kind.Sequence, value: seq, next: alternatives, .. });
            if c != '|' {
                return add_node(p, choice_node(p, alternatives)), tree_height(arms), arms.consumes;
            }
            p.at += 1;
            seq = -1;
            concat = Shape {};
            continue;
        }
        let _ = take_char(p, src);
        var atom = Node { kind: Kind.Literal, value: c, flags: flags, .. };
        var height = 0;
        var consumes = true;
        if c == '(' {
            let mode, group, flag_only = group_start(p, src, flags);
            if flag_only { add_part(concat, 0); flags = mode; continue; }
            let contents, nested, can_consume = expression(p, src, mode, depth+1);
            if !eat(p, src, ')') { fail(p, "unclosed group"); break; }
            height = nested+1;
            consumes = can_consume;
            atom = Node { kind: Kind.Group, value: contents, group: group, .. };
        } else if c == '[' {
            atom.kind = Kind.Class;
            atom.low = p.at-1;
            atom.value, height = parse_class(p, src, flags, depth+1);
            atom.high = p.at;
        } else if c == '\\' {
            atom = escaped_node(p, src, flags);
        } else if c == '.' {
            if !p.workspace && (flags & ASCII) != 0 { fail(p, "dot can match invalid UTF-8"); }
            atom.kind = Kind.Dot;
        }
        else if c == '^' || c == '$' {
            atom.kind = Kind.Look;
            atom.value = if c == '^' { BEGIN_LINE } else { END_LINE };
        } else if c == '*' || c == '?' || c == '+' || c == '{' {
            fail(p, "repetition has no operand");
            break;
        }
        if p.error.len != 0 { break; }
        if atom.kind == Kind.Look { consumes = false; }
        if p.workspace && (flags & ASCII) != 0 &&
           (atom.kind == Kind.Dot || atom.kind == Kind.Class ||
            (atom.kind == Kind.Literal && atom.value <= 127)) {
            atom.flags |= BYTE_MATCH;
        }
        var node = add_node(p, atom);
        while node >= 0 && p.error.len == 0 {
            let next = quantify(p, src, flags, node, consumes);
            if next == node { break; }
            node = next;
            if node >= 0 && p.nodes[node].high == 0 { consumes = false; }
            height += 1;
            if height > MAX_DEPTH { fail(p, "too many nested repetitions"); }
        }
        if node < 0 || p.error.len > 0 { break; }
        add_part(concat, height, consumes);
        p.nodes[node].next = seq;
        seq = node;
    }
    return seq, 0, false;
}
