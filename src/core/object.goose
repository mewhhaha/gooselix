// Port of helix-core/src/object.rs and the syntax-backed movements from
// movement.rs, textobject.rs, match_brackets.rs and surround.rs. The parser
// looks at the nodes, see tree_sitter/motions.goose, and here is what concerns
// several syntax layers. Without a tree the selections stay as they are.
namespace hx;

import std;
import dictionary;
import core.chars;
import core.graphemes;
import core.match_brackets;
import core.selection;
import core.syntax.layer_map;
import core.syntax.node_motions;
import core.syntax.textobject_cache;
import core.surround;
import core.textobject;
import tree_sitter.motions;

// ---- nodes ---------------------------------------------------------------

fn select_node(r: Range&, node: ts::Span, forward: bool) { r = with_direction(range(node.start, node.end), forward); }

fn expand_selection(text: const u8[:], ranges: Range[:], revision: i64 = -1) {
    map_layers(text, revision, ranges);
    var jobs: Job[>..] = [];
    ask(text, ranges, tsworker::Motion.Expand, jobs);
    loop {
        var outer = false;
        for &job, i in jobs {
            if job.layer < 0 { continue; }
            let node = answers_to(job);
            if node.len > 0 && (node[0].start != job.start || node[0].end != job.end) {
                select_node(ranges[i], node[0], ranges[i].head >= ranges[i].anchor);
                job.layer = -1;
                continue;
            }
            // The root of a layer expands to the root of the one around it.
            job.layer = layer_map.layers[job.layer].parent;
            outer = outer || job.layer >= 0;
        }
        if !outer { return; }
        ask(text, tsworker::Question { motion: tsworker::Motion.Root, .. }, jobs);
    }
}

// The first answer to each job is a node. If an injection takes the place of
// its children, answer with the node and the root of that layer.
fn enter_layers(text: const u8[:], jobs: Job[:]) {
    var inner: Job[>..] = [];
    var hosts: i64[>..] = [];
    for job, i in jobs {
        if job.layer < 0 || job.past == job.first { continue; }
        let node = answers[job.first];
        let layer = layer_in_node(text, job.layer, node.start, node.end);
        if layer < 0 { continue; }
        inner.push(Job { layer: layer, start: node.start, end: node.start, .. });
        hosts.push(i);
    }
    if inner.len == 0 { return; }
    ask(text, tsworker::Question { motion: tsworker::Motion.Root, .. }, inner);
    for job, i in inner {
        let host .= jobs[hosts[i]];
        // Without a tree in the injection its host has answered.
        if job.layer == host.layer || job.layer < 0 { continue; }
        let node = answers[host.first];
        let root = answers[job.first];
        host.first = answers.len;
        answers.push(node);
        answers.push(root);
        host.past = answers.len;
    }
}

fn shrink_selection(text: const u8[:], ranges: Range[:], revision: i64 = -1) {
    map_layers(text, revision, ranges);
    var jobs: Job[>..] = [];
    ask(text, ranges, tsworker::Motion.Shrink, jobs);
    enter_layers(text, jobs);
    for job, i in jobs {
        let nodes = answers_to(job);
        if nodes.len > 0 { select_node(ranges[i], nodes[nodes.len-1], ranges[i].head >= ranges[i].anchor); }
    }
}

fn select_sibling(text: const u8[:], ranges: Range[:], forward: bool, revision: i64 = -1) {
    map_layers(text, revision, ranges);
    var jobs: Job[>..] = [];
    ask(text, ranges, if forward { tsworker::Motion.Next } else { tsworker::Motion.Previous }, jobs);
    for &job in jobs {
        // Without a sibling the search ends at the root of the document.
        if job.layer >= 0 { job.layer = if job.past > job.first { -1 } else { 0 }; }
    }
    ask(text, tsworker::Question { motion: tsworker::Motion.Root, .. }, jobs);
    for job, i in jobs {
        let node = answers_to(job);
        if node.len > 0 { select_node(ranges[i], node[0], forward); }
    }
}

