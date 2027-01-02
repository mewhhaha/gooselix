// Port of helix-core/src/fuzzy.rs and the Nucleo 0.3.1 pattern matcher
// used by helix-term's pickers (MPL-2.0). Scores are in grapheme units.
namespace fuzzy;

import std;
import binary;
import stdx.byte_lanes;
import core.chars;
import core.unicode_tables;
import core.graphemes;
import core.fuzzy_normalize;

// Smart patterns respect case once they have an uppercase letter.
enum CaseMatching { Smart, Ignore }
enum Kind { Fuzzy, Substring, Prefix, Postfix, Exact }
enum Class { Space, NonWord, Delimiter, Lower, Upper, Letter, Number }

struct Atom {
    start: i64,
    end: i64,
    kind: Kind,
    invert: bool,
    fold: bool,
    normalize: bool,
    unicode: bool,
}

// One character of an atom in every byte of a word, for ASCII labels.
// Setting bit 0x20 maps exactly the two cases of a letter to one byte.
// No ASCII byte equals 255, the letter that occurs nowhere.
struct Letter { bytes: u64 = ~0, either_case: u64 = 0 }

inline fn find(word: u64, letter: Letter) -> u64 { lanes::zero((word | letter.either_case)^letter.bytes) }

struct Score { value: i64 = -1, bonus: i64 = 0 }

// Reuse row storage between labels. Only the previous pattern row and
// current diagonal are needed when reporting scores without highlights.
root struct Matcher {
    atoms: Atom[>..] = [],
    needle: i64[>..] = [],
    letters: Letter[>..] = [],
    // The longest atom that a label must match, or -1.
    lead: i64 = -1,
    chars: i64[>..] = [],
    normalized: i64[>..] = [],
    classified: i64[>..] = [],
    bonus: i64[>..] = [],
    row: Score[>..] = [],
    masks: u64[>..] = [],
    sparse: Sparse[>..] = [],
    glyphs: Glyph[>..] = [],
    parents: i64[>..] = [],
    positions: i64[>..] = [],
    paths: bool = false,
    prefer_prefix: bool = false,
    completion: bool = false,
    menu_prefix: u8[..64] = [],
    last_miss: i64 = -1,
    length: i64 = 0,
}

// Nucleo 0.3.1 uses Unicode 15.0 simple folding. Keep this local to
// fuzzy comparisons so regex and editor case conversions stay current.
fn case_fold(ch: i64) -> i64 {
    let mapped = hx::simple_case_fold(ch);
    if mapped == ch || ch < ucd::NUCLEO_IDENTITY[0] { return mapped; }
    let i = hx::table_index(ucd::NUCLEO_IDENTITY, ch);
    if i >= 0 && ucd::NUCLEO_IDENTITY[i] == ch { ch } else { mapped }
}

fn normalize(ch: i64) -> i64 {
    if ch < 192 || ch > 8580 { return ch; }
    return hx::case_mapping(ch, ASCII_SOURCE, ASCII_TARGET);
}

fn classify(ch: i64, paths: bool, display: bool) -> Class {
    if hx::char_is_lowercase(ch) { return Class.Lower; }
    if case_fold(ch) != ch { return Class.Upper; }
    if hx::char_is_numeric(ch) { return Class.Number; }
    if ch >= 128 && hx::char_is_alphabetic(ch) { return Class.Letter; }
    // Rust's ASCII whitespace check deliberately excludes vertical tab.
    if ch != 11 && hx::char_is_space(ch) { return Class.Space; }
    // Helix constructs the path ranker with Config::match_paths(), then
    // calls set_match_paths() for display indices. In nucleo-matcher 0.3.1
    // the latter alone treats ':' as a path delimiter on Linux.
    if ch == '/' || (ch == ':' && (!paths || display)) ||
       (!paths && (ch == ',' || ch == ';' || ch == '|')) { return Class.Delimiter; }
    return Class.NonWord;
}

fn bonus_for(prior: Class, current: Class, paths: bool) -> i64 {
    let white = if paths { 8 } else { 10 };
    if current != Class.Space && current != Class.NonWord && current != Class.Delimiter {
        if prior == Class.Space { return white; }
        if prior == Class.Delimiter { return 9; }
        if prior == Class.NonWord { return 8; }
    }
    if (prior == Class.Lower && current == Class.Upper) || (prior != Class.Number && current == Class.Number) { return 5; }
    if current == Class.Space { return white; }
    if current == Class.NonWord { return 8; }
    return 0;
}

fn letter_of(ch: i64, fold: bool) -> Letter {
    const EACH: u64 = 0x0101010101010101;
    if ch > 127 { return Letter {}; }
    Letter { (ch as! u64)*EACH, if fold && ch >= 'a' && ch <= 'z' { 0x20*EACH } else { 0 } }
}

