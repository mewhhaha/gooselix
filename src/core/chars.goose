// Port of helix-core/src/chars.rs. Scalars and byte offsets use i64 so -1 can
// stand for EOF, outside the Unicode range. Ill-formed bytes remain editable.
namespace hx;

import std;
import binary;
import core.unicode_tables;

fn valid_utf8(text: const u8[:]) -> bool { valid_bytes(text) == text.len }

// Offset of the first invalid sequence, or the end of a well-formed slice.
fn valid_bytes(text: const u8[:]) -> i64 {
    var p = 0;
    while p < text.len {
        if text[p] < 128 {
            const HIGH: u64 = 0x8080808080808080;
            while p+32 <= text.len && ((binary::u64le(text, p) | binary::u64le(text, p+8) |
                                        binary::u64le(text, p+16) | binary::u64le(text, p+24)) & HIGH) == 0 { p += 32; }
            while p+8 <= text.len && (binary::u64le(text, p) & HIGH) == 0 { p += 8; }
            if p < text.len && text[p] < 128 { p += 1; }
            continue;
        }
        // Most text in Asian scripts takes three bytes per scalar. The two
        // excluded leads can start overlong forms and surrogates.
        if text[p] > 0xE0 && text[p] != 0xED && p+4 <= text.len &&
           (binary::u32le(text,p)&0xC0C0F0) == 0x8080E0 { p += 3; continue; }
        let _,q = decode_char(text,p);
        if q <= p+1 { return p; }
        p = q;
    }
    return p;
}

// `==` compares slices byte by byte, which shows in whole documents.
fn same_text(a: const u8[:], b: const u8[:]) -> bool {
    a.len == b.len && equal_prefix(a,b) == a.len
}

// The number of equal bytes at the start of two texts.
fn equal_prefix(a: const u8[:], b: const u8[:]) -> i64 {
    let n = min(a.len,b.len);
    var p = 0;
    while p+32 <= n && ((binary::u64le(a,p)^binary::u64le(b,p)) | (binary::u64le(a,p+8)^binary::u64le(b,p+8)) |
                        (binary::u64le(a,p+16)^binary::u64le(b,p+16)) |
                        (binary::u64le(a,p+24)^binary::u64le(b,p+24))) == 0 { p += 32; }
    while p < n && a[p] == b[p] { p += 1; }
    p
}

// Editor selections use UTF-8 byte offsets while Helix reports Unicode
// scalar counts. A continuation byte has high bits 10. Identify all eight
// lanes independently and subtract their count from the byte length.
inline fn utf8_continuations(word: u64) -> u64 {
    ((word & ~(word << 1)) >> 7) & 0x0101010101010101
}

fn utf8_length(text: const u8[:]) -> i64 {
    var count = text.len;
    var at = 0;
    while at+8 <= text.len {
        // Sum up to 248 bytes per batch so the horizontal sum fits
        // in one byte even on a run of all continuation bytes.
        let end = min(text.len,at+248);
        var lanes: u64 = 0;
        while at+32 <= end {
            lanes += utf8_continuations(binary::u64le(text,at)) + utf8_continuations(binary::u64le(text,at+8));
            lanes += utf8_continuations(binary::u64le(text,at+16)) + utf8_continuations(binary::u64le(text,at+24));
            at += 32;
        }
        while at+8 <= end {
            lanes += utf8_continuations(binary::u64le(text,at));
            at += 8;
        }
        count -= ((lanes * 0x0101010101010101) >> 56) as i64;
    }
    while at < text.len {
        if (text[at]&192) == 128 { count -= 1; }
        at += 1;
    }
    count
}

// Advance through valid UTF-8 by a scalar count. A probe of n bytes
// contains at most n leaders. Finish the last scalar, then advance by
// the number of missing leaders. Each byte is visited at most once.
fn utf8_offset(text: const u8[:], ordinal: i64) -> i64 {
    var at = 0;
    var left = ordinal;
    while left > 0 {
        if left > text.len-at { return -1; }
        let end = at+left;
        left -= utf8_length(text[at..end]);
        at = end;
        while at < text.len && (text[at]&192) == 128 { at += 1; }
    }
    return at;
}

