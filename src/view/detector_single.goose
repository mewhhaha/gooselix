// chardetng 1.0.0, single-byte candidates and character-class scoring.
// Copyright Mozilla Foundation, MIT license. See LICENSE-chardetng.
namespace detector;
import view.detector_models;

const INVALID = -1000000000;
const IMPLAUSIBLE = -220;
const DIGIT = 100;
const LATIN = 1;

// Both classes are caseless. The histogram omits the ASCII/ASCII
// square. Classes beyond its edge describe punctuation adjacency.
fn pair_score(m: const Model&, prev: i64, current: i64, arabic: bool) -> i64 {
    if prev < m.total && current < m.total {
        if prev < m.ascii && current < m.ascii { return 0; }
        let index = if current < m.ascii { current*(m.total-m.ascii)+prev-m.ascii }
                    else { current*m.total+prev-m.ascii*m.ascii };
        let value = DATA[m.frequencies+index];
        return if value == 255 { IMPLAUSIBLE } else { value };
    }
    if prev == DIGIT || current == DIGIT { return 0; }
    if prev >= m.total && current >= m.total { return IMPLAUSIBLE; }
    let before = prev >= m.total;
    let letter = if before { current } else { prev };
    if letter == 0 || (arabic && letter == 2) { return 0; }
    let side = (if before { prev } else { current })-m.total;
    if side == 1 || (side == 2 && before) || (side == 3 && !before) ||
       (side == 4 && letter < m.ascii) || (side == 5 && letter >= m.ascii) {
        return IMPLAUSIBLE;
    }
    return 0;
}

enum Case { Space, Upper, Lower, Caps, Title, Mixed }

fn latin_case(state: Case&, letter: bool, upper: bool, ascii_pair: bool) -> i64 {
    if !letter { state = Case.Space; return 0; }
    let penalty = !ascii_pair && ((upper && state == Case.Lower) || (!upper && state == Case.Caps));
    if !upper { state = Case.Lower; }
    else if state == Case.Upper || state == Case.Caps { state = Case.Caps; }
    else { state = Case.Upper; }
    return if penalty { -180 } else { 0 };
}

fn cased_word(state: Case&, c: i64, letter: bool, upper: bool, length: i64, koi: bool) -> i64 {
    if c == LATIN { state = Case.Mixed; }
    else if !letter {
        let old = state;
        state = Case.Space;
        if old == Case.Title { return 40; }
        if old == Case.Caps && koi { return -40; }
        if old == Case.Mixed { return -20*length; }
    } else if upper {
        if state == Case.Space { state = Case.Upper; }
        else if state == Case.Upper { state = Case.Caps; }
        else if state == Case.Lower || state == Case.Title { state = Case.Mixed; }
    } else {
        if state == Case.Space { state = Case.Lower; }
        else if state == Case.Upper { state = Case.Title; }
        else if state == Case.Caps { state = Case.Mixed; }
    }
    return 0;
}

enum Ordinal {
    Other, Space, Period, ExpectSpace, ExpectDigit, UndoSpace, UndoDigit,
    UpperN, LowerN, Feminine, Number, Roman, Copyright
}

// Recognize Spanish and Italian ordinals such as N.º1, Mª and 3º.
// Some sequences also undo an adjacency penalty from the general model.
fn ordinal(state: Ordinal&, b: u8, c: i64) -> i64 {
    let old = state;
    let roman = c == 9 || c == 22 || c == 24;
    let indicator = b == 0xaa || b == 0xba;
    state = if c == 0 { Ordinal.Space } else { Ordinal.Other };
    if old == Ordinal.Space {
        if c == 0 { return 0; }
        if indicator { state = Ordinal.ExpectSpace; }
        else if b == 'M' || b == 'D' || b == 'S' { state = Ordinal.Feminine; }
        else if b == 'N' { state = Ordinal.UpperN; }
        else if b == 'n' { state = Ordinal.LowerN; }
        else if c == DIGIT { state = Ordinal.Number; }
        else if roman { state = Ordinal.Roman; }
        else if b == 0xa9 { state = Ordinal.Copyright; }
    } else if old == Ordinal.UpperN || old == Ordinal.LowerN {
        if b == 0xaa && old == Ordinal.UpperN { state = Ordinal.UndoSpace; }
        else if b == 0xba { state = Ordinal.UndoDigit; }
        else if b == '.' { state = Ordinal.Period; }
    } else if old == Ordinal.Period {
        if b == 0xba { state = Ordinal.ExpectDigit; }
    } else if old == Ordinal.Feminine {
        if b == 0xaa { state = Ordinal.UndoSpace; }
    } else if old == Ordinal.Number {
        if indicator { state = Ordinal.ExpectSpace; }
        else if c == DIGIT { state = Ordinal.Number; }
    } else if old == Ordinal.Roman {
        if indicator { state = Ordinal.UndoSpace; }
        else if roman { state = Ordinal.Roman; }
    } else if old == Ordinal.Copyright {
        if c == 0 { return 222; }
    } else if old != Ordinal.Other {
        let digit = old == Ordinal.ExpectDigit || old == Ordinal.UndoDigit;
        if c == 0 || (digit && c == DIGIT) {
            if old == Ordinal.UndoDigit || old == Ordinal.UndoSpace { return 300-IMPLAUSIBLE; }
            return 300;
        }
    }
    return 0;
}