fn add_atom(m: Matcher&, raw: const u8[:], syntax: bool, cases: CaseMatching) {
    var p = 0;
    var limit = raw.len;
    var kind = Kind.Fuzzy;
    var invert = false;
    var dollar = false;
    if syntax {
        if starts_with(raw, "!") { p += 1; invert = true; }
        else if starts_with(raw, "\\!") { p += 1; }
        if p < limit {
            if raw[p] == '^' { kind = Kind.Prefix; p += 1; }
            else if raw[p] == '\'' { kind = Kind.Substring; p += 1; }
            else if raw[p] == '\\' && p + 1 < limit && (raw[p + 1] == '\'' || raw[p + 1] == '^') { p += 1; }
        }
        if ends_with(raw[p..], "\\$") { limit -= 2; dollar = true; }
        else if p < limit && raw[limit - 1] == '$' {
            limit -= 1;
            kind = if kind == Kind.Fuzzy { Kind.Postfix } else { Kind.Exact };
        }
        if invert && kind == Kind.Fuzzy { kind = Kind.Substring; }
    }
    let start = m.needle.len;
    var fold = true;
    var plain = true;
    var unicode = false;
    for c in raw[p..limit] { if c >= 128 { unicode = true; break; } }
    // Atom::new_inner has distinct byte and grapheme escape paths.
    // In the latter the backslash itself is part of the parsed needle.
    var escaped = false;
    while p < limit {
        if syntax && !unicode && raw[p] == '\\' && p + 1 < limit && raw[p + 1] == ' ' { p += 1; }
        let given = hx::char_at(raw, p);
        let ch = if cases == CaseMatching.Ignore { case_fold(given) } else { given };
        if syntax && unicode {
            if escaped && ch != ' ' { m.needle.push('\\'); }
            escaped = ch == '\\';
        }
        if cases == CaseMatching.Smart && case_fold(ch) != ch { fold = false; }
        if normalize(ch) != ch { plain = false; }
        m.needle.push(ch);
        p = hx::next_grapheme(raw, p, true);
    }
    if dollar { m.needle.push('$'); }
    if m.needle.len > start {
        m.atoms.push(Atom { start:start, end:m.needle.len, kind:kind, invert:invert, fold:fold, normalize:plain, unicode:unicode });
        for ch in m.needle[start..] { m.letters.push(if unicode { Letter {} } else { letter_of(ch, fold) }); }
        if !invert && (m.lead < 0 || m.needle.len-start > m.atoms[m.lead].end-m.atoms[m.lead].start) {
            m.lead = m.atoms.len-1;
        }
    }
}

fn parse(m: Matcher&, query: const u8[:], paths: bool = false, syntax: bool = true,
         cases: CaseMatching = CaseMatching.Smart) {
    m.needle.clear();
    m.letters.clear();
    m.lead = -1;
    m.masks.clear();
    m.glyphs.clear();
    init_ascii();
    m.atoms.clear();
    m.paths = paths;
    m.completion = false;
    m.menu_prefix.clear();
    m.last_miss = -1;
    if !syntax { add_atom(m, query, false, cases); return; }
    var start = 0;
    for ch, i in query {
        if ch != ' ' || (i > 0 && query[i - 1] == '\\') { continue; }
        if i > start { add_atom(m, query[start..i], true, cases); }
        start = i + 1;
    }
    if start < query.len { add_atom(m, query[start..], true, cases); }
}

fn prepare(m: Matcher&, label: const u8[:], display: bool) {
    m.chars.clear();
    m.bonus.clear();
    var p = 0;
    var prior = if m.paths { Class.Delimiter } else { Class.Space };
    while p < label.len {
        let c = hx::char_at(label, p);
        let class = classify(c, m.paths, display);
        m.chars.push(c);
        m.bonus.push(bonus_for(prior, class, m.paths));
        prior = class;
        p = hx::next_grapheme(label, p, true);
    }
}

fn consecutive(prev: Score, bonus: i64) -> Score {
    var first = max(prev.bonus, 4);
    if bonus >= 8 && bonus > first { first = bonus; }
    return Score { value:prev.value + 16 + max(first, bonus), bonus:first };
}

// Nucleo's exact and greedy scorers add their prefix bonus after the
// final match. In the optimal matrix it belongs on the first row so it
// also influences which path wins.
fn prefix_bonus(start: i64, enabled: bool) -> i64 {
    if enabled { max(0, 8-3*start/2) } else { 0 }
}

