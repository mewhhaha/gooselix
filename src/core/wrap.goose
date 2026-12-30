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
    while p < text.len {
        let end = line_end(text,p);
        if p < end {
            if lines > 0 { flat.push(' '); }
            let prefix = if lines == 0 { initial } else { subsequent };
            flat.append(text[min(p + prefix.len,end)..end]);
            lines += 1;
        }
        p = next_line(text,p);
    }
    return initial,subsequent,lines > 0 && text.len > 0 && text[text.len - 1] == '\n';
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

// The editor's Wasm module allows at most 16,384 64 KiB pages. Both a
// byte offset and a word index fit in 32 bits. Only these two values
// survive after a candidate leaves the active set.
struct ReflowLink { start: u32, previous: u32 }

root struct LineBreaks {
    initial: i64,
    subsequent: i64,
    total: i64,
    links: ReflowLink[>..] = [],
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
fn reflow_word(state: LineBreaks&, start: i64, column: i64, width: i64, last: bool) {
    let j = state.links.len;
    state.links.push(ReflowLink { start:start as u32,previous:state.previous as u32 });
    if j == 0 { state.last_cost = reflow_cost(state.total,state.initial,true,last); }
    else {
        let cost = state.next_cost+reflow_cost(state.total-column,state.subsequent,true,last);
        if cost < state.last_cost { state.last_cost = cost; state.last_index = j; }
    }
    if last { return; }
    let end = column+width;
    var best = reflow_cost(end,state.initial,false,false);
    var previous = 0;
    if j > 0 {
        while state.first+1 < state.candidates.len && state.candidates[state.first+1].first <= end {
            state.first += 1;
        }
        // Keep only active candidates. Move the suffix at most once
        // per expired prefix of equal or greater size.
        if state.first >= 1024 && state.first*2 >= state.candidates.len {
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
            state.candidates.push(ReflowStart { index:j,column:column,cost:state.next_cost,first:begin });
        }
        let chosen = state.candidates[state.first];
        let cost = chosen.cost+reflow_cost(end-chosen.column,state.subsequent,false,false);
        if cost < best { best = cost; previous = chosen.index; }
    }
    state.next_cost = best+1000;
    state.previous = previous;
}

fn reflow_words(text: const u8[:], limit: i64, state: LineBreaks&) {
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
                reflow_word(state,start,column,width,false);
                column += width;
                start = p;
                width = 0;
            }
            width += w;
            p = q;
        }
        reflow_word(state,start,column,width,p == text.len);
        column += width;
        while p < text.len && text[p] == ' ' { column += 1; p += 1; }
    }
}

fn reflow_flat(text: const u8[:], initial: const u8[:], subsequent: const u8[:],
               width: i64, out: u8[>..]&) {
    var size = text.len;
    while size > 0 && text[size-1] == ' ' { size -= 1; }
    let body = text[..size];
    if size == 0 || size+initial.len <= width {
        out.append(initial);
        out.append(body);
        return;
    }
    let total = reflow_columns(body);
    if total+initial.len <= width {
        out.append(initial);
        out.append(body);
        return;
    }
    var state = LineBreaks { initial:max(1,width-initial.len),
                             subsequent:max(1,width-subsequent.len),total:total, .. };
    if initial.len > 0 { reflow_word(state,0,0,0,false); }
    reflow_words(body,max(0,width-subsequent.len),state);

    // Reverse the winning chain in place, then emit the original byte
    // slices in order without allocating a second list of line breaks.
    var first = state.last_index;
    var past = state.links.len;
    loop {
        let previous = state.links[first].previous;
        state.links[first].previous = past as u32;
        past = first;
        if first == 0 { break; }
        first = previous;
    }
    while first < state.links.len {
        let start = state.links[first].start;
        past = state.links[first].previous;
        var end = if past == state.links.len { size } else { state.links[past].start as i64 };
        while end > start && body[end-1] == ' ' { end -= 1; }
        if first == 0 { out.append(initial); }
        else { out.push('\n'); out.append(subsequent); }
        out.append(body[start..end]);
        first = past;
    }
}

fn reflow_hard_wrap(text: const u8[:], width: i64, out: u8[>..]&) {
    if next_lf(text,0) == text.len {
        let prefix = reflow_prefix(text);
        reflow_flat(text[prefix.len..],prefix,text[..0],width,out);
        return;
    }
    var flat: u8[>..] = [];
    let initial,subsequent,trailing = reflow_unfill(text,flat);
    reflow_flat(flat,initial,subsequent,width,out);
    if trailing { out.push('\n'); }
}
