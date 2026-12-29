// Port of helix-core/src/auto_pairs.rs. Hooks describe one cursor's edit in
// the old document and return its post-edit range before other cursors'
// offsets. This lets a transaction apply independent pairs atomically.
namespace hx;

import std;
import core.chars;
import core.graphemes;
import core.selection;

struct Pair { open: i64, close: i64 }

const DEFAULT_PAIRS: Pair[6] = [
    Pair { open: '(', close: ')' }, Pair { open: '{', close: '}' },
    Pair { open: '[', close: ']' }, Pair { open: '\'', close: '\'' },
    Pair { open: '"', close: '"' }, Pair { open: 96, close: 96 },
];

fn auto_pair_for(ch: i64, pairs: const Pair[:]) -> Pair, bool {
    // The last definition wins for duplicate keys, as in AutoPairs::new.
    for i in pairs.len {
        let pair = pairs[pairs.len - 1 - i];
        if ch == pair.open || ch == pair.close { return pair, true; }
    }
    return Pair { open: -1, close: -1 }, false;
}

fn between_auto_pair(text: const u8[:], pos: i64, pairs: const Pair[:]) -> bool {
    let a = char_before(text, pos);
    let b = char_at(text, pos);
    let pair, ok = auto_pair_for(a, pairs);
    return ok && pair.open == a && pair.close == b;
}

fn should_close(text: const u8[:], pos: i64, pair: Pair) -> bool {
    let next = char_at(text, pos);
    if char_is_alphabetic(next) || char_is_numeric(next) { return false; }
    if pair.open != pair.close { return true; }
    let prev = char_before(text, pos);
    return !char_is_alphabetic(prev) && !char_is_numeric(prev);
}

// An existing closer is skipped one grapheme at a time. This also handles a
// following CRLF or combining sequence, whose byte length may differ.
fn skip_auto_pair(text: const u8[:], r: Range) -> Range {
    let a = if is_single_grapheme(text, r) { next_grapheme(text, r.anchor) } else { r.anchor };
    return range(a, next_grapheme(text, r.head));
}

fn inserted_auto_pair(text: const u8[:], r: Range, left_len: i64, total: i64) -> Range {
    let p = cursor(text, r);
    if r.anchor == r.head { return point(p + left_len); }
    let backward = r.head < r.anchor;
    if is_single_grapheme(text, r) {
        return with_direction(range(p + left_len, p + total), !backward);
    }
    if backward { return range(r.anchor + total, p + left_len); }
    return range(r.anchor, p + total);
}

// On success, insert out at cursor(text, r) and use the returned range.
// An empty insertion is a handled skip. A false result leaves out untouched
// and asks the caller to perform the normal single-character insertion.
fn auto_pair_insert(text: const u8[:], r: Range, ch: i64, out: u8[>..]&,
                    pairs: const Pair[:]) -> Range, bool {
    let p = cursor(text, r);
    let candidate, found = auto_pair_for(ch, pairs);
    var pair = candidate;
    if !found {
        if !char_is_space(ch) || !between_auto_pair(text, p, pairs) { return r, false; }
        pair = Pair { open: ch, close: ch };
    }
    if ch == pair.close && char_at(text, p) == pair.close {
        return skip_auto_pair(text, r), true;
    }
    if ch != pair.open || !should_close(text, p, pair) { return r, false; }
    let start = out.len;
    push_utf8(out, pair.open);
    let left_len = out.len - start;
    push_utf8(out, pair.close);
    return inserted_auto_pair(text, r, left_len, out.len - start), true;
}

fn auto_pair_insert(text: const u8[:], r: Range, ch: i64, out: u8[>..]&) -> Range, bool {
    return auto_pair_insert(text, r, ch, out, DEFAULT_PAIRS);
}

fn handle_pair_delete(text: const u8[:], r: Range) -> Range, Range, bool {
    let p = cursor(text, r);
    let start = prev_grapheme(text, p);
    let end = next_grapheme(text, p);
    let removed = end - start;
    let single = is_single_grapheme(text, r);
    let next_head = max(0, next_grapheme(text, r.head) - removed);
    var next_anchor = r.anchor;
    if single {
        if r.head >= r.anchor { next_anchor = start; }
        else { next_anchor = next_grapheme(text, end) - removed; }
    } else if r.head < r.anchor { next_anchor = max(0, r.anchor - removed); }
    return range(start, end), range(next_anchor, next_head), true;
}

fn auto_pair_delete(text: const u8[:], r: Range, pairs: const Pair[:]) -> Range, Range, bool {
    let p = cursor(text, r);
    if p == 0 || p >= text.len { return point(p), r, false; }
    if between_auto_pair(text, p, pairs) { return handle_pair_delete(text, r); }
    if char_is_space(char_before(text, p)) && char_is_space(char_at(text, p)) {
        let before = prev_grapheme(text, p);
        let after = next_grapheme(text, p);
        if before > 0 && after < text.len {
            let outer = char_at(text, prev_grapheme(text, before));
            let pair, ok = auto_pair_for(outer, pairs);
            if ok && pair.open == outer && pair.close == char_at(text, after) {
                return handle_pair_delete(text, r);
            }
        }
    }
    return point(p), r, false;
}

fn auto_pair_delete(text: const u8[:], r: Range) -> Range, Range, bool {
    return auto_pair_delete(text, r, DEFAULT_PAIRS);
}