fn contiguous(hay: const i64[:], bonuses: const i64[:], needle: const i64[:], kind: Kind,
              trace: bool, matches: i64[>..]&, paths: bool, prefer: bool, base: i64 = 0,
              classified: const i64[:] = []) -> i64 {
    var a = 0;
    var end = hay.len;
    if (kind == Kind.Prefix || kind == Kind.Exact) && !hx::char_is_space(needle[0]) {
        while a < end && hx::char_is_space(hay[a]) { a += 1; }
    }
    if (kind == Kind.Postfix || kind == Kind.Exact) && !hx::char_is_space(needle[needle.len - 1]) {
        while end > a && hx::char_is_space(hay[end - 1]) { end -= 1; }
    }
    if end - a < needle.len || (kind == Kind.Exact && end - a != needle.len) { return -1; }
    if kind == Kind.Postfix { a = end - needle.len; }
    let limit = if kind == Kind.Substring { end - needle.len + 1 } else { a + 1 };
    var start = -1;
    for i in a..limit {
        if (start < 0 || bonuses[i] > bonuses[start]) && hay[i..i + needle.len] == needle {
            start = i;
            if bonuses[i] >= (if paths { 8 } else { 10 }) { break; }
        }
    }
    if start < 0 { return -1; }
    if classified.len > 0 {
        return calculate_score(classified, bonuses, needle, start, start+needle.len, trace, matches, prefer);
    }
    if trace { for j in needle.len { matches.push(start+j); } }
    var cell = Score { value:16 + 2 * bonuses[start], bonus:bonuses[start] };
    for i in 1..needle.len { cell = consecutive(cell, bonuses[start + i]); }
    let single = needle.len == 1 && hay.len > 1 && kind == Kind.Substring;
    return cell.value + prefix_bonus(base+start, prefer && !single);
}

// Very long inputs use a forward subsequence scan followed by a backward
// pass to remove unnecessary leading gaps, just like Nucleo's greedy path.
fn greedy(hay: const i64[:], bonus: const i64[:], needle: const i64[:], end: i64,
          trace: bool, matches: i64[>..]&, prefer: bool, base: i64 = 0) -> i64 {
    var start = end;
    var n = needle.len;
    while n > 0 {
        start -= 1;
        if hay[start] == needle[n - 1] { n -= 1; }
    }
    return calculate_score(hay, bonus, needle, start, end, trace, matches, prefer, base);
}

fn calculate_score(hay: const i64[:], bonus: const i64[:], needle: const i64[:],
                   start: i64, end: i64, trace: bool, matches: i64[>..]&, prefer: bool, base: i64 = 0) -> i64 {
    var cell = Score { value:16 + 2 * bonus[start], bonus:bonus[start] };
    if trace { matches.push(start); }
    var n = 1;
    var gap = false;
    for i in start + 1..end {
        if hay[i] == needle[n] {
            if gap { cell = Score { value:cell.value + 16 + bonus[i], bonus:bonus[i] }; }
            else { cell = consecutive(cell, bonus[i]); }
            if trace { matches.push(i); }
            n += 1;
            if n == needle.len { break; }
            gap = false;
        } else {
            cell.value = max(0, cell.value - (if gap { 1 } else { 3 }));
            gap = true;
        }
    }
    return cell.value + prefix_bonus(base+start, prefer);
}

// nucleo-matcher 0.3.1 lays out the prefiltered label, bonuses, row
// offsets, one score row and a byte per traceback cell in a 130 KiB
// slab. A greedy match wins by construction when the slab cannot fit.
fn fits_matrix(width: i64, count: i64, ascii: bool) -> bool {
    if width > 65535 || count > 2048 || width*count > 100*1024 { return false; }
    let bytes = width*(if ascii { 2 } else { 5 });
    let rows = ((bytes+1)&~1)+count*2;
    let scores = (rows+7)&~7;
    return scores + (width+1-count)*(8+count) <= 130*1024;
}

fn optimal(hay: const i64[:], bonus: const i64[:], needle: const i64[:], row: Score[>..]&,
           trace: bool, parents: i64[>..]&, matches: i64[>..]&, paths: bool,
           prefer: bool, base: i64 = 0, ascii: bool = true) -> i64 {
    if hay.len < needle.len { return -1; }
    if hay.len == needle.len || needle.len == 1 {
        return contiguous(hay, bonus, needle, Kind.Substring, trace, matches, paths, prefer, base);
    }
    // A linear prefilter rejects most labels without building any matrix.
    var p = 0;
    var start = 0;
    for ch, k in needle {
        while p < hay.len && hay[p] != ch { p += 1; }
        if p == hay.len { return -1; }
        if k == 0 { start = p; }
        p += 1;
    }
    // A matched prefix at a maximal boundary receives the highest
    // possible score for each character. Tracebacks still need a tie
    // break between equal scores, so only skip the matrix for scoring.
    if !trace && p == needle.len && base == 0 && bonus[0] == (if paths { 9 } else { 10 }) {
        return needle.len*(16+bonus[0])+bonus[0]+prefix_bonus(0, prefer);
    }
    var end = hay.len;
    while end > p && hay[end-1] != needle[needle.len-1] { end -= 1; }
    if end-start == needle.len {
        return contiguous(hay, bonus, needle, Kind.Substring, trace, matches, paths, prefer, base);
    }
    if !fits_matrix(end-start, needle.len, ascii) {
        return greedy(hay, bonus, needle, p, trace, matches, prefer, base);
    }
    return matrix(hay[start..end], bonus[start..end], needle, row, trace, parents, matches, prefer, base+start);
}