fn decode_char(text: const u8[:], pos: i64) -> i64, i64 {
    if pos < 0 || pos >= text.len { return -1, clamp(pos, 0, text.len); }
    let b: i64 = text[pos];
    if b < 128 { return b, pos + 1; }
    if b < 194 || b > 244 { return 0xFFFD, pos + 1; }
    let size = if b < 224 { 2 } else if b < 240 { 3 } else { 4 };
    if pos + size > text.len { return 0xFFFD, pos + 1; }
    var cp = b & (127 >> size);
    for i in 1..size {
        let c: i64 = text[pos + i];
        if (c & 192) != 128 { return 0xFFFD, pos + 1; }
        cp = (cp << 6) | (c & 63);
    }
    if (size == 3 && cp < 0x800) || (size == 4 && cp < 0x10000) ||
       (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF {
        return 0xFFFD, pos + 1;
    }
    return cp, pos + size;
}

fn char_at(text: const u8[:], pos: i64) -> i64 {
    if pos >= 0 && pos < text.len && text[pos] < 128 { return text[pos]; }
    let ch, _ = decode_char(text, pos);
    return ch;
}

fn next_char(text: const u8[:], pos: i64) -> i64 {
    if pos >= 0 && pos < text.len && text[pos] < 128 { return pos + 1; }
    let _, p = decode_char(text, pos);
    return p;
}

fn prev_char(text: const u8[:], pos: i64) -> i64 {
    let end = min(pos, text.len);
    if end <= 0 { return 0; }
    var p = end - 1;
    if text[p] < 128 { return p; }
    while p > 0 && end - p < 4 && (text[p] & 192) == 128 { p -= 1; }
    if next_char(text, p) >= end { return p; }
    return end - 1;
}

fn floor_char(text: const u8[:], pos: i64) -> i64 {
    if pos >= text.len { return text.len; }
    if pos <= 0 { return 0; }
    if (text[pos] & 192) != 128 { return pos; }
    return prev_char(text, pos + 1);
}

fn char_before(text: const u8[:], pos: i64) -> i64 {
    if pos <= 0 { return -1; }
    return char_at(text, prev_char(text, pos));
}

// Return the greatest index whose start is <= ch, or -1 if none.
fn table_index(starts: const i32[:], ch: i64) -> i64 {
    var a = 0;
    var b = starts.len;
    while a < b {
        let m = (a + b) / 2;
        if starts[m] <= ch { a = m + 1; } else { b = m; }
    }
    return a - 1;
}

// The generated tables intern 256-codepoint pages and four-codepoint
// groups. Property lookup needs three bounded loads for every script.
inline fn unicode_attrs(ch: i64) -> i64 {
    if ch < 0 || ch > 0x10FFFF { return 0; }
    let page = ucd::PAGES[ch >> 8] as i64;
    let group = ucd::GROUPS[page*64 + ((ch >> 2) & 63)] as i64;
    return ucd::ATTRS[group*4 + (ch & 3)];
}

fn char_category_id(ch: i64) -> i64 { (unicode_attrs(ch) >> 16) & 31 }
fn char_script_id(ch: i64) -> i64 { (unicode_attrs(ch) >> 21) & 255 }
fn char_is_lowercase(ch: i64) -> bool {
    if ch < 128 { return ch >= 'a' && ch <= 'z'; }
    return (unicode_attrs(ch) & 256) != 0;
}

fn char_is_uppercase(ch: i64) -> bool {
    if ch < 128 { return ch >= 'A' && ch <= 'Z'; }
    return (unicode_attrs(ch) & 512) != 0;
}

fn char_is_alphabetic(ch: i64) -> bool {
    if ch < 128 { return char_is_lowercase(ch) || char_is_uppercase(ch); }
    return (unicode_attrs(ch) & 128) != 0;
}

fn char_is_numeric(ch: i64) -> bool {
    if ch < 128 { return ch >= '0' && ch <= '9'; }
    let gc = char_category_id(ch);
    return gc >= 9 && gc <= 11;
}

fn char_is_word(ch: i64) -> bool {
    ch == '_' || char_is_alphabetic(ch) || char_is_numeric(ch)
}

fn char_is_line_ending(ch: i64) -> bool { ch == '\n' }

// char::is_whitespace() in Rust includes line endings.
fn char_is_space(ch: i64) -> bool {
    if ch < 128 { return ch == ' ' || (ch >= '\t' && ch <= '\r'); }
    return (unicode_attrs(ch) & 1024) != 0;
}

// Helix's non-line-breaking definition includes zero-width spaces.
fn char_is_whitespace(ch: i64) -> bool {
    if ch < 128 { return ch == '\t' || ch == ' '; }
    return ch == 0xA0 || ch == 0x180E || ch == 0x202F || ch == 0x205F ||
           ch == 0x3000 || ch == 0xFEFF || (ch >= 0x2000 && ch <= 0x200B);
}

fn char_is_punctuation(ch: i64) -> bool {
    if ch < 128 {
        return ch >= '!' && ch <= '~' && !char_is_alphabetic(ch) && !char_is_numeric(ch);
    }
    // All punctuation categories plus math, currency and modifier symbols.
    let gc = char_category_id(ch);
    return gc >= 12 && gc <= 21;
}

enum CharCategory { Whitespace, Eol, Word, Punctuation, Unknown }

fn categorize_char(ch: i64) -> CharCategory {
    if char_is_line_ending(ch) { return CharCategory.Eol; }
    if char_is_space(ch) { return CharCategory.Whitespace; }
    if char_is_word(ch) { return CharCategory.Word; }
    if char_is_punctuation(ch) { return CharCategory.Punctuation; }
    return CharCategory.Unknown;
}

fn case_mapping(ch: i64, src: const i32[:], dst: const i32[:]) -> i64 {
    let i = table_index(src, ch);
    if i >= 0 && src[i] == ch { return dst[i]; }
    return ch;
}

fn simple_case_fold(ch: i64) -> i64 {
    if ch < 128 { return if char_is_uppercase(ch) { ch + 32 } else { ch }; }
    return case_mapping(ch, ucd::FOLD_SRC, ucd::FOLD_DST);
}

fn append_mapping(out: u8[>..]&, mapped: i64, expansions: const i32[:]) {
    if mapped >= 0 { push_utf8(out, mapped); return; }
    let i = -1 - mapped;
    for j in expansions[i] { push_utf8(out, expansions[i + j + 1]); }
}

fn append_uppercase(out: u8[>..]&, ch: i64) {
    if ch < 0 { return; }
    if ch < 128 { out.push((if char_is_lowercase(ch) { ch - 32 } else { ch }) as u8); return; }
    append_mapping(out, case_mapping(ch, ucd::UPPER_SRC, ucd::UPPER_DST), ucd::UPPER_EXPANSIONS);
}

fn append_lowercase(out: u8[>..]&, ch: i64) {
    if ch < 0 { return; }
    if ch < 128 { out.push(simple_case_fold(ch) as u8); return; }
    append_mapping(out, case_mapping(ch, ucd::LOWER_SRC, ucd::LOWER_DST), ucd::LOWER_EXPANSIONS);
}
