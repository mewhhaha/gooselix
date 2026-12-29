// Port of helix-core/src/wrap.rs. Match textwrap's refill options with an
// ASCII space separator, no hyphenation, and optimal-fit line penalties.
namespace hx;

import std;
import core.chars;
import core.line_ending;

struct ReflowWord {
    start: i64,
    end: i64,
    column: i64,
    width: i64,
}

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

fn reflow_escape(text: const u8[:], start: i64) -> i64 {
    var p = next_char(text,start + 1);
    let kind = char_at(text,start + 1);
    while p < text.len && (kind == '[' || kind == ']') {
        let c = text[p];
        p += 1;
        if kind == '[' && c >= 64 && c <= 126 { break; }
        if kind == ']' && (c == 7 || (c == '\\' && text[p - 2] == 27)) { break; }
    }
    return p;
}

fn reflow_words(text: const u8[:], limit: i64, words: ReflowWord[>..]&) {
    var p = 0;
    var column = 0;
    while p < text.len {
        var start = p;
        var width = 0;
        while p < text.len && text[p] != ' ' {
            let c,q = decode_char(text,p);
            if c == 27 { p = reflow_escape(text,p); continue; }
            let w = if c < 32 || (c >= 127 && c < 160) { 0 } else { (unicode_attrs(c) >> 13) & 3 };
            if width > 0 && width + w > limit {
                words.push(ReflowWord { start:start,end:p,column:column,width:width });
                column += width;
                start = p;
                width = 0;
            }
            width += w;
            p = q;
        }
        words.push(ReflowWord { start:start,end:p,column:column,width:width });
        column += width;
        while p < text.len && text[p] == ' ' { column += 1; p += 1; }
    }
}

fn reflow_cost(width: i64, target: i64, last: bool, single: bool) -> i64 {
    if width > target { return (width - target) * 2500; }
    if !last { return (target - width) * (target - width); }
    return if single && 4 * width < target { 25 } else { 0 };
}

// Dynamic programming over word boundaries. A line ending at j has a
// linear overflow penalty for every start before "fit". Its best start can
// therefore be maintained incrementally, avoiding a scan of all prior lines.
fn reflow_breaks(words: const ReflowWord[:], initial: i64, subsequent: i64, breaks: i64[>..]&) {
    var costs: i64[>..] = [0];
    var prev: i64[>..] = [0];
    var fit = 1;
    var overflow = -1;
    for word,j in words {
        let col = word.column + word.width;
        let last = j + 1 == words.len;
        var best = reflow_cost(col,initial,last,j == 0);
        var idx = 0;
        while fit <= j && col - words[fit].column > subsequent {
            if overflow < 0 || costs[fit] - 2500 * words[fit].column < costs[overflow] - 2500 * words[overflow].column {
                overflow = fit;
            }
            fit += 1;
        }
        if overflow >= 0 {
            let cost = costs[overflow] + 2500 * (col - words[overflow].column - subsequent);
            if cost < best { best = cost; idx = overflow; }
        }
        for i in fit..j + 1 {
            let cost = costs[i] + reflow_cost(col - words[i].column,subsequent,last,i == j);
            if cost < best { best = cost; idx = i; }
        }
        costs.push(best + 1000);
        prev.push(idx);
    }
    var end = words.len;
    while end > 0 {
        breaks.push(end);
        end = prev[end];
    }
}

fn reflow_hard_wrap(text: const u8[:], width: i64, out: u8[>..]&) {
    var flat: u8[>..] = [];
    let initial,subsequent,trailing = reflow_unfill(text,flat);
    var words: ReflowWord[>..] = [];
    if initial.len > 0 { words.push(ReflowWord { start:0,end:0,column:0,width:0 }); }
    reflow_words(flat,max(0,width - subsequent.len),words);
    if words.len > 0 {
        let last = words[words.len - 1];
        if last.column + last.width + initial.len <= width {
            out.append(initial);
            out.append(flat[..last.end]);
        } else {
            var breaks: i64[>..] = [];
            reflow_breaks(words,max(1,width - initial.len),max(1,width - subsequent.len),breaks);
            var first = 0;
            while breaks.len > 0 {
                let end = breaks.pop();
                if first == 0 { out.append(initial); }
                else { out.push('\n'); out.append(subsequent); }
                out.append(flat[words[first].start..words[end - 1].end]);
                first = end;
            }
        }
    }
    if trailing { out.push('\n'); }
}
