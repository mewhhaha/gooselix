// chardetng 1.0.0, Chinese, Japanese and Korean candidates.
// Copyright Mozilla Foundation, MIT license. See LICENSE-chardetng.
namespace detector;
import view.codec_indexes;
import view.multibyte;
import view.detector_models;
import view.detector_single;

const PARTIAL = -3;
const MALFORMED = -2;
const SINGLE = -1;

// Decode one candidate unit without allocating text or inserting U+FFFD.
// A truncated lead survives at the end of the non-final detector sample.
// Some platform extensions distinguish a bad single byte from a bad pair.
fn cjk_unit(text: const u8[:], at: i64&, codec: i64) -> i64 {
    var a: i64 = text[at];
    at += 1;
    if a < 128 { return a; }
    if codec == encoding::SHIFT_JIS {
        if a == 0x80 { return a; }
        if a >= 0xa1 && a <= 0xdf { return 0xff61+a-0xa1; }
        if a < 0x81 || a == 0xa0 || a > 0xfc { return SINGLE; }
    } else if codec == encoding::JIS0208 {
        if (a < 0xa1 && a != 0x8e && a != 0x8f) || a == 0xff { return SINGLE; }
    } else {
        if codec == encoding::GB18030 && a == 0x80 { return 0x20ac; }
        if a < 0x81 || a > 0xfe { return SINGLE; }
    }
    if at == text.len { return PARTIAL; }
    var b: i64 = text[at];
    at += 1;
    var id = codec;
    if codec == encoding::JIS0208 {
        if a == 0x8e {
            if b >= 0xa1 && b <= 0xdf { return 0xff61+b-0xa1; }
            return MALFORMED;
        }
        if a == 0x8f {
            if b < 0xa1 || b > 0xfe { return MALFORMED; }
            if at == text.len { return PARTIAL; }
            a = b;
            b = text[at];
            at += 1;
            id = encoding::JIS0212;
        }
    } else if codec == encoding::GB18030 && b >= '0' && b <= '9' {
        if at == text.len { return PARTIAL; }
        let c: i64 = text[at];
        at += 1;
        if c < 0x81 || c > 0xfe { return SINGLE; }
        if at == text.len { return PARTIAL; }
        let d: i64 = text[at];
        at += 1;
        if d < '0' || d > '9' { return SINGLE; }
        let u = encoding::gb18030_decode((((a-0x81)*10+b-48)*126+c-0x81)*10+d-48);
        return if u < 0 { MALFORMED } else { u };
    }
    let pointer = encoding::pair_pointer(id, a, b);
    let table = encoding::CODECS[id];
    if pointer >= 0 && pointer < table.size {
        let u = encoding::index_char(table.forward+pointer*table.width, table.width);
        if u != 0 { return u; }
        // These Big5 pointers yield two BMP characters. The detector
        // recognizes them by the first scalar and assigns the other score.
        if id == encoding::BIG5 && (pointer == 1133 || pointer == 1135 ||
                                    pointer == 1164 || pointer == 1166) { return 0xca; }
    }
    return if b < 128 { SINGLE } else { MALFORMED };
}

fn frequency(u: i64, data: const u32[:]) -> i64 {
    var lo = 0;
    var hi = data.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        let entry: i64 = data[mid];
        if entry>>4 == u { return entry&15; }
        if entry>>4 < u { lo = mid+1; } else { hi = mid; }
    }
    return 0;
}

fn alphabetic(u: i64) -> bool {
    (u >= 'a' && u <= 'z') || (u >= 'A' && u <= 'Z')
}

fn problematic(b: i64, extra: bool = false) -> bool {
    if (b >= 0x91 && b <= 0x97) || b == 0x9a || b == 0x8a || b == 0x9b ||
       b == 0x8b || b == 0x9e || b == 0x8e || b == 0xb0 { return true; }
    return extra && (b == 0x82 || b == 0x84 || b == 0x85 || b == 0xa0);
}

fn ideograph(u: i64) -> bool {
    (u >= 0x3400 && u < 0xa000) || (u >= 0xf900 && u < 0xfb00)
}

fn cj_punctuation(u: i64, chinese: bool) -> bool {
    if (u >= 0x3000 && u <= 0x3002) || u == 0xff08 || u == 0xff09 { return true; }
    return chinese && (u == 0xff01 || u == 0xff0c || u == 0xff1b || u == 0xff1f);
}

enum Script { Other, Latin, Cjk, Hanja }
struct Cjk {
    prev: Script = Script.Other,
    score: i64 = 0,
    pending: i64 = 0,
    length: i64 = 0,
    seen: bool = false,
    voicing: i64 = 0,
}

