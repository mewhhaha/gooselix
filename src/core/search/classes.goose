// Unicode-aware predicates used by the search parser and match VM.
namespace hxre;

import std;
import core.chars;
import core.search.unicode;
import core.search.program;

const WORD = 0;
const SPACE = 1;
const DIGIT = 2;
const ANY = 3;

fn unicode_contains(prop: i64, ch: i64) -> bool {
    if ch < 0 { return false; }
    if prop < 0 {
        let i = hx::table_index(regex_ucd::AGE_START,ch);
        return i >= 0 && regex_ucd::AGE[i] <= -prop;
    }
    let a = regex_ucd::OFFSETS[prop];
    let b = regex_ucd::OFFSETS[prop+1];
    let i = hx::table_index(regex_ucd::BOUNDARIES[a..b],ch);
    return (i & 1) == 0;
}

fn word_char(ch: i64, ascii_only: bool) -> bool {
    if ch < 128 { return ch >= 0 && hx::char_is_word(ch); }
    return !ascii_only && unicode_contains(WORD,ch);
}

fn property_matches(prop: i64, ch: i64, flags: i64) -> bool {
    if prop == WORD { return word_char(ch,(flags & ASCII) != 0); }
    if (flags & ASCII) != 0 && ch > 127 { return false; }
    if prop == SPACE { return hx::char_is_space(ch); }
    if prop == DIGIT && ch < 128 { return ch >= '0' && ch <= '9'; }
    return unicode_contains(prop,ch);
}

const POSIX_NAMES: const u8[:][14] = [
    "alnum", "alpha", "ascii", "blank", "cntrl", "digit", "graph",
    "lower", "print", "punct", "space", "upper", "word", "xdigit",
];

fn posix_matches(id: i64, ch: i64) -> bool {
    if ch < 0 || ch >= 128 { return false; }
    return match id {
        0 => hx::char_is_alphabetic(ch) || hx::char_is_numeric(ch),
        1 => hx::char_is_alphabetic(ch),
        2 => true,
        3 => ch == ' ' || ch == '\t',
        4 => ch <= 31 || ch == 127,
        5 => ch >= '0' && ch <= '9',
        6 => ch >= '!' && ch <= '~',
        7 => hx::char_is_lowercase(ch),
        8 => ch >= ' ' && ch <= '~',
        9 => hx::char_is_punctuation(ch),
        10 => hx::char_is_space(ch),
        11 => hx::char_is_uppercase(ch),
        12 => hx::char_is_word(ch),
        13 => ascii::hex_value(ch as u8) >= 0,
        _ => false,
    };
}

fn property(id: i64) -> Member { Member { kind: Test.Property, a: id, .. } }
fn char_range(a: i64, b: i64) -> Member { Member { kind: Test.Range, a: a, b: b, .. } }

// UAX #44 loose matching. Match the property and value separately to
// handle optional "Is" prefixes on either side of a separator.
fn normalize_property(text: const u8[:], out: u8[>..]&) {
    let prefix = text.len >= 2 && (text[0] | 32) == 'i' && (text[1] | 32) == 's';
    let first = out.len;
    for ch in text[if prefix { 2 } else { 0 }..] {
        if ch != '_' && ch != '-' && ch != ' ' && ch < 128 { out.push(hx::simple_case_fold(ch) as u8); }
    }
    if prefix && out[first..] == "c" { out.pop_n(1); out.append("isc"); }
}

fn unicode_property(p: Program&, src: const u8[:]) -> Member {
    var name: u8[>..] = [];
    var offset = 0;
    var negate = false;
    for c,i in src {
        if c != '=' && c != ':' { continue; }
        negate = i > 0 && src[i-1] == '!' && c == '=';
        normalize_property(src[..if negate { i-1 } else { i }],name);
        name.push('=');
        offset = i+1;
        break;
    }
    normalize_property(src[offset..],name);
    var a = 0;
    var b = regex_ucd::ALIASES.len;
    while a < b {
        let mid = (a+b)/2;
        let cmp = compare(regex_ucd::ALIASES[mid],name);
        if cmp < 0 { a = mid+1; }
        else if cmp > 0 { b = mid; }
        else {
            var value = property(regex_ucd::PROPERTY[mid]);
            value.invert = negate;
            return value;
        }
    }
    fail(p,"unknown Unicode class");
    return property(ANY);
}

fn next_fold(ch: i64) -> i64 {
    return hx::case_mapping(ch,regex_ucd::FOLD_FROM,regex_ucd::FOLD_TO);
}

// Canonical representatives for Unicode simple-fold equivalence classes.
// ASCII letters always canonicalize to lowercase for literal searches.
fn fold(ch: i64, flags: i64) -> i64 {
    if (flags & IGNORE_CASE) == 0 { return ch; }
    if ch < 128 { return hx::simple_case_fold(ch); }
    if (flags & ASCII) != 0 { return ch; }
    var canonical = ch;
    var other = next_fold(ch);
    while other != ch {
        if other < 128 { return hx::simple_case_fold(other); }
        canonical = min(canonical,other);
        other = next_fold(other);
    }
    return canonical;
}

fn basic_match(m: Member, ch: i64, flags: i64) -> bool {
    if m.kind == Test.Range { return ch >= m.a && ch <= m.b; }
    if m.kind == Test.Property { return property_matches(m.a,ch,flags); }
    if m.kind == Test.Posix { return posix_matches(m.a,ch); }
    return false;
}

fn simple_match(m: Member, ch: i64, flags: i64) -> bool {
    if basic_match(m,ch,flags) { return true; }
    if (flags & IGNORE_CASE) == 0 { return false; }
    if ch < 128 {
        if !hx::char_is_alphabetic(ch) { return false; }
        if basic_match(m,ch ^ 32,flags) { return true; }
        if (ch | 32) != 'k' && (ch | 32) != 's' { return false; }
    }
    if (flags & ASCII) != 0 { return false; }
    var other = next_fold(ch);
    while other != ch {
        if basic_match(m,other,flags) { return true; }
        other = next_fold(other);
    }
    return false;
}

recursive fn member_matches(p: const Program&, index: i64, ch: i64, flags: i64) -> bool {
    let m = p.members[index];
    var yes = false;
    if m.kind == Test.Union {
        var i = m.a;
        while i >= 0 {
            if member_matches(p, i, ch, flags) { yes = true; break; }
            i = p.members[i].next;
        }
    } else if m.kind == Test.Intersect {
        yes = member_matches(p,m.a,ch,flags) && member_matches(p,m.b,ch,flags);
    } else if m.kind == Test.Subtract {
        yes = member_matches(p,m.a,ch,flags) && !member_matches(p,m.b,ch,flags);
    } else if m.kind == Test.Xor {
        yes = member_matches(p,m.a,ch,flags) != member_matches(p,m.b,ch,flags);
    } else { yes = simple_match(m, ch, flags); }
    return yes != m.invert;
}
