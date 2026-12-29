// Port of helix-core/src/fuzzy.rs and the Nucleo 0.3.1 pattern matcher
// used by helix-term's pickers (MPL-2.0). Scores are in grapheme units.
namespace fuzzy;

import std;
import core.chars;
import core.graphemes;
import core.fuzzy_normalize;

enum Kind { Fuzzy, Substring, Prefix, Postfix, Exact }
enum Class { Space, NonWord, Delimiter, Lower, Upper, Letter, Number }

struct Atom {
    start: i64,
    end: i64,
    kind: Kind,
    invert: bool,
    fold: bool,
    normalize: bool,
}

struct Score { value: i64 = -1, bonus: i64 = 0 }

// Reuse row storage between labels. Only the previous pattern row and
// current diagonal are needed when reporting scores without highlights.
root struct Matcher {
    atoms: Atom[>..] = [],
    needle: i64[>..] = [],
    chars: i64[>..] = [],
    normalized: i64[>..] = [],
    bonus: i64[>..] = [],
    row: Score[>..] = [],
    parents: i64[>..] = [],
    positions: i64[>..] = [],
    paths: bool = false,
}

fn normalize(ch: i64) -> i64 {
    if ch < 192 || ch > 8580 { return ch; }
    return hx::case_mapping(ch,ASCII_SOURCE,ASCII_TARGET);
}

fn classify(ch: i64, paths: bool) -> Class {
    if hx::char_is_lowercase(ch) { return Class.Lower; }
    if hx::char_is_uppercase(ch) { return Class.Upper; }
    if hx::char_is_numeric(ch) { return Class.Number; }
    if ch >= 128 && hx::char_is_alphabetic(ch) { return Class.Letter; }
    if hx::char_is_space(ch) { return Class.Space; }
    if ch == '/' || ch == ':' || (!paths && (ch == ',' || ch == ';' || ch == '|')) { return Class.Delimiter; }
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

fn add_atom(m: Matcher&, raw: const u8[:], syntax: bool) {
    var p = 0;
    var limit = raw.len;
    var kind = Kind.Fuzzy;
    var invert = false;
    var dollar = false;
    if syntax {
        if starts_with(raw,"!") { p += 1; invert = true; }
        else if starts_with(raw,"\\!") { p += 1; }
        if p < limit {
            if raw[p] == '^' { kind = Kind.Prefix; p += 1; }
            else if raw[p] == '\'' { kind = Kind.Substring; p += 1; }
            else if raw[p] == '\\' && p + 1 < limit && (raw[p + 1] == '\'' || raw[p + 1] == '^') { p += 1; }
        }
        if ends_with(raw[p..],"\\$") { limit -= 2; dollar = true; }
        else if p < limit && raw[limit - 1] == '$' {
            limit -= 1;
            kind = if kind == Kind.Fuzzy { Kind.Postfix } else { Kind.Exact };
        }
        if invert && kind == Kind.Fuzzy { kind = Kind.Substring; }
    }
    let start = m.needle.len;
    var fold = true;
    var plain = true;
    while p < limit {
        if syntax && raw[p] == '\\' && p + 1 < limit && raw[p + 1] == ' ' { p += 1; }
        let ch = hx::char_at(raw,p);
        if hx::simple_case_fold(ch) != ch { fold = false; }
        if normalize(ch) != ch { plain = false; }
        m.needle.push(ch);
        p = hx::next_grapheme(raw,p,true);
    }
    if dollar { m.needle.push('$'); }
    if m.needle.len > start {
        m.atoms.push(Atom { start:start,end:m.needle.len,kind:kind,invert:invert,fold:fold,normalize:plain });
    }
}

fn parse(m: Matcher&, query: const u8[:], paths: bool = false, syntax: bool = true) {
    m.needle.clear();
    m.atoms.clear();
    m.paths = paths;
    if !syntax { add_atom(m,query,false); return; }
    var start = 0;
    for ch,i in query {
        if ch != ' ' || (i > 0 && query[i - 1] == '\\') { continue; }
        if i > start { add_atom(m,query[start..i],true); }
        start = i + 1;
    }
    if start < query.len { add_atom(m,query[start..],true); }
}

fn prepare(m: Matcher&, label: const u8[:]) {
    m.chars.clear();
    m.bonus.clear();
    var p = 0;
    var prior = if m.paths { Class.Delimiter } else { Class.Space };
    while p < label.len {
        let c = hx::char_at(label,p);
        let class = classify(c,m.paths);
        m.chars.push(c);
        m.bonus.push(bonus_for(prior,class,m.paths));
        prior = class;
        p = hx::next_grapheme(label,p,true);
    }
}

fn consecutive(prev: Score, bonus: i64) -> Score {
    var first = max(prev.bonus,4);
    if bonus >= 8 && bonus > first { first = bonus; }
    return Score { value:prev.value + 16 + max(first,bonus),bonus:first };
}

fn contiguous(hay: const i64[:], bonuses: const i64[:], needle: const i64[:], kind: Kind,
              trace: bool, matches: i64[>..]&) -> i64 {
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
            if bonuses[i] == 10 { break; }
        }
    }
    if start < 0 { return -1; }
    if trace { for j in needle.len { matches.push(start+j); } }
    var cell = Score { value:16 + 2 * bonuses[start],bonus:bonuses[start] };
    for i in 1..needle.len { cell = consecutive(cell,bonuses[start + i]); }
    return cell.value;
}