// Select the named children of each node, or those of the closest node around
// it that has several.
fn select_children(text: const u8[:], ranges: Range[>..]&, primary: i64&, siblings: bool, revision: i64 = -1) {
    map_layers(text, revision, ranges);
    var jobs: Job[>..] = [];
    ask(text, ranges, if siblings { tsworker::Motion.Siblings } else { tsworker::Motion.Children }, jobs);
    loop {
        enter_layers(text, jobs);
        var outer = false;
        for &job in jobs {
            if job.layer < 0 { continue; }
            job.layer = if siblings && job.past == job.first { layer_map.layers[job.layer].parent } else { -1 };
            outer = outer || job.layer >= 0;
        }
        if !outer { break; }
        ask(text, tsworker::Question { motion: tsworker::Motion.RootChildren, .. }, jobs);
    }
    var result: Range[>..] = [];
    for job, i in jobs {
        let nodes = answers_to(job);
        if nodes.len < 2 { result.push(ranges[i]); continue; }
        for node in nodes[1..] {
            result.push(with_direction(range(node.start, node.end), ranges[i].head >= ranges[i].anchor));
        }
    }
    ranges.clear();
    ranges.append(result);
    normalize(ranges, primary);
}

fn select_all_children(text: const u8[:], ranges: Range[>..]&, primary: i64&, revision: i64 = -1) {
    select_children(text, ranges, primary, false, revision);
}

fn select_all_siblings(text: const u8[:], ranges: Range[>..]&, primary: i64&, revision: i64 = -1) {
    select_children(text, ranges, primary, true, revision);
}

fn move_parent_node_end(text: const u8[:], ranges: Range[:], forward: bool, extend: bool, revision: i64 = -1) {
    map_layers(text, revision, ranges);
    var jobs: Job[>..] = [];
    ask(text, ranges, if forward { tsworker::Motion.End } else { tsworker::Motion.Start }, jobs);
    for job, i in jobs {
        let nodes = answers_to(job);
        if nodes.len == 0 { continue; }
        let r = ranges[i];
        var head = if forward { nodes[0].end } else { nodes[0].start };
        if !forward && nodes.len > 1 && head == cursor(text, r) { head = nodes[1].start; }
        if !extend { select_node(ranges[i], ts::Span { start: head, end: next_char(text, head), .. }, r.head >= r.anchor); }
        else { ranges[i] = range(r.anchor, if head >= r.anchor { next_char(text, head) } else { head }); }
    }
}

// ---- brackets ------------------------------------------------------------

// Find the bracket that matches the one at each position, or -1. With `near`
// that can be any bracket around the position.
fn matching_brackets(text: const u8[:], positions: const i64[:], near: bool, out: i64[>..]&) {
    answers.clear();
    out.clear();
    var jobs: Job[>..] = [];
    for pos in positions {
        let known = pos >= 0 && pos < text.len && (near || is_valid_pair(char_at(text, pos)));
        jobs.push(Job { layer: if known { layer_at(text, pos, pos) } else { -1 }, start: pos, end: pos, .. });
        out.push(if known { pos } else { -1 });
    }
    ask(text, tsworker::Question { motion: if near { tsworker::Motion.NearBracket } else { tsworker::Motion.Bracket }, .. }, jobs);
    for job, i in jobs {
        let node = answers_to(job);
        if out[i] >= 0 {
            out[i] = if job.layer < 0 { find_matching_bracket_plaintext(text, job.start) }
                     else if node.len > 0 { node[0].start } else { -1 };
        }
    }
}

fn matching_bracket(text: const u8[:], pos: i64, near: bool) -> i64 {
    var found: i64[>..] = [];
    matching_brackets(text, [pos], near, found);
    found[0]
}

fn find_matching_bracket(text: const u8[:], pos: i64, revision: i64 = -1) -> i64 {
    map_layers(text, revision);
    matching_bracket(text, pos, false)
}

fn find_matching_bracket_fuzzy(text: const u8[:], pos: i64, revision: i64 = -1) -> i64 {
    map_layers(text, revision);
    matching_bracket(text, pos, true)
}