fn matrix(hay: const i64[:], bonus: const i64[:], needle: const i64[:], row: Score[>..]&,
          trace: bool, parents: i64[>..]&, matches: i64[>..]&, prefer: bool, base: i64) -> i64 {
    if trace { parents.resize(hay.len*needle.len, -1); }
    row.clear();
    for ch, i in hay {
        if ch == needle[0] {
            // Twice the bonus keeps half-point gaps until the last step.
            let initial = if base == 0 { 16 } else { 14 };
            let extra = if prefer { max(0, initial-base-i)/2 } else { 0 };
            row.push(Score { value:16 + 2 * bonus[i] + extra, bonus:bonus[i] });
        }
        else { row.push(Score {}); }
    }
    for k in 1..needle.len {
        var diagonal = row[k - 1];
        var gap = -1;
        var gap_start = -1;
        for i in k..hay.len {
            var next = Score {};
            if hay[i] == needle[k] {
                var previous = i-1;
                if diagonal.value >= 0 { next = consecutive(diagonal, bonus[i]); }
                if gap >= 0 && gap + 16 + bonus[i] >= next.value {
                    next.value = gap + 16 + bonus[i];
                    next.bonus = bonus[i];
                    previous = gap_start;
                }
                if trace { parents[k*hay.len+i] = previous; }
            }
            if gap >= 0 { gap = max(0, gap - 1); }
            if diagonal.value >= 0 && diagonal.value-3 > gap {
                gap = diagonal.value-3;
                gap_start = i-1;
            }
            diagonal = row[i];
            row[i] = next;
        }
    }
    var best = -1;
    var at = -1;
    for i in needle.len - 1..hay.len {
        if row[i].value >= best { best = row[i].value; at = i; }
    }
    if trace && best >= 0 {
        var k = needle.len-1;
        while k >= 0 {
            matches.push(base+at);
            if k > 0 { at = parents[k*hay.len+at]; }
            k -= 1;
        }
    }
    return best;
}

// Unicode substring candidates in nucleo-matcher 0.3.1 update the
// preceding class on occurrences of the first pattern scalar only. That
// affects both which occurrence wins and single-character scores.
fn unicode_substring(m: Matcher&, needle: const i64[:], trace: bool) -> i64 {
    let hay = m.normalized[..];
    let single = needle.len == 1;
    let end = if single { hay.len } else { hay.len-needle.len };
    var previous = if m.paths { Class.Delimiter } else { Class.Space };
    var found = false;
    var start = -1;
    var best = -1;
    for i in end {
        if hay[i] != needle[0] || (m.classified.len > 0 && m.classified[i] != needle[0]) { continue; }
        let current = classify(m.chars[i], m.paths, trace);
        let bonus = if found { bonus_for(previous, current, m.paths) } else { m.bonus[i] };
        previous = current;
        found = true;
        if bonus <= best || (!single && hay[i..i+needle.len] != needle) { continue; }
        start = i;
        best = bonus;
        if bonus >= (if m.paths { 8 } else { 10 }) { break; }
    }
    if start < 0 { return -1; }
    if !single && m.classified.len > 0 {
        return calculate_score(m.classified, m.bonus, needle, start, start+needle.len, trace, m.positions, m.prefer_prefix);
    }
    if trace { for j in needle.len { m.positions.push(start+j); } }
    if single { return 16+2*best; }
    var cell = Score { value:16+2*m.bonus[start], bonus:m.bonus[start] };
    for i in 1..needle.len { cell = consecutive(cell, m.bonus[start+i]); }
    return cell.value+prefix_bonus(start, m.prefer_prefix);
}

fn literal_score(m: Matcher&, atom: Atom, needle: const i64[:], ascii: bool, trace: bool) -> i64 {
    // The case-sensitive ASCII exact matcher compares the complete
    // byte strings, even for an anchored prefix or postfix.
    if ascii && !atom.fold && atom.kind != Kind.Substring && needle.len != m.chars.len { return -1; }
    // Nucleo's ASCII substring prefilter searches for a literal prefix
    // when the first alphabetic byte follows several punctuation bytes.
    // Its candidate window ends at the last possible start for that byte.
    if ascii && atom.kind == Kind.Substring && atom.fold && needle.len < m.chars.len {
        var first = 0;
        while first < needle.len && !hx::char_is_lowercase(needle[first]) { first += 1; }
        if first >= 2 && first < needle.len {
            let end = m.chars.len - needle.len + first;
            return contiguous(m.chars[..end], m.bonus, needle, atom.kind, trace, m.positions, m.paths, m.prefer_prefix);
        }
    }
    return contiguous(m.normalized, m.bonus, needle, atom.kind, trace, m.positions, m.paths, m.prefer_prefix, 0, m.classified);
}