// Very long inputs use a forward subsequence scan followed by a backward
// pass to remove unnecessary leading gaps, just like Nucleo's greedy path.
fn greedy(hay: const i64[:], bonus: const i64[:], needle: const i64[:], end: i64,
          trace: bool, matches: i64[>..]&) -> i64 {
    var start = end;
    var n = needle.len;
    while n > 0 {
        start -= 1;
        if hay[start] == needle[n - 1] { n -= 1; }
    }
    var cell = Score { value:16 + 2 * bonus[start],bonus:bonus[start] };
    if trace { matches.push(start); }
    n = 1;
    var gap = false;
    for i in start + 1..end {
        if hay[i] == needle[n] {
            if gap { cell = Score { value:cell.value + 16 + bonus[i],bonus:bonus[i] }; }
            else { cell = consecutive(cell,bonus[i]); }
            if trace { matches.push(i); }
            n += 1;
            if n == needle.len { break; }
            gap = false;
        } else {
            cell.value = max(0,cell.value - (if gap { 1 } else { 3 }));
            gap = true;
        }
    }
    return cell.value;
}

fn optimal(hay: const i64[:], bonus: const i64[:], needle: const i64[:], row: Score[>..]&,
           trace: bool, parents: i64[>..]&, matches: i64[>..]&) -> i64 {
    if hay.len < needle.len { return -1; }
    if hay.len == needle.len || needle.len == 1 { return contiguous(hay,bonus,needle,Kind.Substring,trace,matches); }
    // A linear prefilter rejects most labels without building any matrix.
    var p = 0;
    for ch in needle {
        while p < hay.len && hay[p] != ch { p += 1; }
        if p == hay.len { return -1; }
        p += 1;
    }
    if hay.len * needle.len > 100000 { return greedy(hay,bonus,needle,p,trace,matches); }
    if trace { parents.resize(hay.len*needle.len,-1); }
    row.clear();
    for ch,i in hay {
        if ch == needle[0] { row.push(Score { value:16 + 2 * bonus[i],bonus:bonus[i] }); }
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
                if diagonal.value >= 0 { next = consecutive(diagonal,bonus[i]); }
                if gap >= 0 && gap + 16 + bonus[i] >= next.value {
                    next.value = gap + 16 + bonus[i];
                    next.bonus = bonus[i];
                    previous = gap_start;
                }
                if trace { parents[k*hay.len+i] = previous; }
            }
            if gap >= 0 { gap = max(0,gap - 1); }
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
            matches.push(at);
            if k > 0 { at = parents[k*hay.len+at]; }
            k -= 1;
        }
    }
    return best;
}

fn literal_score(m: Matcher&, atom: Atom, needle: const i64[:], ascii: bool, trace: bool) -> i64 {
    // Nucleo's ASCII substring prefilter searches for a literal prefix
    // when the first alphabetic byte follows several punctuation bytes.
    // Its candidate window ends at the last possible start for that byte.
    if ascii && atom.kind == Kind.Substring && atom.fold && needle.len < m.chars.len {
        var first = 0;
        while first < needle.len && !hx::char_is_lowercase(needle[first]) { first += 1; }
        if first >= 2 && first < needle.len {
            let end = m.chars.len - needle.len + first;
            return contiguous(m.chars[..end],m.bonus,needle,atom.kind,trace,m.positions);
        }
    }
    return contiguous(m.normalized,m.bonus,needle,atom.kind,trace,m.positions);
}

fn score(m: Matcher&, label: const u8[:], trace: bool = false) -> i64 {
    if trace { m.positions.clear(); }
    if m.atoms.len == 0 { return 0; }
    prepare(m,label);
    var total = 0;
    for atom in m.atoms {
        m.normalized.clear();
        for ch in m.chars {
            let c = if atom.normalize { normalize(ch) } else { ch };
            m.normalized.push(if atom.fold { hx::simple_case_fold(c) } else { c });
        }
        let needle = m.needle[atom.start..atom.end];
        let value = if atom.kind == Kind.Fuzzy { optimal(m.normalized,m.bonus,needle,m.row,trace,m.parents,m.positions) }
                    else { literal_score(m,atom,needle,m.chars.len == label.len,trace) };
        if atom.invert == (value >= 0) { return -1; }
        if value > 0 { total += value; }
    }
    return total;
}

// Recover only the winning path for displayed candidates. Atoms can
// overlap or appear out of order. Draw each matched grapheme once.
fn indices(m: Matcher&, label: const u8[:], out: i64[>..]&) -> i64 {
    let value = score(m,label,true);
    if value < 0 { return -1; }
    sort(m.positions) { a,b => a < b };
    var p = 0;
    var n = 0;
    var last = -1;
    for idx in m.positions {
        if idx == last { continue; }
        while n < idx { p = hx::next_grapheme(label,p,true); n += 1; }
        out.push(p);
        last = idx;
    }
    return value;
}

fn fuzzy_match(pattern: const u8[:], label: const u8[:], paths: bool = false) -> i64 {
    var matcher = Matcher {};
    parse(matcher,pattern,paths,false);
    return score(matcher,label);
}