// Some lead bytes could instead be single-byte punctuation. In isolation
// they contribute no positive score until the next non-ASCII character.
fn script(s: Cjk&, bonus: i64, delay: bool = false, hanja: bool = false) {
    s.score += s.pending;
    s.pending = 0;
    if delay && s.prev != Script.Cjk { s.pending = bonus; }
    else { s.score += bonus; }
    if s.prev == Script.Latin { s.score -= 41; }
    if hanja && s.prev == Script.Cjk { s.score -= 410; }
    s.prev = if hanja { Script.Hanja } else { Script.Cjk };
}

fn other(s: Cjk&, value: i64, flush: bool = true) {
    if flush { s.score += s.pending; }
    s.pending = 0;
    s.score += value;
    s.prev = Script.Other;
    s.length = 0;
}

fn extension(s: Cjk&, b: i64, penalty: i64) {
    other(s, penalty, false);
    if alphabetic(b) { s.prev = Script.Latin; }
    else if b == 0xff || b == 0x80 { s.score += penalty; }
}

fn gbk_private(u: i64) -> bool {
    (u >= 0xe78d && u <= 0xe796) || (u >= 0xe816 && u <= 0xe818) ||
    u == 0xe81e || u == 0xe826 || u == 0xe82b || u == 0xe82c ||
    u == 0xe831 || u == 0xe832 || u == 0xe83b || u == 0xe843 ||
    u == 0xe854 || u == 0xe855 || u == 0xe864
}

fn simplified(s: Cjk&, u: i64, a: i64, b: i64) {
    if u == 0x20ac { other(s, 0, false); }
    else if u >= 0x4e00 && u <= 0x9fa5 {
        if b < 0xa1 || b > 0xfe { script(s, 5, problematic(a, true)); }
        else if a >= 0xa1 && a <= 0xd7 { script(s, 41+frequency(u, FREQUENT_SIMPLIFIED)); }
        else if a >= 0xd8 && a <= 0xfe { script(s, 20); }
        else { script(s, 5); }
    } else if ideograph(u) { script(s, 0); }
    else if u >= 0xe000 && u < 0xf900 {
        if gbk_private(u) { script(s, 5); }
        else { other(s, -410); }
    } else if u >= 0xf0000 { other(s, -410); }
    else if u >= 0x10000 && u < 0x30000 { script(s, 5); }
    else { other(s, if cj_punctuation(u, true) { 20 } else { 5 }); }
}

fn korean(s: Cjk&, u: i64, a: i64, b: i64) {
    if u >= 0xac00 && u <= 0xd7a3 {
        if a >= 0xa1 && a <= 0xfe && b >= 0xa1 && b <= 0xfe {
            script(s, 42+frequency(u, FREQUENT_HANGUL));
        } else { script(s, 4, problematic(a, true)); }
    } else if (u >= 0x4e00 && u < 0xac00) || (u >= 0xf900 && u <= 0xfa0b) {
        script(s, 10, false, true);
    } else if u < 0 {
        // Reserved user-defined Hanja positions.
        script(s, -411, false, true);
    } else { other(s, 5); return; }
    s.length += 1;
    if s.length > 5 { s.score -= 6; }
}

fn japanese(s: Cjk&, u: i64, a: i64, b: i64, second_plane: bool, shift: bool) {
    let voicing = s.voicing;
    s.voicing = 0;
    if !shift && !s.seen {
        s.seen = true;
        if u >= 0x3040 && u < 0x3100 { s.score -= 14; }
    }
    if u >= 0xff61 && u <= 0xff9f {
        if !s.seen { s.seen = true; s.score -= 75; }
        s.pending = 0;
        if (u >= 0xff76 && u <= 0xff84) || u == 0xff73 { s.voicing = 1; }
        else if u >= 0xff8a && u <= 0xff8e { s.voicing = 2; }
        else if u == 0xff9e || u == 0xff9f {
            if voicing == 0 || (u == 0xff9f && voicing != 2) { s.score += IMPLAUSIBLE; }
            else { s.score += 10; }
        }
        script(s, 1);
        if !shift { s.prev = Script.Other; }
    } else if shift && u >= 0x3040 && u < 0x3100 { script(s, 20); }
    else if !shift && ((u >= 0x3041 && u <= 0x3093) || (u >= 0x30a1 && u <= 0x30f6)) {
        let old = u == 0x3090 || u == 0x3091 || u == 0x30f0 || u == 0x30f1;
        script(s, if old { 40 } else { 54 });
    } else if ideograph(u) {
        let first = if shift { a < 0x98 || (a == 0x98 && b < 0x73) } else { a < 0xd0 };
        var bonus = 20;
        if !shift && second_plane { bonus = 5; }
        else if first { bonus = 41+frequency(u, FREQUENT_KANJI); }
        script(s, bonus, shift && problematic(a));
    } else if shift && u >= 0xe000 && u < 0xf900 { other(s, -410); }
    else if shift && u == 0x80 { other(s, IMPLAUSIBLE, false); }
    else { other(s, if cj_punctuation(u, false) { 20 } else { 5 }); }
}

