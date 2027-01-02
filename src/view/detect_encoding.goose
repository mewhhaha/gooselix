// helix-view/src/document.rs::read_and_detect_encoding. The BOM and
// explicit-charset branches are handled by the caller. The remaining
// path uses chardetng 1.0.0 without a top-level domain hint.
// Copyright Mozilla Foundation, MIT license. See LICENSE-chardetng.
namespace encoding;
import view.codec_indexes;
import view.multibyte;
import view.detector_models;
import view.detector_single;
import view.detector_cjk;

const SAMPLE = 8192;

// The first sample is non-final. A valid scalar prefix at its right edge
// can be completed in the next read, but overlong and surrogate prefixes
// are already known to be invalid.
fn utf8_prefix(bytes: const u8[:]) -> bool {
    var p = 0;
    while p < bytes.len {
        let b = bytes[p];
        p += 1;
        if b < 0x80 { continue; }
        if b < 0xc2 || b > 0xf4 { return false; }
        if p == bytes.len { return true; }
        let first = bytes[p];
        if (b == 0xe0 && first < 0xa0) || (b == 0xed && first > 0x9f) ||
           (b == 0xf0 && first < 0x90) || (b == 0xf4 && first > 0x8f) { return false; }
        let past = min(bytes.len, p+(if b < 0xe0 { 1 } else if b < 0xf0 { 2 } else { 3 }));
        while p < past {
            if (bytes[p]&0xc0) != 0x80 { return false; }
            p += 1;
        }
    }
    return true;
}

fn iso2022_prefix(bytes: const u8[:]) -> bool {
    var state = ASCII_SET;
    var escaped = false;
    var p = 0;
    while p < bytes.len {
        let b: i64 = bytes[p];
        p += 1;
        if b == 27 {
            if p == bytes.len { return true; }
            let a = bytes[p];
            p += 1;
            if a != '(' && a != '$' { return false; }
            if p == bytes.len { return true; }
            if escaped { return false; }
            let c = bytes[p];
            p += 1;
            if a == '(' && (c == 'B' || c == 'J') { state = ASCII_SET; }
            else if a == '(' && c == 'I' { state = KATAKANA; }
            else if a == '$' && (c == '@' || c == 'B') { state = KANJI; }
            else { return false; }
            escaped = true;
            continue;
        }
        escaped = false;
        if b >= 128 || b == 14 || b == 15 { return false; }
        if state == KANJI {
            if b < 0x21 || b > 0x7e { return false; }
            if p == bytes.len { return true; }
            let trail: i64 = bytes[p];
            p += 1;
            if trail < 0x21 || trail > 0x7e { return false; }
            let table = CODECS[JIS0208];
            let pointer = (b-0x21)*94+trail-0x21;
            if index_char(table.forward+pointer*table.width, table.width) == 0 { return false; }
        } else if state == KATAKANA && (b < 0x21 || b > 0x5f) { return false; }
    }
    return true;
}

// Keep candidate order stable. Equal scores retain the first encoding.
// Hebrew visual order has an additional punctuation check after scoring.
let CJK_MODELS: i64[5] = [GB18030, JIS0208, EUC_KR, SHIFT_JIS, BIG5];
let CJK_NAMES: const u8[:][5] = ["GBK", "EUC-JP", "EUC-KR", "Shift_JIS", "Big5"];
let LEGACY_MODELS: i64[19] = [
    detector::WINDOWS_1252, detector::WINDOWS_1251, detector::WINDOWS_1250, detector::ISO_8859_2,
    detector::WINDOWS_1256, detector::WINDOWS_1252_ICELANDIC, detector::WINDOWS_1254,
    detector::WINDOWS_874, detector::WINDOWS_1255, detector::WINDOWS_1253, detector::ISO_8859_7,
    detector::WINDOWS_1257, detector::ISO_8859_13, detector::KOI8_U, detector::IBM866,
    detector::ISO_8859_6, detector::WINDOWS_1258, detector::ISO_8859_4, detector::ISO_8859_5,
];

fn legacy_guess(bytes: const u8[:]) -> const u8[:] {
    var best = 0;
    var winner = detector::WINDOWS_1252;
    var logical = 0;
    for id, i in CJK_MODELS {
        let score = detector::cjk_score(bytes, id);
        if score > best { best = score; winner = -1-i; }
    }
    for id in LEGACY_MODELS {
        var score = 0;
        if detector::MODELS[id].ascii > 2 {
            score = detector::latin_score(bytes, id);
        } else {
            let value, marks = detector::other_score(bytes, id);
            if id == detector::WINDOWS_1255 { logical = marks; }
            score = value;
        }
        if score > best { best = score; winner = id; }
    }
    let visual, marks = detector::other_score(bytes, detector::ISO_8859_8);
    if visual != detector::INVALID && (visual > best || winner == detector::WINDOWS_1255) &&
       marks > logical { return "ISO-8859-8"; }
    if winner < 0 { return CJK_NAMES[-winner-1]; }
    return detector::MODELS[winner].name;
}

fn detect(data: const u8[:]) -> const u8[:] {
    let end = min(data.len, SAMPLE);
    var first = 0;
    while first < end && data[first] < 128 && data[first] != 27 { first += 1; }
    if first == end { return "UTF-8"; }
    // chardetng retains two ASCII bytes of context. Helix feeds the
    // entire zero-initialized first buffer. Four NULs suffice to settle
    // all decoder and punctuation states. Further NUL pairs score zero.
    let start = max(0, first-2);
    var sample: u8[..8192] = [];
    sample.append(data[start..end]);
    for _ in min(4, SAMPLE-end) { sample.push(0); }
    if data[first] == 27 && iso2022_prefix(sample) { return "ISO-2022-JP"; }
    if utf8_prefix(sample) { return "UTF-8"; }
    return legacy_guess(sample);
}