// Nucleo's prefilter and exact matcher apply simple folding directly.
// Its matrix matcher folds by character class when normalization is off.
// Lowercase forms with a different simple fold (such as final sigma)
// keep their original code point in the matrix and in score calculation.
fn class_fold(m: Matcher&) {
    for ch, i in m.chars {
        if ch != m.normalized[i] && hx::char_is_lowercase(ch) {
            if m.classified.len == 0 { m.classified.append(m.normalized); }
            m.classified[i] = ch;
        }
    }
}

fn class_match(m: Matcher&, needle: const i64[:], trace: bool) -> i64 {
    var a = 0;
    var b = m.chars.len;
    while a < b && m.normalized[a] != needle[0] { a += 1; }
    while b > a && m.normalized[b-1] != needle[needle.len-1] { b -= 1; }
    if b-a < needle.len { return -1; }
    if b-a == needle.len {
        return contiguous(m.normalized, m.bonus, needle, Kind.Substring, trace, m.positions,
                          m.paths, m.prefer_prefix, 0, m.classified);
    }
    // The prefilter uses simple folding. Matrix entries use the
    // class-sensitive form, so the first eligible match can move right
    // without changing the prefix bonus's original starting column.
    if fits_matrix(b-a, needle.len, false) {
        return matrix(m.classified[a..b], m.bonus[a..b], needle, m.row, trace, m.parents, m.positions, m.prefer_prefix, a);
    }
    return optimal(m.classified, m.bonus, needle, m.row, trace, m.parents, m.positions, m.paths, m.prefer_prefix, 0, false);
}

// Score short ASCII patterns by visiting only matching cells. The gap
// from column p to i costs 3 on entry, then 1 per extra skipped byte.
// max(score[p] + p) suffices to recover the best such predecessor. An
// adjacent match always beats its own gapped score by at least 2.
struct Sparse {
    at: i64 = -2, adjacent: Score = Score {}, best: i64 = -1,
}

fn sparse_ascii(m: Matcher&, label: const u8[:], atom: Atom, span: Span) -> i64 {
    // Bit 63-i belongs to character i of the whole pattern.
    const HIGH: u64 = 0x8000000000000000;
    if m.masks.len == 0 {
        m.masks.resize(128, 0);
        for ch, i in m.needle {
            if i < 64 && ch < 128 { m.masks[ch] |= HIGH >> i; }
        }
    }
    let size = atom.end-atom.start;
    let used = ~(0 as u64) << (64-size);
    let letters = m.letters[atom.start..atom.end];
    m.sparse.clear();
    m.sparse.resize(size, Sparse {});
    var top = -1;
    var p = span.first;
    while p < span.past {
        // Only columns with a letter of the atom matter. To look for
        // many letters takes longer than to look at each byte.
        var columns: u64 = 0x8080808080808080;
        if size <= 8 {
            columns = 0;
            let word = word_at(label, p);
            for letter in letters { columns |= find(word, letter); }
        }
        if span.past-p < 8 { columns &= ~(0 as u64) >> (64-8*(span.past-p)); }
        while columns != 0 {
            let i = p+ctz(columns)/8;
            columns &= columns-1;
            let byte = label[i];
            let c = if atom.fold && byte >= 'A' && byte <= 'Z' { byte+32 } else { byte };
            let hits = (m.masks[c] << atom.start) & used;
            if hits != 0 { top = max(top, sparse_column(m, i, hits, weight(label, i, m.paths), span.first == 0)); }
        }
        p += 8;
    }
    top
}

// Extend the paths that end before column i with each character of the
// atom that occurs there. Return the best score of a complete path.
inline fn sparse_column(m: Matcher&, i: i64, found: u64, bonus: i64, whole: bool) -> i64 {
    var top = -1;
    var hits = found;
    // Consume high needle indices first so repeated letters cannot
    // advance more than one position in this column.
    while hits != 0 {
        let k = 63-ctz(hits);
        hits &= hits-1;
        var cell = Score {};
        if k == 0 {
            let extra = if m.prefer_prefix { max(0, (if whole { 16 } else { 14 })-i)/2 } else { 0 };
            cell = Score { 16+2*bonus+extra, bonus };
        } else {
            let prev .= m.sparse[k-1];
            if prev.best < 0 { continue; }
            if prev.at == i-1 { cell = consecutive(prev.adjacent, bonus); }
            let gap = max(0, prev.best-i-1)+16+bonus;
            if gap >= cell.value { cell = Score { gap, bonus }; }
        }
        if k+1 == m.sparse.len { top = cell.value; }
        else {
            let slot .= m.sparse[k];
            slot.at = i;
            slot.adjacent = cell;
            slot.best = max(slot.best, cell.value+i);
        }
    }
    top
}