fn euc_extension(a: i64, b: i64, plane: bool) -> bool {
    if a < 0xa1 || a > 0xfe || b < 0xa1 || b > 0xfe { return false; }
    if plane {
        return a != 0xa2 && a != 0xa6 && a != 0xa7 && a != 0xa9 && a != 0xaa &&
               a != 0xab && a != 0xed && !(a == 0xfe && b >= 0xf7);
    }
    return !((a == 0xa8 && b >= 0xdf && b <= 0xe6) || (a == 0xac && b >= 0xf4 && b <= 0xfc) ||
             (a == 0xad && b >= 0xd8 && b <= 0xde));
}

fn shift_extension(a: i64, b: i64) -> bool {
    if encoding::pair_pointer(encoding::SHIFT_JIS, a, b) < 0 { return false; }
    return !((a == 0x82 && b >= 0xfa) || (a == 0x84 && ((b >= 0xdd && b <= 0xe4) || b >= 0xfb)) ||
             (a == 0x86 && b >= 0xf2 && b <= 0xfa) || (a == 0x87 && b >= 0x77 && b <= 0x7d) ||
             (a == 0xfc && b >= 0xf5));
}

// The detector accepts a few extensions that a strict WHATWG decoder
// rejects. Keep them unlikely and eliminate all other malformed candidates.
fn malformed(s: Cjk&, codec: i64, a: i64, b: i64, single: bool, plane: bool) -> bool {
    if codec == encoding::JIS0208 {
        if !euc_extension(a, b, plane) { return false; }
        script(s, -2050);
    } else if codec == encoding::SHIFT_JIS {
        if shift_extension(a, b) {
            if a < 0x87 { other(s, -820); }
            else { script(s, -820); }
        } else if single && (b == 0xa0 || b >= 0xfd) { other(s, -820, false); }
        else { return false; }
    } else if codec == encoding::EUC_KR {
        if (a == 0xc9 || a == 0xfe) && b >= 0xa1 && b <= 0xfe { korean(s, -1, a, b); }
        else if (a == 0xa1 || (a >= 0xa3 && a <= 0xa8) || (a >= 0xaa && a <= 0xad)) &&
                b >= 0x7b && b <= 0x7d { other(s, -822); }
        else if a >= 0x81 && a <= 0x84 && (b <= 0x80 || b == 0xff) { extension(s, b, -822); }
        else if single && (b == 0x80 || b == 0xff) { other(s, -822, false); }
        else { return false; }
    } else if codec == encoding::BIG5 && encoding::pair_pointer(codec, a, b) >= 0 {
        script(s, -1230);
    } else if (a == 0xa0 || a == 0xfd || a == 0xfe) && (b < 0x80 || b == 0xff) {
        extension(s, b, -1640);
    } else if single && b == 0xff { other(s, -1640, false); }
    else { return false; }
    return true;
}

fn cjk_score(text: const u8[:], codec: i64) -> i64 {
    var s = Cjk {};
    var at = 0;
    while at < text.len {
        let u = cjk_unit(text, at, codec);
        if u == PARTIAL { break; }
        let a: i64 = if at >= 2 { text[at-2] } else { 0 };
        let b: i64 = text[at-1];
        let plane = at >= 3 && text[at-3] == 0x8f;
        if u < 0 {
            if !malformed(s, codec, a, b, u == SINGLE, plane) { return INVALID; }
        } else if u < 128 {
            s.voicing = 0;
            let previous = s.prev;
            other(s, 0, false);
            if alphabetic(u) {
                if previous == Script.Cjk || previous == Script.Hanja { s.score -= 41; }
                s.prev = Script.Latin;
            }
        } else if codec == encoding::GB18030 { simplified(s, u, a, b); }
        else if codec == encoding::EUC_KR { korean(s, u, a, b); }
        else if codec == encoding::BIG5 {
            if ideograph(u) || u > 0xffff {
                let level = if u <= 0xffff && a >= 0xa4 && a <= 0xc6 { 41 } else { 20 };
                script(s, level, problematic(a));
            } else { other(s, if cj_punctuation(u, true) { 20 } else { 5 }); }
        } else { japanese(s, u, a, b, plane, codec == encoding::SHIFT_JIS); }
    }
    return s.score;
}
