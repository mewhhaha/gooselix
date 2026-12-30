// Port of helix-core/src/case_conversion.rs and the case commands from
// helix-term/src/commands.rs. Unicode case mappings can emit multiple scalars.
namespace hx;

import std;
import core.chars;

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

fn to_upper_case(text: const u8[:], out: u8[>..]&) {
    var p = 0;
    while p < text.len {
        let ch, next = decode_char(text, p);
        append_uppercase(out, ch);
        p = next;
    }
}

// Snippet transforms use char::to_lowercase on the capture iterator.
// In particular, a final uppercase sigma stays an ordinary sigma.
fn to_lower_case_with(text: const u8[:], out: u8[>..]&) {
    var p = 0;
    while p < text.len {
        let ch,next = decode_char(text,p);
        append_lowercase(out,ch);
        p = next;
    }
}

// String lowercasing handles Greek final sigma using the surrounding
// cased scalars. switch_case instead maps individual characters.
fn cased_neighbor(text: const u8[:], pos: i64, before: bool) -> bool {
    var p = pos;
    while (before && p > 0) || (!before && p < text.len) {
        if before { p = prev_char(text,p); }
        let ch,next = decode_char(text,p);
        let attr = unicode_attrs(ch);
        if (attr & 4096) == 0 { return (attr & 2048) != 0; }
        if !before { p = next; }
    }
    return false;
}

fn to_lower_case(text: const u8[:], out: u8[>..]&) {
    // Sigma itself is cased, so scanning adjacent case-ignorable runs
    // visits each run at most twice. Other letters need no context.
    var p = 0;
    while p < text.len {
        let ch,next = decode_char(text,p);
        if ch == 0x3A3 && cased_neighbor(text,p,true) && !cased_neighbor(text,next,false) {
            push_utf8(out,0x3C2);
        } else { append_lowercase(out,ch); }
        p = next;
    }
}

fn switch_case(text: const u8[:], out: u8[>..]&) {
    var p = 0;
    while p < text.len {
        let ch, next = decode_char(text, p);
        if char_is_lowercase(ch) { append_uppercase(out, ch); }
        else if char_is_uppercase(ch) { append_lowercase(out, ch); }
        else { out.append(text[p..next]); }
        p = next;
    }
}
