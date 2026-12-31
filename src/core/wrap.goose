// Port of helix-core/src/wrap.rs. Match textwrap's refill options with an
// ASCII space separator, no hyphenation, and optimal-fit line penalties.
namespace hx;

import std;
import core.chars;
import core.line_ending;

fn reflow_prefix(line: const u8[:]) -> const u8[:] {
    var p = 0;
    for ch in line {
        if ch != ' ' && ch != '-' && ch != '+' && ch != '*' && ch != '>' && ch != '#' && ch != '/' { break; }
        p += 1;
    }
    return line[..p];
}

fn reflow_unfill(text: const u8[:], flat: u8[>..]&) -> const u8[:], const u8[:], bool {
    var initial = text[..0];
    var subsequent = text[..0];
    var p = 0;
    var lines = 0;
    while p < text.len {
        let prefix = reflow_prefix(text[p..line_end(text,p)]);
        if lines == 0 { initial = prefix; }
        else if lines == 1 { subsequent = prefix; }
        else {
            var n = 0;
            while n < prefix.len && n < subsequent.len && prefix[n] == subsequent[n] { n += 1; }
            subsequent = subsequent[..n];
        }
        lines += 1;
        p = next_line(text,p);
    }
    p = 0;
    lines = 0;
    // The last line keeps its ending if that is LF or if every other line
    // with text ends in CRLF too. Blank lines have no say in this.
    var ending = text[..0];
    while p < text.len {
        let end = line_end(text,p);
        let next = next_line(text,p);
        if p < end {
            if lines > 0 { flat.push(' '); }
            let prefix = if lines == 0 { initial } else { subsequent };
            flat.append(text[min(p + prefix.len,end)..end]);
            lines += 1;
            if next-end > 0 && ending.len != 1 { ending = text[end..next]; }
        }
        p = next;
    }
    return initial,subsequent,ending.len > 0 && ends_with(text,ending);
}

// The ASCII word separator runs before ANSI width calculation. Even
// an unfinished CSI or OSC escape cannot cross the end of a word.
fn reflow_escape(text: const u8[:], start: i64) -> i64 {
    if start+1 >= text.len || text[start+1] == ' ' { return start+1; }
    var p = next_char(text,start + 1);
    let kind = char_at(text,start + 1);
    while p < text.len && text[p] != ' ' && (kind == '[' || kind == ']') {
        let c = text[p];
        p += 1;
        if kind == '[' && c >= 64 && c <= 126 { break; }
        if kind == ']' && (c == 7 || (c == '\\' && text[p - 2] == 27)) { break; }
    }
    return p;
}

// textwrap 0.16.2 uses UnicodeWidthChar from unicode-width 0.2.0.
// These 24 scalars differ from the editor's 0.1.12 display table.
fn reflow_width(ch: i64) -> i64 {
    if ch < 128 { return if ch >= 32 && ch != 127 { 1 } else { 0 }; }
    if ch == 0x17a4 { return 2; }
    if ch == 0x17d8 { return 3; }
    if ch == 0x2d7f { return 1; }
    if ch == 0xad || ch == 0x605 || ch == 0x70f || ch == 0x890 || ch == 0x891 ||
       ch == 0x8e2 || ch == 0xd4e || ch == 0xa8fa || ch == 0x111c2 || ch == 0x111c3 ||
       ch == 0x1193f || ch == 0x11941 || ch == 0x11a3a || (ch >= 0x11a84 && ch <= 0x11a89) ||
       ch == 0x11d46 || ch == 0x11f02 { return 0; }
    return (unicode_attrs(ch) >> 13) & 3;
}

fn reflow_columns(text: const u8[:]) -> i64 {
    var p = 0;
    var column = 0;
    while p < text.len {
        let c,q = decode_char(text,p);
        if c == 27 { p = reflow_escape(text,p); continue; }
        column += reflow_width(c);
        p = q;
    }
    return column;
}

fn reflow_cost(width: i64, target: i64, last: bool, single: bool) -> i64 {
    if width > target { return (width - target) * 2500; }
    if !last { return (target - width) * (target - width); }
    return if single && 4 * width < target { 25 } else { 0 };
}

// A candidate is the best line start from its first winning column
// through the column before the next candidate takes over.
struct ReflowStart { index: i64, column: i64, cost: i64, first: i64 }

