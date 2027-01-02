// Port of helix-core/src/case_conversion.rs and the case commands from
// helix-term/src/commands.rs. Unicode case mappings can emit multiple scalars.
namespace hx;

import std;
import core.chars;
import core.transaction;

fn to_pascal_case(text: const u8[:], out: u8[>..]&) {
    var at_start = true;
    var p = 0;
    while p < text.len {
        let ch, next = decode_char(text, p);
        p = next;
        if !char_is_alphabetic(ch) && !char_is_numeric(ch) {
            at_start = true;
        } else if at_start {
            append_uppercase(out, ch);
            at_start = false;
        } else { push_utf8(out, ch); }
    }
}

fn to_camel_case(text: const u8[:], out: u8[>..]&) {
    var first = true;
    var at_start = false;
    var p = 0;
    while p < text.len {
        let ch, next = decode_char(text, p);
        p = next;
        if !char_is_alphabetic(ch) && !char_is_numeric(ch) {
            at_start = true;
        } else if first {
            append_lowercase(out, ch);
            first = false;
        } else if at_start {
            append_uppercase(out, ch);
            at_start = false;
        } else { append_lowercase(out, ch); }
    }
}

// Snippet transforms use char::to_lowercase on the capture iterator.
// In particular, a final uppercase sigma stays an ordinary sigma.
fn to_lower_case_with(text: const u8[:], out: u8[>..]&) {
    var p = 0;
    while p < text.len {
        let ch, next = decode_char(text, p);
        append_lowercase(out, ch);
        p = next;
    }
}

// String lowercasing handles Greek final sigma using the surrounding
// cased scalars. switch_case instead maps individual characters.
fn cased_neighbor(text: const u8[:], pos: i64, before: bool) -> bool {
    var p = pos;
    while (before && p > 0) || (!before && p < text.len) {
        if before { p = prev_char(text, p); }
        let ch, next = decode_char(text, p);
        let attr = unicode_attrs(ch);
        if (attr & 4096) == 0 { return (attr & 2048) != 0; }
        if !before { p = next; }
    }
    return false;
}

enum LetterCase { Lower, Upper, Switch }

fn map_letter(text: const u8[:], p: i64, next: i64, ch: i64, action: LetterCase, out: u8[>..]&) {
    if action == LetterCase.Switch {
        if char_is_lowercase(ch) { append_uppercase(out, ch); }
        else if char_is_uppercase(ch) { append_lowercase(out, ch); }
        else { out.append(text[p..next]); }
    } else if action == LetterCase.Upper { append_uppercase(out, ch); }
    // Sigma itself is cased, so scanning adjacent case-ignorable runs
    // visits each run at most twice. Other letters need no context.
    else if ch == 0x3A3 && cased_neighbor(text, p, true) && !cased_neighbor(text, next, false) {
        push_utf8(out, 0x3C2);
    } else { append_lowercase(out, ch); }
}

fn case_bounded(text: const u8[:], action: LetterCase, out: u8[>..]&, limit: i64) -> bool {
    let base = out.len;
    var p = 0;
    var tail: u8[>..] = [];
    while p < text.len {
        let ch, next = decode_char(text, p);
        // Non-ASCII runs share their table lookup, except for contextual
        // lowercasing of Greek sigma. Check expansion before repeating.
        let width = next-p;
        if ch >= 128 && (ch != 0x3A3 || action != LetterCase.Lower) &&
           next+width <= text.len && text[next..next+width] == text[p..next] {
            var end = next+width;
            while end+width <= text.len && text[end..end+width] == text[p..next] { end += width; }
            tail.clear();
            map_letter(text, p, next, ch, action, tail);
            let count = (end-p)/width;
            if count*tail.len > limit-out.len { out.pop_n(out.len-base); return false; }
            repeat_bytes(out, tail, count);
            p = end;
            continue;
        }
        // Unicode's full case mappings produce at most three scalars.
        // Check the exact UTF-8 length only in the last twelve bytes.
        if limit-out.len >= 12 { map_letter(text, p, next, ch, action, out); }
        else {
            tail.clear();
            map_letter(text, p, next, ch, action, tail);
            if tail.len > limit-out.len { out.pop_n(out.len-base); return false; }
            out.append(tail);
        }
        p = next;
    }
    return true;
}

fn to_lower_case(text: const u8[:], out: u8[>..]&) {
    let _ = case_bounded(text, LetterCase.Lower, out, 0x7fffffffffffffff);
}

fn to_upper_case(text: const u8[:], out: u8[>..]&) {
    let _ = case_bounded(text, LetterCase.Upper, out, 0x7fffffffffffffff);
}

fn switch_case(text: const u8[:], out: u8[>..]&) {
    let _ = case_bounded(text, LetterCase.Switch, out, 0x7fffffffffffffff);
}