// Non-ASCII completion labels often reuse the same script and suffixes.
// Cache scalar properties per pattern, never whole labels or boundaries.
struct Glyph { ch: i32 = -1, folded: i32 = 0, category: u8 = 0, attrs: i32 = 0 }

fn class_index(ch: i64, paths: bool) -> u8 {
    let kinds = [Class.Space, Class.NonWord, Class.Delimiter, Class.Lower, Class.Upper, Class.Letter, Class.Number];
    let category = classify(ch, paths, false);
    for kind, i in kinds { if category == kind { return i as u8; } }
    0
}

fn prepare_one(m: Matcher&, label: const u8[:], atom: Atom) -> bool {
    m.chars.clear();
    m.normalized.clear();
    m.bonus.clear();
    if m.glyphs.len == 0 { m.glyphs.resize(64, Glyph {}); }
    let base = if m.paths { 128 } else { 0 };
    var prior = ascii_table.classes[base + (if m.paths { '/' } else { ' ' })];
    var ascii_bases = true;
    var p = 0;
    while p < label.len {
        let byte = label[p];
        var category: u8 = 0;
        if byte < 128 {
            category = ascii_table.classes[base+byte];
            m.chars.push(byte);
            m.normalized.push(if atom.fold && byte >= 'A' && byte <= 'Z' { byte+32 } else { byte });
            if p+1 == label.len || label[p+1] < 128 {
                p += if byte == '\r' && p+1 < label.len && label[p+1] == '\n' { 2 } else { 1 };
            } else if hx::single_scalar_after(label, p+1, hx::unicode_attrs(byte)) { p++; }
            else { p = hx::next_grapheme(label, p, true); }
        } else {
            ascii_bases = false;
            let ch, next = hx::decode_char(label, p);
            let slot .= m.glyphs[ch&63];
            if slot.ch != ch {
                slot.ch = ch as i32;
                slot.attrs = hx::unicode_attrs(ch) as i32;
                slot.category = class_index(ch, m.paths);
                let c = if atom.normalize { normalize(ch) } else { ch };
                slot.folded = (if atom.fold { case_fold(c) } else { c }) as i32;
            }
            category = slot.category;
            m.chars.push(ch);
            m.normalized.push(slot.folded);
            if (byte&192) != 128 && hx::single_scalar_after(label, next, slot.attrs) { p = next; }
            else { p = hx::next_grapheme(label, p, true); }
        }
        m.bonus.push(ascii_table.weights[base/2+8*prior+category]);
        prior = category;
    }
    ascii_bases
}

// Derive the ASCII lookups from the Unicode scorer so path separators
// and boundary weights have one definition.
struct AsciiTables {
    // The second half is for paths.
    classes: u8[256] = [0;256],
    weights: u8[128] = [0;128],
    ready: bool = false,
}
var ascii_table = AsciiTables {};

fn init_ascii() {
    if ascii_table.ready { return; }
    let kinds = [Class.Space, Class.NonWord, Class.Delimiter, Class.Lower, Class.Upper, Class.Letter, Class.Number];
    for p in 2 {
        for c in 128 {
            ascii_table.classes[p*128+c] = class_index(c, p == 1);
        }
        for left, i in kinds {
            for right, j in kinds { ascii_table.weights[p*64+i*8+j] = bonus_for(left, right, p == 1) as u8; }
        }
    }
    ascii_table.ready = true;
}

inline fn weight(label: const u8[:], at: i64, paths: bool) -> i64 {
    let base = if paths { 128 } else { 0 };
    let left = if at > 0 { label[at-1] } else if paths { '/' } else { ' ' };
    return ascii_table.weights[base/2+8*ascii_table.classes[base+left]+ascii_table.classes[base+label[at]]];
}

// The next eight bytes of a label. Zeros follow its end.
inline fn word_at(label: const u8[:], at: i64) -> u64 {
    let left = label.len-at;
    if left >= 8 { return binary::u64le(label, at); }
    if label.len >= 8 { return binary::u64le(label, label.len-8) >> (64-8*left); }
    var word: u64 = 0;
    for byte, i in label[at..] { word |= (byte as u64) << (8*i); }
    word
}

// True if each byte is one grapheme.
fn plain(label: const u8[:], single_line: bool) -> bool {
    var p = 0;
    while p < label.len {
        let word = word_at(label, p);
        if (word & 0x8080808080808080) != 0 { return false; }
        if !single_line && lanes::zero(word ^ 0x0d0d0d0d0d0d0d0d) != 0 { return false; }
        p += 8;
    }
    true
}

