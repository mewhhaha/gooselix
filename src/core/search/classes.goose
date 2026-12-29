// Unicode-aware predicates used by the search parser and match VM.
namespace hxre;

import std;
import core.chars;
import core.unicode_tables;
import core.search.program;

const WORD = 0;
const SPACE = 1;
const DIGIT = 2;
const ALPHA = 3;
const LOWER = 4;
const UPPER = 5;
const ANY = 6;
const ASSIGNED = 7;
const EMOJI = 8;
const PICTOGRAPH = 9;
const ASCII_ONLY = 10;
const CASED = 11;
const IGNORABLE = 12;
const JOIN_CONTROL = 13;
const ID_START = 14;
const ID_CONTINUE = 15;

fn word_char(ch: i64, ascii_only: bool) -> bool {
    if ch < 0 { return false; }
    if ch < 128 { return hx::char_is_word(ch); }
    if ascii_only { return false; }
    let attrs = hx::unicode_attrs(ch);
    let gc = (attrs >> 16) & 31;
    return (attrs & 128) != 0 || (gc >= 6 && gc <= 9) || gc == 12 || ch == 0x200C || ch == 0x200D;
}

fn property_matches(prop: i64, ch: i64, flags: i64) -> bool {
    let ascii_only = (flags & ASCII) != 0;
    if prop == WORD { return word_char(ch, ascii_only); }
    if ascii_only && ch > 127 { return false; }
    if prop == SPACE { return hx::char_is_space(ch); }
    if prop == DIGIT {
        if ch < 128 { return ch >= '0' && ch <= '9'; }
        return hx::char_category_id(ch) == 9;
    }
    if prop == ALPHA { return hx::char_is_alphabetic(ch); }
    if prop == LOWER { return hx::char_is_lowercase(ch); }
    if prop == UPPER { return hx::char_is_uppercase(ch); }
    if prop == ANY { return true; }
    if prop == ASSIGNED { return hx::char_category_id(ch) != 0; }
    if prop == EMOJI { return (hx::unicode_attrs(ch) & 0x40000000) != 0; }
    if prop == PICTOGRAPH { return (hx::unicode_attrs(ch) & 64) != 0; }
    if prop == ASCII_ONLY { return ch < 128; }
    if prop == CASED { return (hx::unicode_attrs(ch) & 2048) != 0; }
    if prop == IGNORABLE { return (hx::unicode_attrs(ch) & 0x20000000) != 0; }
    if prop == JOIN_CONTROL { return ch == 0x200C || ch == 0x200D; }
    if prop == ID_START { return hx::char_is_alphabetic(ch); }
    if prop == ID_CONTINUE { return word_char(ch, false); }
    return false;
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

// Unicode loose matching for property names ignores spaces, underscores,
// hyphens and ASCII letter case.
fn prop_eq(a: const u8[:], b: const u8[:]) -> bool {
    var i = 0;
    var j = 0;
    while i < a.len || j < b.len {
        while i < a.len && (a[i] == '_' || a[i] == '-' || a[i] == ' ') { i += 1; }
        while j < b.len && (b[j] == '_' || b[j] == '-' || b[j] == ' ') { j += 1; }
        if i >= a.len || j >= b.len { return i == a.len && j == b.len; }
        if (a[i] | 32) != (b[j] | 32) { return false; }
        i += 1;
        j += 1;
    }
    return true;
}

const GC_NAMES: const u8[:][30] = [
    "Unassigned", "UppercaseLetter", "LowercaseLetter", "TitlecaseLetter",
    "ModifierLetter", "OtherLetter", "NonspacingMark", "SpacingMark", "EnclosingMark",
    "DecimalNumber", "LetterNumber", "OtherNumber", "ConnectorPunctuation", "DashPunctuation",
    "OpenPunctuation", "ClosePunctuation", "InitialPunctuation", "FinalPunctuation", "OtherPunctuation",
    "MathSymbol", "CurrencySymbol", "ModifierSymbol", "OtherSymbol",
    "SpaceSeparator", "LineSeparator", "ParagraphSeparator", "Control", "Format", "Surrogate", "PrivateUse",
];

fn category(a: i64, b: i64) -> Member { Member { kind: Test.Category, a: a, b: b, .. } }
fn property(id: i64) -> Member { Member { kind: Test.Property, a: id, .. } }
fn char_range(a: i64, b: i64) -> Member { Member { kind: Test.Range, a: a, b: b, .. } }

fn unicode_property(p: Program&, src: const u8[:]) -> Member {
    var offset = 0;
    var script = false;
    for c, i in src {
        if c != '=' && c != ':' { continue; }
        script = prop_eq(src[..i], "script") || prop_eq(src[..i], "sc");
        if !script && !prop_eq(src[..i], "gc") && !prop_eq(src[..i], "GeneralCategory") {
            fail(p, "unknown Unicode property");
        }
        offset = i + 1;
        break;
    }
    let name = src[offset..];
    if !script {
        if prop_eq(name, "L") || prop_eq(name, "Letter") { return category(1,5); }
        if prop_eq(name, "LC") || prop_eq(name, "CasedLetter") { return category(1,3); }
        if prop_eq(name, "M") || prop_eq(name, "Mark") { return category(6,8); }
        if prop_eq(name, "N") || prop_eq(name, "Number") { return category(9,11); }
        if prop_eq(name, "P") || prop_eq(name, "Punctuation") || prop_eq(name, "Punct") { return category(12,18); }
        if prop_eq(name, "S") || prop_eq(name, "Symbol") { return category(19,22); }
        if prop_eq(name, "Z") || prop_eq(name, "Separator") { return category(23,25); }
        if prop_eq(name, "C") || prop_eq(name, "Other") { return category(26,30); }
        for short, i in ucd::CATEGORIES {
            if prop_eq(name, short) || prop_eq(name, GC_NAMES[i]) { return category(i,i); }
        }
        if prop_eq(name, "WhiteSpace") || prop_eq(name, "Space") { return property(SPACE); }
        if prop_eq(name, "Digit") || prop_eq(name, "DecimalDigitNumber") { return property(DIGIT); }
        if prop_eq(name, "Alphabetic") || prop_eq(name, "Alpha") { return property(ALPHA); }
        if prop_eq(name, "Lowercase") || prop_eq(name, "Lower") { return property(LOWER); }
        if prop_eq(name, "Uppercase") || prop_eq(name, "Upper") { return property(UPPER); }
        if prop_eq(name, "Any") { return property(ANY); }
        if prop_eq(name, "Assigned") { return property(ASSIGNED); }
        if prop_eq(name, "Emoji") { return property(EMOJI); }
        if prop_eq(name, "ExtendedPictographic") || prop_eq(name, "ExtPict") { return property(PICTOGRAPH); }
        if prop_eq(name, "ASCII") { return property(ASCII_ONLY); }
        if prop_eq(name, "Cased") { return property(CASED); }
        if prop_eq(name, "DefaultIgnorableCodePoint") { return property(IGNORABLE); }
        if prop_eq(name, "JoinControl") { return property(JOIN_CONTROL); }
        if prop_eq(name, "XIDStart") || prop_eq(name, "IDStart") { return property(ID_START); }
        if prop_eq(name, "XIDContinue") || prop_eq(name, "IDContinue") { return property(ID_CONTINUE); }
    }
    for value, i in ucd::SCRIPTS {
        if prop_eq(name, value) || prop_eq(name, ucd::SCRIPT_CODES[i]) {
            return Member { kind: Test.Script, a: i, .. };
        }
    }
    fail(p, "unknown Unicode class");
    return property(ANY);
}

fn fold(ch: i64, flags: i64) -> i64 {
    if (flags & IGNORE_CASE) == 0 || (ch > 127 && (flags & ASCII) != 0) { return ch; }
    return hx::simple_case_fold(ch);
}

fn basic_match(m: Member, ch: i64, flags: i64) -> bool {
    if m.kind == Test.Range { return ch >= m.a && ch <= m.b; }
    if m.kind == Test.Property { return property_matches(m.a, ch, flags); }
    if m.kind == Test.Category {
        let gc = hx::char_category_id(ch);
        return (gc >= m.a && gc <= m.b) || (m.b == 30 && gc == 0);
    }
    if m.kind == Test.Script { return hx::char_script_id(ch) == m.a; }
    if m.kind == Test.Posix { return posix_matches(m.a, ch); }
    return false;
}

fn simple_match(m: Member, ch: i64, flags: i64) -> bool {
    if basic_match(m, ch, flags) { return true; }
    if (flags & IGNORE_CASE) == 0 || (ch > 127 && (flags & ASCII) != 0) { return false; }
    let folded = fold(ch, flags);
    if folded != ch && basic_match(m, folded, flags) { return true; }
    if m.kind == Test.Range && m.a == m.b { return folded == fold(m.a, flags); }
    if folded >= 'a' && folded <= 'z' && basic_match(m, folded - 32, flags) { return true; }
    if (flags & ASCII) == 0 {
        let upper = hx::case_mapping(folded, ucd::UPPER_SRC, ucd::UPPER_DST);
        if upper >= 0 && upper != folded && fold(upper, flags) == folded {
            return basic_match(m, upper, flags);
        }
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