// Source byte positions and chosen predecessors are nondecreasing.
// The convex line cost lets a later start overtake an earlier one just
// once. Store a monotone sequence v as bits set at i+v[i], so duplicates
// are distinct. Each trace uses at most two bits per input byte plus a sentinel.
fn mark_break(words: u64[>..]&, pos: i64) {
    let i = pos>>6;
    if i >= words.len { words.resize(i+1,0); }
    words[i] |= (1 as u64) << (pos&63);
}

// Drop skipped candidate starts and consume the next one in reverse.
// A wide output line can discard entire machine words at once.
fn take_break(words: u64[>..]&, skip: i64) -> i64 {
    var left = skip;
    loop {
        let i = words.len-1;
        var word = words[i];
        let count = popcount(word);
        if count <= left {
            left -= count;
            words.pop_n(1);
            continue;
        }
        for _ in left { word ^= (1 as u64) << (63-clz(word)); }
        let bit = 63-clz(word);
        words[i] = word ^ ((1 as u64) << bit);
        return (i<<6)+bit;
    }
}

root struct LineBreaks {
    initial: i64,
    subsequent: i64,
    total: i64,
    max_candidates: i64,
    words: i64 = 0,
    starts: u64[>..] = [],
    links: u64[>..] = [],
    candidates: ReflowStart[>..] = [],
    first: i64 = 0,
    previous: i64 = 0,
    next_cost: i64 = 0,
    last_cost: i64 = 0,
    last_index: i64 = 0,
}

// For any two possible starts, the later start gets better relative to
// the earlier one as the line end advances. This follows from the convex
// penalty (squared slack, linear overflow). Beyond the later target both
// penalties grow at the same rate. Resolve ties in favor of the earlier
// start, matching textwrap's leftmost minimum.
fn reflow_switch(a: i64, cost_a: i64, b: i64, cost_b: i64, column: i64, limit: i64) -> i64 {
    var low = column;
    var high = min(limit,b);
    if cost_b + reflow_cost(low,b,false,false) < cost_a + reflow_cost(low,a,false,false) { return low; }
    if high <= low || cost_b + reflow_cost(high,b,false,false) >= cost_a + reflow_cost(high,a,false,false) {
        return -1;
    }
    while low+1 < high {
        let mid = low+(high-low)/2;
        if cost_b + reflow_cost(mid,b,false,false) < cost_a + reflow_cost(mid,a,false,false) {
            high = mid;
        } else { low = mid; }
    }
    return high;
}

// Online optimal-fit line breaking. Each possible last line has an
// orphan penalty instead of squared slack. Knowing the final column lets
// us evaluate it once, as each candidate enters, and forget its cost
// when the start can no longer win an interior line.
fn reflow_word(state: LineBreaks&, start: i64, column: i64, width: i64, last: bool) -> bool {
    let j = state.words;
    mark_break(state.starts,j+start);
    mark_break(state.links,j+state.previous);
    state.words += 1;
    if j == 0 { state.last_cost = reflow_cost(state.total,state.initial,true,last); }
    else {
        let cost = state.next_cost+reflow_cost(state.total-column,state.subsequent,true,last);
        if cost < state.last_cost { state.last_cost = cost; state.last_index = j; }
    }
    if last { return true; }
    let end = column+width;
    var best = reflow_cost(end,state.initial,false,false);
    var previous = 0;
    if j > 0 {
        while state.first+1 < state.candidates.len && state.candidates[state.first+1].first <= end {
            state.first += 1;
        }
        // Keep only active candidates. Move the suffix at most once
        // per expired prefix of equal or greater size.
        if (state.first >= 1024 && state.first*2 >= state.candidates.len) ||
           (state.first > 0 && state.candidates.len == state.max_candidates) {
            let count = state.candidates.len-state.first;
            state.candidates[..count].move_from(state.candidates[state.first..]);
            state.candidates.pop_n(state.first);
            state.first = 0;
        }
        var begin = end;
        while state.candidates.len > state.first {
            let old = state.candidates[state.candidates.len-1];
            let low = max(end,old.first);
            let at = reflow_switch(old.column+state.subsequent,old.cost,
                                   column+state.subsequent,state.next_cost,low,state.total);
            if at != low { begin = at; break; }
            let _ = state.candidates.pop();
        }
        if begin >= 0 {
            if state.candidates.len == state.max_candidates { return false; }
            state.candidates.push(ReflowStart { index:j,column:column,cost:state.next_cost,first:begin });
        }
        let chosen = state.candidates[state.first];
        let cost = chosen.cost+reflow_cost(end-chosen.column,state.subsequent,false,false);
        if cost < best { best = cost; previous = chosen.index; }
    }
    state.next_cost = best+1000;
    // Once a later candidate wins it also beats the previous choice
    // for every subsequent endpoint, including ties on byte positions.
    assert(previous >= state.previous);
    state.previous = previous;
    return true;
}