fn latin_score(input: const u8[:], id: i64) -> i64 {
    let m = MODELS[id];
    var prev = 0;
    var run = 0;
    var state = Case.Space;
    var mark = Ordinal.Space;
    var score = 0;
    for b in input {
        let ascii = b < 128;
        let raw: i64 = DATA[if ascii { m.lower+b } else { m.upper+b-128 }];
        if raw == 255 { return INVALID; }
        let c = raw&127;
        let ascii_pair = ascii && run == 0;
        if run == 3 { score -= 5; }
        else if run == 4 { score -= 20; }
        else if run > 4 { score -= 200; }
        score += latin_case(state, c > 0 && c < m.total, raw >= 128, ascii_pair);
        if !ascii_pair && !(ascii && prev == 0) && !(c == 0 && run == 0) {
            score += pair_score(m, prev, c, false);
        }
        if id == WINDOWS_1252 { score += ordinal(mark, b, c); }
        run = if ascii { 0 } else { run+1 };
        prev = c;
    }
    return score;
}

fn punctuation(b: u8) -> bool {
    b == '.' || b == ',' || b == ':' || b == ';' || b == '?' || b == '!'
}

// Non-Latin candidates require a word of at least two letters. The
// Hebrew models also report punctuation on the plausible reading side.
fn other_score(input: const u8[:], id: i64) -> i64, i64 {
    let m = MODELS[id];
    let arabic = id == WINDOWS_1256;
    let cased = (id >= WINDOWS_1251 && id <= IBM866) || id == WINDOWS_1253 || id == ISO_8859_7;
    let minimum = if arabic { 2 } else { 1 };
    var prev = 0;
    var prev_byte: u8 = 0;
    var state = Case.Space;
    var length = 0;
    var qualified = false;
    var marks = 0;
    var score = 0;
    for b in input {
        let ascii = b < 128;
        let raw: i64 = DATA[if ascii { m.lower+b } else { m.upper+b-128 }];
        if raw == 255 { return INVALID, marks; }
        let c = raw&127;
        let ascii_pair = ascii && prev_byte < 128;
        let letter = c > minimum && c < m.total;
        if cased { score += cased_word(state, c, letter, raw >= 128, length, id == KOI8_U); }
        else if arabic { score += latin_case(state, c == LATIN, raw >= 128, ascii_pair); }
        if letter { length += 1; }
        else {
            if length >= 2 { qualified = true; }
            length = 0;
        }
        if !ascii_pair {
            let prev_letter = prev > minimum && prev < m.total;
            let skip = id == IBM866 && ((b == 0xa0 && (prev_byte == 0xa0 || prev == 0)) ||
                                        (c == 0 && prev_byte == 0xa0));
            if !skip { score += pair_score(m, prev, c, arabic); }
            if (prev == LATIN && letter) || (c == LATIN && prev_letter) { score -= 50; }
            if id == WINDOWS_1255 && c == 0 && prev_letter && punctuation(b) { marks += 1; }
            if id == ISO_8859_8 && prev == 0 && letter && punctuation(prev_byte) { marks += 1; }
        }
        prev = c;
        prev_byte = b;
    }
    if !qualified { return INVALID, marks; }
    return score, marks;
}