fn match_brackets(text: const u8[:], ranges: Range[:], extend: bool, revision: i64 = -1) {
    map_layers(text, revision, ranges);
    var positions: i64[>..] = [];
    var found: i64[>..] = [];
    for r in ranges { positions.push(cursor(text, r)); }
    matching_brackets(text, positions, true, found);
    for dest, i in found { if dest >= 0 { ranges[i] = put_cursor(text, ranges[i], dest, extend); } }
}

// The search for the closest pairs around a selection starts at its exclusive
// end, so repeating it expands outwards. A pair may be found again further
// back. Remember one checkpoint to detect cycles in ambiguous quotes.
struct PairSearch {
    index: i64,
    at: i64,
    remaining: i64,
    checkpoint: i64,
    checkpoint_count: i64,
    steps: i64 = 0,
    period: i64 = 1,
}

// Take the next pair. False ends the search.
fn take_pair(text: const u8[:], search: PairSearch&, r: Range, a: i64, b: i64) -> bool {
    if a <= lo(r) && b >= prev_char(text, hi(r)) {
        search.remaining -= 1;
        if search.remaining == 0 { return false; }
    }
    search.at = next_grapheme(text, b);
    search.steps += 1;
    if search.at == search.checkpoint {
        let found = search.checkpoint_count-search.remaining;
        if found == 0 { return false; }
        search.remaining = (search.remaining-1)%found+1;
    }
    if search.steps == search.period {
        search.checkpoint = search.at;
        search.checkpoint_count = search.remaining;
        search.period *= 2;
        search.steps = 0;
    }
    search.at < text.len
}

// All searches take their steps together, so that one question serves them all.
fn closest_node_pairs(text: const u8[:], ranges: const Range[:], count: i64, pairs: Range[:]) {
    var searches: PairSearch[>..] = [];
    for r, i in ranges {
        let n = max(count, 1);
        if hi(r) < text.len {
            searches.push(PairSearch { index: i, at: hi(r), remaining: n, checkpoint: hi(r), checkpoint_count: n, .. });
        }
    }
    var positions: i64[>..] = [];
    var first: i64[>..] = [];
    var second: i64[>..] = [];
    while searches.len > 0 {
        positions.clear();
        for search in searches { positions.push(search.at); }
        matching_brackets(text, positions, true, first);
        matching_brackets(text, first, false, second);
        var keep = 0;
        for i in searches.len {
            if second[i] < 0 { continue; }
            var search = searches[i];
            let a = min(first[i], second[i]);
            let b = max(first[i], second[i]);
            if take_pair(text, search, ranges[search.index], a, b) { searches[keep] = search; keep += 1; }
            else if search.remaining == 0 { pairs[search.index] = range(a, b); }
        }
        searches.pop_n(searches.len-keep);
    }
}

// Enclosing pairs from the innermost layer outwards. Two layers can have the
// same pair. The result tells whether there are fewer pairs than wanted.
fn outer_pair(text: const u8[:], given: Job, question: tsworker::Question, pair: Range&) -> bool {
    var pairs: Range[>..] = [];
    var job: Job[1] = [given];
    loop {
        for node in answers_to(job[0]) {
            let found = range(node.start, node.end);
            if contains(pairs, found) { continue; }
            pairs.push(found);
            if pairs.len == question.count { pair = found; return true; }
        }
        if job[0].layer <= 0 { return pairs.len > 0; }
        job[0].layer = layer_map.layers[job[0].layer].parent;
        ask(text, question, job);
    }
}

