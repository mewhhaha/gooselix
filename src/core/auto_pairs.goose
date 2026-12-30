// Port of helix-core/src/auto_pairs.rs. Hooks describe one cursor's edit in
// the old document and return its post-edit range before other cursors'
// offsets. This lets a transaction apply independent pairs atomically.
namespace hx;

import std;
import core.syntax.layer_range;
import core.chars;
import core.graphemes;
import core.selection;
import core.syntax;
import core.syntax.languages;
import core.syntax.layers;
import core.syntax.transport;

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

// Newline checks the opener. Whitespace insertion and deletion look
// up the closer, which can resolve to a different custom pair.
fn between_auto_pair(text: const u8[:], pos: i64, pairs: const Pair[:],
                     by_closer: bool = false) -> bool {
    let a = char_before(text, pos);
    let b = char_at(text, pos);
    let pair, ok = auto_pair_for(if by_closer { b } else { a }, pairs);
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
fn skip_auto_pair(text: const u8[:], r: Range, aligned: bool) -> Range {
    let a = if is_single_grapheme(text,r,aligned) { next_grapheme(text,r.anchor,aligned) } else { r.anchor };
    return range(a, next_grapheme(text,r.head,aligned));
}

fn inserted_auto_pair(text: const u8[:], r: Range, left_len: i64, total: i64,
                      p: i64, aligned: bool) -> Range {
    if r.anchor == r.head { return point(p + left_len); }
    let backward = r.head < r.anchor;
    if is_single_grapheme(text,r,aligned) {
        return with_direction(range(p + left_len, p + total), !backward);
    }
    if backward { return range(r.anchor + total, p + left_len); }
    return range(r.anchor, p + total);
}

// On success, insert out at cursor(text, r) and use the returned range.
// An empty insertion is a handled skip. A false result leaves out untouched
// and asks the caller to perform the normal single-character insertion.
// Pass the normalized cursor byte when the caller has already computed it.
fn auto_pair_insert(text: const u8[:], r: Range, ch: i64, out: u8[>..]&,
                    pairs: const Pair[:], at: i64 = -1) -> Range, bool {
    let aligned = at >= 0;
    let p = if aligned { at } else { cursor(text,r) };
    let candidate, found = auto_pair_for(ch, pairs);
    var pair = candidate;
    if !found {
        if !char_is_space(ch) || !between_auto_pair(text, p, pairs, true) { return r, false; }
        pair = Pair { open: ch, close: ch };
    }
    if ch == pair.close && char_at(text, p) == pair.close {
        return skip_auto_pair(text,r,aligned), true;
    }
    if ch != pair.open || !should_close(text, p, pair) { return r, false; }
    let start = out.len;
    push_utf8(out, pair.open);
    let left_len = out.len - start;
    push_utf8(out, pair.close);
    return inserted_auto_pair(text,r,left_len,out.len-start,p,aligned), true;
}

fn auto_pair_insert(text: const u8[:], r: Range, ch: i64, out: u8[>..]&) -> Range, bool {
    return auto_pair_insert(text, r, ch, out, DEFAULT_PAIRS);
}

fn handle_pair_delete(text: const u8[:], r: Range, p: i64, aligned: bool) -> Range, Range, bool {
    let start = prev_grapheme(text,p,aligned);
    let end = next_grapheme(text,p,aligned);
    let removed = end - start;
    let single = is_single_grapheme(text,r,aligned);
    let next_head = max(0, next_grapheme(text,r.head,aligned) - removed);
    var next_anchor = r.anchor;
    if single {
        // Helix subtracts the number of scalars on the *opposite* side
        // of the cursor. A combining mark can make the two widths differ.
        var left = 0;
        var right = 0;
        var q = start;
        while q < p { q = next_char(text,q); left += 1; }
        while q < end { q = next_char(text,q); right += 1; }
        var delta = if r.head >= r.anchor { left-right } else { right };
        next_anchor = start;
        while delta < 0 && next_anchor > 0 { next_anchor = prev_char(text,next_anchor); delta += 1; }
        q = end;
        while delta > 0 && q < text.len { q = next_char(text,q); delta -= 1; }
        next_anchor += q-end;
    } else if r.head < r.anchor { next_anchor = max(0, r.anchor - removed); }
    return range(start, end), range(next_anchor, next_head), true;
}

fn auto_pair_delete(text: const u8[:], r: Range, pairs: const Pair[:], at: i64 = -1) -> Range, Range, bool {
    let aligned = at >= 0;
    let p = if aligned { at } else { cursor(text,r) };
    if p == 0 || p >= text.len { return point(p), r, false; }
    if between_auto_pair(text, p, pairs, true) { return handle_pair_delete(text,r,p,aligned); }
    if char_is_space(char_before(text, p)) && char_is_space(char_at(text, p)) {
        let before = prev_grapheme(text,p,aligned);
        let after = next_grapheme(text,p,aligned);
        if before > 0 && after < text.len {
            let outer = char_at(text, prev_grapheme(text,before,true));
            let pair, ok = auto_pair_for(outer, pairs);
            if ok && pair.open == outer && pair.close == char_at(text, after) {
                return handle_pair_delete(text,r,p,aligned);
            }
        }
    }
    return point(p), r, false;
}

fn auto_pair_delete(text: const u8[:], r: Range) -> Range, Range, bool {
    return auto_pair_delete(text, r, DEFAULT_PAIRS);
}

// Editor::insert_char sees every key. Only ask the native grammar for a
// language when the key could be a delimiter or a space between two.
var pair_generation = -1;
var pair_keys: i64[>..] = [];

fn pair_key(ch: i64, configured: const u8[:]) -> bool {
    if ch < 0 { return false; }
    if pair_generation != syntax::generation {
        pair_keys.clear();
        for p in DEFAULT_PAIRS {
            pair_keys.push(p.open);
            pair_keys.push(p.close);
        }
        for i in syntax::language_count() {
            let keys = syntax::language(i).pairs;
            if keys == "inherit" || keys == "default" { continue; }
            var p = 0;
            while p < keys.len {
                let key,next = decode_char(keys,p);
                if !contains(pair_keys,key) { pair_keys.push(key); }
                p = next;
            }
        }
        pair_generation = syntax::generation;
    }
    if contains(pair_keys,ch) { return true; }
    if configured != "default" {
        var p = 0;
        while p < configured.len {
            let key,next = decode_char(configured,p);
            if ch == key { return true; }
            p = next;
        }
    }
    return false;
}

// A space or a deletion away from either side of a possible pair never
// needs a syntax query. Also check the second pair around two spaces for
// Backspace. Each key lookup considers the union of every language's
// configured delimiters, including custom whitespace delimiters.
fn possible_pair(text: const u8[:], pos: i64, ch: i64, configured: const u8[:]) -> bool {
    if pos == 0 || pos >= text.len { return false; }
    let prev = char_before(text,pos);
    let next = char_at(text,pos);
    if pair_key(prev,configured) && pair_key(next,configured) { return true; }
    if ch != -1 || !char_is_space(prev) || !char_is_space(next) { return false; }
    let before = prev_grapheme(text,pos);
    let after = next_grapheme(text,pos);
    return before > 0 && after < text.len &&
           pair_key(char_at(text,prev_grapheme(text,before)),configured) &&
           pair_key(char_at(text,after),configured);
}

// helix-view/src/document.rs::auto_pairs chooses one pair map for all
// cursors using the primary selection. An injection may override the root
// even when it lacks its own parser (e.g. comments and format strings).
fn pair_language(text: const u8[:], primary: Range, document: i64, revision: i64 = -1,
                 ch: i64 = -1, configured: const u8[:] = "default", multiple: bool = true) -> i64 {
    if ch == -2 || document < 0 || text.len == 0 || hi(primary) >= text.len { return document; }
    if !pair_key(ch,configured) {
        if ch != -1 && !char_is_space(ch) { return document; }
        if !multiple && !possible_pair(text,cursor(text,primary),ch,configured) { return document; }
    }
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    let first = lo(primary);
    // Any layer containing both ends necessarily contains this first byte.
    // Combined layers return all their disjoint ranges for this query.
    if !ts::layers(syntax::language_name(document),text,first,first+1,revision,layers,spans,true) {
        return document;
    }
    let selected = layer_for_range(layers,spans,first,hi(primary));
    if selected <= 0 { return document; }
    return syntax::language_id(layers[selected].language);
}