// The place where the letters of an atom follow each other the
// earliest, and the end of the last occurrence of its last letter.
struct Span { first: i64 = -1, matched: i64 = -1, past: i64 = -1 }

fn locate(label: const u8[:], letters: const Letter[:]) -> Span {
    var span = Span {};
    var n = 0;
    var p = 0;
    while p < label.len {
        let word = word_at(label, p);
        // The bytes of the label behind the last match.
        var free = if label.len-p < 8 { ~(0 as u64) >> (64-8*(label.len-p)) } else { ~(0 as u64) };
        while n < letters.len {
            let hits = find(word, letters[n]) & free;
            if hits == 0 { break; }
            let at = p+ctz(hits)/8;
            if n == 0 { span.first = at; }
            n += 1;
            if n == letters.len { span.matched = at+1; span.past = at+1; }
            free &= ~(hits^(hits-1));
        }
        if n == letters.len {
            let hits = find(word, letters[n-1]) & free;
            if hits != 0 { span.past = p+8-clz(hits)/8; }
        }
        p += 8;
    }
    span
}

// The end of the row at `at` in lines of labels. False if the longest
// atom cannot match it, which most rows show without being scored.
fn next_row(m: const Matcher&, rows: const u8[:], at: i64) -> i64, bool {
    let letters = if m.lead < 0 { m.letters[..0] } else { m.letters[m.atoms[m.lead].start..m.atoms[m.lead].end] };
    var n = 0;
    var seen: u64 = 0;
    var p = at;
    while p < rows.len {
        let word = word_at(rows, p);
        let breaks = lanes::zero(word ^ 0x0a0a0a0a0a0a0a0a);
        // The bytes before the line break and behind the last match.
        var free = ~breaks & (breaks-1);
        seen |= word & free;
        while n < letters.len {
            let hits = find(word, letters[n]) & free;
            if hits == 0 { break; }
            n += 1;
            free &= ~(hits^(hits-1));
        }
        if breaks != 0 { p += ctz(breaks)/8; break; }
        p += 8;
    }
    return min(p, rows.len), n == letters.len || (seen & 0x8080808080808080) != 0;
}

fn ascii_single(m: const Matcher&, label: const u8[:], letter: Letter) -> i64 {
    let threshold = if m.paths { 8 } else { 10 };
    var best = -1;
    var p = 0;
    while p < label.len && best < threshold {
        var hits = find(word_at(label, p), letter);
        while hits != 0 && best < threshold {
            let at = p+ctz(hits)/8;
            if at >= label.len { break; }
            best = max(best, weight(label, at, m.paths));
            hits &= hits-1;
        }
        p += 8;
    }
    if best < 0 { return -1; }
    16+2*best+prefix_bonus(0, m.prefer_prefix && label.len == 1)
}

// The score of a fuzzy atom in a plain label. Only the span that the
// match can use is ever laid out.
fn ascii_atom(m: Matcher&, label: const u8[:], atom: Atom) -> i64 {
    let size = atom.end-atom.start;
    if size == 1 { return ascii_single(m, label, m.letters[atom.start]); }
    let span = locate(label, m.letters[atom.start..atom.end]);
    if span.matched < 0 { return -1; }
    if span.matched-span.first == size {
        // A contiguous match at the strongest boundary attains the
        // upper bound on every subsequent transition.
        let best = weight(label, span.first, m.paths);
        if best == (if m.paths { 9 } else { 10 }) && (!m.prefer_prefix || span.first == 0) {
            return size*(16+best)+best+prefix_bonus(span.first, m.prefer_prefix);
        }
        if span.past == span.matched {
            var cell = Score { 16+2*best, best };
            for i in span.first+1..span.past { cell = consecutive(cell, weight(label, i, m.paths)); }
            return cell.value+prefix_bonus(span.first, m.prefer_prefix);
        }
    }
    let linear = !fits_matrix(span.past-span.first, size, true);
    if !linear && atom.end <= 64 { return sparse_ascii(m, label, atom, span); }
    let past = if linear { span.matched } else { span.past };
    m.bonus.clear();
    m.normalized.clear();
    for i in span.first..past {
        let byte = label[i];
        m.bonus.push(weight(label, i, m.paths));
        m.normalized.push(if atom.fold && byte >= 'A' && byte <= 'Z' { byte+32 } else { byte });
    }
    let needle = m.needle[atom.start..atom.end];
    if linear { return greedy(m.normalized, m.bonus, needle, past-span.first, false, m.positions, m.prefer_prefix, span.first); }
    return optimal(m.normalized, m.bonus, needle, m.row, false, m.parents, m.positions, m.paths, m.prefer_prefix, span.first);
}