// The delimiters around each selection, or -1. A typed one is searched from the
// block cursor, even when it is on the delimiter itself.
fn node_pairs(text: const u8[:], ranges: const Range[:], ch: i64, count: i64, pairs: Range[>..]&) {
    pairs.resize(ranges.len, point(-1));
    if ch < 0 { closest_node_pairs(text, ranges, count, pairs); return; }
    if next_char(text, 0) == text.len { return; }
    let open, close = get_pair(ch);
    let question = tsworker::Question {
        motion: tsworker::Motion.Pairs, open: open, close: close, count: max(count, 1)
    };
    var jobs: Job[>..] = [];
    answers.clear();
    for r in ranges {
        let pos = cursor(text, r);
        let end = next_char(text, pos);
        let known = is_valid_pair(ch) && hi(r) < text.len;
        jobs.push(Job { layer: if known { layer_at(text, pos, end) } else { -1 }, start: pos, end: end, .. });
    }
    ask(text, question, jobs);
    // Only the tree knows which side a quote under the cursor belongs to.
    var quotes: i64[>..] = [];
    var positions: i64[>..] = [];
    for job, i in jobs {
        let r = ranges[i];
        if hi(r) >= text.len || outer_pair(text, job, question, pairs[i]) { continue; }
        if open == close && char_at(text, job.start) == open { quotes.push(i); positions.push(job.start); continue; }
        let a, b = find_pairs(text, r, ch, count);
        pairs[i] = range(a, b);
    }
    var found: i64[>..] = [];
    matching_brackets(text, positions, true, found);
    for other, i in found {
        if other >= 0 { pairs[quotes[i]] = range(min(positions[i], other), max(positions[i], other)); }
    }
}

fn textobject_pair_syntax(text: const u8[:], ranges: Range[:], ch: i64, around: bool, count: i64, revision: i64 = -1) {
    map_layers(text, revision, ranges);
    var pairs: Range[>..] = [];
    node_pairs(text, ranges, ch, count, pairs);
    for pair, i in pairs { ranges[i] = pair_range(text, ranges[i], pair.anchor, pair.head, around); }
}

// ---- text objects --------------------------------------------------------

fn textobject_syntax(text: const u8[:], ranges: Range[:], ch: i64, around: bool, revision: i64 = -1) {
    map_layers(text, revision, ranges);
    for &r in ranges {
        let object, found = object_at(text, cursor(text, r), ch, if around { Pick.Around } else { Pick.Inside });
        if found && object.head < text.len { r = object; }
    }
}

// Resolve the language at the new cursor for every step. Forward motions
// compare starts and backward motions compare ends, outermost on ties.
fn goto_object(text: const u8[:], ranges: Range[:], ch: i64, delta: i64, revision: i64 = -1) {
    map_layers(text, revision, ranges);
    for &r in ranges {
        for _ in abs(delta) {
            let object, found = object_at(text, cursor(text, r), ch, if delta > 0 { Pick.Next } else { Pick.Previous });
            if !found || object.head >= text.len || object == r { break; }
            r = object;
        }
    }
}

// Validate the full selection before publishing any delimiter positions.
// mr shows those delimiters while waiting for the replacement character.
// A failed first key must leave the following key free for the next command.
fn surround_positions(text: const u8[:], ranges: const Range[:], ch: i64,
                      count: i64, positions: i64[>..]&, syntax: bool, revision: i64 = -1) -> const u8[:] {
    var pairs: Range[>..] = [];
    if syntax { map_layers(text, revision, ranges); node_pairs(text, ranges, ch, count, pairs); }
    else { plain_pairs(text, ranges, ch, count, pairs); }
    var seen = dictionary<i64, bool> {};
    var result: i64[>..] = [];
    for r, i in ranges {
        if ch >= 0 {
            if next_char(text, 0) == text.len { return "Surround pair not found around all cursors"; }
            if hi(r) >= text.len { return "Cursor range exceeds text length"; }
        }
        let a = pairs[i].anchor;
        let b = pairs[i].head;
        if a < 0 || b < 0 {
            let open, close = get_pair(ch);
            let pos = cursor(text, r);
            if ch >= 0 && open == close && char_at(text, pos) == ch &&
               (!syntax || matching_bracket(text, pos, true) < 0) {
                return "Cursor on ambiguous surround pair";
            }
            return "Surround pair not found around all cursors";
        }
        if !seen.insert(a, true) || !seen.insert(b, true) {
            return "Cursors overlap for a single surround pair range";
        }
        result.push(a);
        result.push(b);
    }
    positions.append(result);
    return "";
}