fn reflow_words(text: const u8[:], limit: i64, state: LineBreaks&) -> bool {
    var p = 0;
    var column = 0;
    while p < text.len {
        var start = p;
        var width = 0;
        while p < text.len && text[p] != ' ' {
            let c,q = decode_char(text,p);
            if c == 27 { p = reflow_escape(text,p); continue; }
            let w = reflow_width(c);
            if width > 0 && width + w > limit {
                if !reflow_word(state,start,column,width,false) { return false; }
                column += width;
                start = p;
                width = 0;
            }
            width += w;
            p = q;
        }
        if !reflow_word(state,start,column,width,p == text.len) { return false; }
        column += width;
        while p < text.len && text[p] == ' ' { column += 1; p += 1; }
    }
    return true;
}

fn reflow_flat(text: const u8[:], initial: const u8[:], subsequent: const u8[:],
               width: i64, out: u8[>..]&, limit: i64) -> bool {
    var size = text.len;
    while size > 0 && text[size-1] == ' ' { size -= 1; }
    let body = text[..size];
    if initial.len > limit-out.len { return false; }
    out.append(initial);
    let total = if size+initial.len <= width { 0 } else { reflow_columns(body) };
    if size == 0 || total+initial.len <= width {
        if size > limit-out.len { return false; }
        out.append(body);
        return true;
    }
    var state = LineBreaks { initial:max(1,width-initial.len),
                             subsequent:max(1,width-subsequent.len),total:total,
                             max_candidates:max(256,limit/32), .. };
    if initial.len > 0 && !reflow_word(state,0,0,0,false) { return false; }
    if !reflow_words(body,max(0,width-subsequent.len),state) { return false; }

    // Follow the winning chain backwards, converting word indices into
    // output line starts. The resulting bitset is indexed by source byte.
    var breaks: u64[>..] = [];
    var chosen = state.last_index;
    var past = state.words;
    while chosen > 0 {
        let skip = past-1-chosen;
        let pos = take_break(state.starts,skip)-chosen;
        let prev = take_break(state.links,skip)-chosen;
        mark_break(breaks,pos);
        past = chosen;
        chosen = prev;
    }
    var start = 0;
    for bits,i in breaks {
        var mask = bits;
        while mask != 0 {
            let at = (i<<6)+ctz(mask);
            var end = at;
            while end > start && body[end-1] == ' ' { end -= 1; }
            if end-start+1+subsequent.len > limit-out.len { return false; }
            out.append(body[start..end]);
            out.push('\n');
            out.append(subsequent);
            start = at;
            mask &= mask-1;
        }
    }
    if size-start > limit-out.len { return false; }
    out.append(body[start..]);
    return true;
}

fn reflow_bounded(text: const u8[:], width: i64, out: u8[>..]&, limit: i64) -> bool {
    let base = out.len;
    var ok = false;
    if next_lf(text,0) == text.len {
        let prefix = reflow_prefix(text);
        ok = reflow_flat(text[prefix.len..],prefix,text[..0],width,out,limit);
    } else {
        var flat: u8[>..] = [];
        let initial,subsequent,trailing = reflow_unfill(text,flat);
        ok = reflow_flat(flat,initial,subsequent,width,out,limit);
        if ok && trailing {
            if out.len >= limit { ok = false; }
            else { out.push('\n'); }
        }
    }
    if !ok { out.pop_n(out.len-base); }
    return ok;
}

fn reflow_hard_wrap(text: const u8[:], width: i64, out: u8[>..]&) {
    let _ = reflow_bounded(text,width,out,0x7fffffffffffffff);
}
