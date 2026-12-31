// Resolve inline events before rendering any text. As in pulldown-cmark,
// code spans, links and tags are opaque to outer emphasis delimiters.
namespace tui;
import std;
import core.chars;
import view.graphics;
import term.ui.markdown_links;

enum InlineEvent { Escape, Break, Code, Tag, Auto, Link, Image, Delimiter }

struct InlineToken {
    first: i64,
    past: i64,
    event: InlineEvent,
    value: i64 = 0,
    // Prefix and suffix left for literal text after closing earlier runs
    // and opening later ones. A run can do both, as in *a**b*.
    left: i64 = 0,
    right: i64 = 0,
    ends: i64 = 0,
    starts: i64 = -1,
}

struct EmphasisPair { inner: i64, modifier: i64 }
struct PendingDelimiter { token: i64, count: i64, both: bool }

fn md_punctuation(ch: i64) -> bool {
    hx::char_is_punctuation(ch) || (ch >= 128 && hx::char_category_id(ch) == 22)
}

fn delimiter_flanks(text: const u8[:], at: i64, past: i64) -> bool,bool {
    let c = text[at];
    let prev = hx::char_before(text,at);
    let next = hx::char_at(text,past);
    let before = prev < 0 || hx::char_is_space(prev);
    let after = next < 0 || hx::char_is_space(next);
    let double = c == '~' && past-at == 2;
    let open = !after && (before || md_punctuation(prev) || double ||
                          (c == '*' && !md_punctuation(next)));
    let close = !before && (after || md_punctuation(next) ||
                            ((c == '*' || double) && !md_punctuation(prev)));
    return open,close;
}

// The same nine search floors as pulldown-cmark's InlineStack. Tildes
// share one floor, while emphasis runs account for the rule of three.
fn resolve_emphasis(text: const u8[:], from: i64, tokens: InlineToken[>..]&, pairs: EmphasisPair[>..]&) {
    var stack: PendingDelimiter[>..] = [];
    var floor: i64[9] = [0;9];
    for i in from..tokens.len {
        let cur = tokens[i];
        if cur.event != InlineEvent.Delimiter { continue; }
        let open,close = delimiter_flanks(text,cur.first,cur.past);
        let c = text[cur.first];
        let run = cur.past-cur.first;
        var count = run;
        if close {
            let bound = if c == '_' { 6+run%3 } else if c == '~' { 5 } else { 2+run%3 };
            let closer = if c == '_' { 0 } else if c == '~' { 5 } else { 1 };
            while count > 0 {
                let lower = if open { floor[bound] } else { min(floor[bound],floor[closer]) };
                var j = stack.len;
                var match_index = -1;
                while j > lower {
                    j -= 1;
                    let old = stack[j];
                    let token = tokens[old.token];
                    let length = token.past-token.first;
                    if text[token.first] != c || (c == '~' && run != length) { continue; }
                    if (open || old.both) && run%3 != 0 && (run+length)%3 == 0 { continue; }
                    match_index = j;
                    break;
                }
                if match_index < 0 {
                    if open || c != '_' { floor[bound] = stack.len; }
                    if !open { floor[closer] = stack.len; }
                    break;
                }
                var matched = stack[match_index];
                stack.pop_n(stack.len-match_index);
                for &limit in floor { if limit > match_index { limit = match_index; } }
                let n = min(count,matched.count);
                let before = tokens[matched.token].starts;
                let modifier = if c == '~' { CROSSED_OUT } else if n == 1 { ITALIC } else { BOLD };
                tokens[matched.token].starts = pairs.len;
                pairs.push(EmphasisPair { inner: before, modifier: modifier });
                tokens[matched.token].right += n;
                tokens[i].left += n;
                tokens[i].ends += 1;
                count -= n;
                matched.count -= n;
                if matched.count > 0 { stack.push(matched); }
            }
        }
        if open && count > 0 { stack.push(PendingDelimiter { token: i, count: count, both: close }); }
    }
}

fn inline_tokens(text: const u8[:], refs: const MarkdownReference[:], labels: const u8[:],
                 tokens: InlineToken[>..]&, pairs: EmphasisPair[>..]&) {
    let first_token = tokens.len;
    var p = 0;
    let links = refs.len > 0 || find(text,"](") >= 0;
    var missing_tags = 0;
    // Unmatched backtick runs of the same length need only one search.
    var misses: i64[..64] = [];
    while p < text.len {
        let c = text[p];
        if c == '\\' && p+1 < text.len && text[p+1] < 128 && hx::char_is_punctuation(text[p+1]) {
            tokens.push(InlineToken { first: p, past: p+2, event: InlineEvent.Escape, .. });
            p += 2;
            continue;
        }
        if c == '\n' || (c == '\\' && p+1 < text.len && text[p+1] == '\n') {
            var first = p;
            if c == '\n' {
                let floor = if tokens.len > first_token { tokens[tokens.len-1].past } else { 0 };
                while first > floor && is_space(text[first-1]) { first -= 1; }
            } else { p += 1; }
            p += 1;
            while p < text.len && (text[p] == ' ' || text[p] == '\t') { p += 1; }
            tokens.push(InlineToken { first: first, past: p, event: InlineEvent.Break, .. });
            continue;
        }
        if c == 96 || c == '*' || c == '~' || c == '_' {
            let at = p;
            while p < text.len && text[p] == c { p += 1; }
            let run = p-at;
            if c == 96 {
                if contains(misses,run) { continue; }
                let closing = md_code_end(text,p,run);
                if closing < 0 { if misses.len < misses.cap { misses.push(run); } }
                else {
                    p = closing;
                    tokens.push(InlineToken { first: at, past: p, event: InlineEvent.Code, value: run, .. });
                }
            } else if c != '~' || run <= 2 {
                tokens.push(InlineToken { first: at, past: p, event: InlineEvent.Delimiter, .. });
            }
            continue;
        }
        if links && (c == '[' || (c == '!' && p+1 < text.len && text[p+1] == '[')) {
            let start = if c == '[' { p } else { p+1 };
            let close,end = markdown_link(text,start,refs,labels,c == '!');
            if close > p {
                let kind = if c == '!' { InlineEvent.Image } else { InlineEvent.Link };
                tokens.push(InlineToken { first: p, past: end, event: kind, value: close, .. });
                p = end;
                continue;
            }
        }
        if c == '<' && (missing_tags & 1) == 0 {
            let n,auto = md_angle(text[p..],missing_tags);
            if n < 0 { missing_tags |= -n; }
            if n > 0 {
                let kind = if auto { InlineEvent.Auto } else { InlineEvent.Tag };
                tokens.push(InlineToken { first: p, past: p+n, event: kind, .. });
                p += n;
                continue;
            }
        }
        p += 1;
    }
    resolve_emphasis(text,first_token,tokens,pairs);
}