// Most paths are ASCII and lack a letter of some atom. Return -2 if the
// label needs the grapheme path: it is not plain, or it has the letters
// of an atom that is not fuzzy.
fn ascii_score(m: Matcher&, label: const u8[:], single_line: bool) -> i64 {
    if !plain(label, single_line) { return -2; }
    m.length = label.len;
    var total = 0;
    var unsure = false;
    for atom in m.atoms {
        if atom.kind == Kind.Fuzzy {
            let value = ascii_atom(m, label, atom);
            if value < 0 { return -1; }
            total += value;
        } else if locate(label, m.letters[atom.start..atom.end]).matched >= 0 { unsure = true; }
        else if !atom.invert { return -1; }
    }
    if unsure { -2 } else { total }
}

// The completion menu constructs Utf32Str directly. If all graphemes
// start with ASCII scalars, Nucleo scores the original bytes, including
// the bytes of any attached marks. High bytes cannot match an ASCII
// needle, but affect the gap length and the next character's bonus.
fn byte_score(m: Matcher&, label: const u8[:], trace: bool) -> i64 {
    m.normalized.clear();
    m.bonus.clear();
    var prior = Class.Space;
    for byte in label {
        let kind = if byte < 128 { classify(byte, false, false) } else { Class.NonWord };
        m.normalized.push(if kind == Class.Upper { byte+32 } else { byte });
        m.bonus.push(bonus_for(prior, kind, false));
        prior = kind;
    }
    m.length = label.len;
    optimal(m.normalized, m.bonus, m.needle, m.row, trace, m.parents, m.positions, false, true)
}

// A caller that has just split on LF can set single_line. An isolated CR
// is one whitespace grapheme, unlike the two-byte CRLF in arbitrary input.
fn score(m: Matcher&, label: const u8[:], trace: bool = false, single_line: bool = false) -> i64 {
    if trace { m.positions.clear(); }
    if m.atoms.len == 0 { return 0; }
    if !trace {
        let value = ascii_score(m, label, single_line);
        if value != -2 { return value; }
    }
    // Utf32Str::new falls back to ASCII when every grapheme starts
    // with an ASCII scalar. Utf32String retains the original pattern
    // type, so e + a combining mark is still a Unicode needle.
    var ascii_bases = true;
    let single = !trace && m.atoms.len == 1 && m.atoms[0].kind == Kind.Fuzzy;
    if single { ascii_bases = prepare_one(m, label, m.atoms[0]); }
    else {
        prepare(m, label, trace);
        if m.chars.len != label.len {
            for c in m.chars { if c >= 128 { ascii_bases = false; break; } }
        }
    }
    if m.completion && ascii_bases && m.chars.len != label.len && !m.atoms[0].unicode {
        return byte_score(m, label, trace);
    }
    m.length = m.chars.len;
    var total = 0;
    for atom in m.atoms {
        if atom.unicode && ascii_bases {
            if atom.invert { continue; }
            return -1;
        }
        if !single {
            m.normalized.clear();
            for ch in m.chars {
                let c = if atom.normalize { normalize(ch) } else { ch };
                m.normalized.push(if atom.fold { case_fold(c) } else { c });
            }
        }
        let needle = m.needle[atom.start..atom.end];
        let ascii = m.chars.len == label.len;
        m.classified.clear();
        if atom.fold && !atom.normalize { class_fold(m); }
        let substring = atom.kind == Kind.Substring || (atom.kind == Kind.Fuzzy && needle.len == 1);
        let value = if !ascii && substring && needle.len < m.chars.len {
            unicode_substring(m, needle, trace)
        } else if atom.kind == Kind.Fuzzy && m.classified.len > 0 {
            class_match(m, needle, trace)
        } else if atom.kind == Kind.Fuzzy {
            optimal(m.normalized, m.bonus, needle, m.row, trace, m.parents, m.positions, m.paths, m.prefer_prefix, 0, ascii)
        } else { literal_score(m, atom, needle, ascii, trace) };
        if atom.invert == (value >= 0) { return -1; }
        if value > 0 { total += value; }
    }
    return total;
}

// Recover only the winning path for displayed candidates. Atoms can
// overlap or appear out of order. Draw each matched grapheme once.
fn indices(m: Matcher&, label: const u8[:], out: i64[>..]&) -> i64 {
    let value = score(m, label, true);
    if value < 0 { return -1; }
    sort(m.positions) { a, b => a < b };
    var p = 0;
    var n = 0;
    var last = -1;
    for idx in m.positions {
        if idx == last { continue; }
        if m.length == label.len { p = idx; }
        else { while n < idx { p = hx::next_grapheme(label, p, true); n += 1; } }
        out.push(p);
        last = idx;
    }
    return value;
}

fn fuzzy_match(pattern: const u8[:], label: const u8[:], paths: bool = false) -> i64 {
    var matcher = Matcher {};
    parse(matcher, pattern, paths, false);
    return score(matcher, label);
}
