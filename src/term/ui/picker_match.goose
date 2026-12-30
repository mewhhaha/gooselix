// Filtering and tie-breaking from helix-term/src/ui/picker.rs. The editor
// retains original indices for preview and activation after reordering.
namespace pick;

import std;
import os;
import core.fuzzy;

struct Match { idx: i64, start: i64, end: i64, score: i64, length: i64 }

inline fn precedes(a: Match, b: Match) -> bool {
    return a.score > b.score || (a.score == b.score &&
           (a.length < b.length || (a.length == b.length && a.idx < b.idx)));
}

enum RankKey { Index, Length, Score }

inline fn rank_byte(item: Match, key: RankKey, shift: i64) -> i64 {
    if key == RankKey.Score { return 255-((item.score >> shift)&255); }
    if key == RankKey.Index { return (item.idx >> shift)&255; }
    return (item.length >> shift)&255;
}

fn rank_pass(src: const Match[:], dst: Match[:], key: RankKey, shift: i64) {
    var counts: i64[256] = [0;256];
    for item in src { counts[rank_byte(item,key,shift)] += 1; }
    var start = 0;
    for &count in counts {
        let next = start+count;
        count = start;
        start = next;
    }
    for item in src {
        let digit = rank_byte(item,key,shift);
        dst[counts[digit]] = item;
        counts[digit] += 1;
    }
}

fn rank(matches: Match[>..]&) {
    var scratch: Match[>..] = [];
    rank_with(matches,scratch);
}

fn rank_with(matches: Match[>..]&, scratch: Match[>..]&) {
    if matches.len < 512 {
        sort(matches) { a,b => precedes(a,b) };
        return;
    }
    // New labels arrive in source order. Narrowing a previous result
    // instead starts in score order and needs an index pass for ties.
    // Most paths only vary in the low one or two bytes of each key.
    let first = matches[0];
    var indices = 0;
    var ordered = true;
    var lengths = 0;
    var scores = 0;
    var prior = -1;
    for item in matches {
        if item.idx < 0 || item.score < 0 || item.length < 0 {
            sort(matches) { a,b => precedes(a,b) };
            return;
        }
        if item.idx < prior { ordered = false; }
        prior = item.idx;
        indices |= item.idx ^ first.idx;
        lengths |= item.length ^ first.length;
        scores |= item.score ^ first.score;
    }
    if ordered { indices = 0; }
    if (indices|lengths|scores) == 0 { return; }
    scratch.resize(matches.len,first);
    var swapped = false;
    for key in [RankKey.Index,RankKey.Length,RankKey.Score] {
        var bytes = match key { Index => indices, Length => lengths, Score => scores };
        var shift = 0;
        while bytes != 0 {
            if (bytes & 255) != 0 {
                if swapped { rank_pass(scratch,matches,key,shift); }
                else { rank_pass(matches,scratch,key,shift); }
                swapped = !swapped;
            }
            bytes >>= 8;
            shift += 8;
        }
    }
    if swapped { matches[..].move_from(scratch); }
    scratch.clear();
}

// Return the next byte and source row. When the input ends in a complete
// label rather than a newline the next byte is one beyond choices.len.
fn score_rows(matcher: fuzzy::Matcher&, choices: const u8[:], at: i64, row: i64,
              matches: Match[>..]&, deadline_ns: i64 = 0) -> i64, i64 {
    var start = at;
    var idx = row;
    while start < choices.len {
        var end = start;
        while end < choices.len && choices[end] != '\n' { end += 1; }
        let score = fuzzy::score(matcher,choices[start..end]);
        if score >= 0 {
            matches.push(Match { idx:idx,start:start,end:end,score:score,length:matcher.length });
        }
        idx += 1;
        start = end + 1;
        if deadline_ns > 0 && (idx & 63) == 0 && clock_ns() >= deadline_ns { break; }
    }
    return start,idx;
}

fn publish(choices: const u8[:], matches: const Match[:], candidates: i64[>..]&, filtered: u8[>..]&) {
    for hit in matches {
        if candidates.len > 0 { filtered.push('\n'); }
        candidates.push(hit.idx);
        filtered.append(choices[hit.start..hit.end]);
    }
}

fn filter(choices: const u8[:], query: const u8[:], candidates: i64[>..]&,
          filtered: u8[>..]&, sort: bool = true, paths: bool = false) {
    var matcher = fuzzy::Matcher {};
    fuzzy::parse(matcher,query,paths);
    var matches: Match[>..] = [];
    let _,_ = score_rows(matcher,choices,0,0,matches);
    if sort && matcher.atoms.len > 0 { rank(matches); }
    candidates.clear();
    filtered.clear();
    publish(choices,matches,candidates,filtered);
}

// A single foreground picker owns the stream. Retain the query and byte
// offsets only. Appending rows may reallocate the editor's choice bytes.
root struct RankedRows {
    query: u8[>..] = [],
    matches: Match[>..] = [],
    added: Match[>..] = [],
    next_byte: i64 = 0,
    row: i64 = 0,
    size: i64 = 0,
    rescore: i64 = -1,
    kept: i64 = 0,
    paths: bool = false,
    pending: bool = false,
    valid: bool = false,
}
var streamed = RankedRows {};
var streamed_matcher = fuzzy::Matcher {};

// Merge a sorted incoming batch from the end. The sorted prefix remains
// in place, so rows before the first change need no copying or formatting.
fn merge_rows(matches: Match[>..]&, added: const Match[:]) -> i64, i64 {
    var i = matches.len;
    var j = added.len;
    var removed = 0;
    matches.append(added);
    while j > 0 {
        if i > 0 && precedes(added[j-1],matches[i-1]) {
            removed += matches[i-1].end - matches[i-1].start + 1;
            matches[i+j-1] = matches[i-1];
            i -= 1;
        } else {
            matches[i+j-1] = added[j-1];
            j -= 1;
        }
    }
    return i,removed;
}

fn cancel_filter() {
    streamed.matches.clear();
    streamed.added.clear();
    streamed.next_byte = 0;
    streamed.row = 0;
    streamed.size = 0;
    streamed.rescore = -1;
    streamed.kept = 0;
    streamed.pending = false;
    streamed.valid = false;
}

fn filter_pending() -> bool { streamed.pending }
fn scored_rows() -> i64 { streamed.row }

// Nucleo's MultiPattern::reparse updates just the prior matches for
// appended input, except when extending a negative atom could admit
// previously rejected rows. A canceled pass requires a complete rescore.
fn can_narrow(query: const u8[:]) -> bool {
    if streamed.pending || !starts_with(query,streamed.query) { return false; }
    let atoms = streamed_matcher.atoms[..];
    return atoms.len > 0 && !atoms[atoms.len-1].invert;
}

fn narrow_rows(rows: RankedRows&, matcher: fuzzy::Matcher&, choices: const u8[:],
               deadline_ns: i64) -> bool {
    while rows.rescore < rows.matches.len {
        var hit = rows.matches[rows.rescore];
        hit.score = fuzzy::score(matcher,choices[hit.start..hit.end]);
        if hit.score >= 0 {
            rows.matches[rows.kept] = hit;
            rows.kept += 1;
        }
        rows.rescore += 1;
        if deadline_ns > 0 && (rows.rescore&63) == 0 && clock_ns() >= deadline_ns { return true; }
    }
    rows.matches.pop_n(rows.matches.len-rows.kept);
    rows.rescore = -1;
    rows.kept = 0;
    return false;
}

// Score at most one time slice of a large immutable choice snapshot.
// As in fuzzy_match_cancelable, check cancellation every 64 rows. Keep
// the last complete ranking available until its replacement is ready.
fn filter_step(choices: const u8[:], query: const u8[:], candidates: i64[>..]&,
               filtered: u8[>..]&, reset: bool, paths: bool, deadline_ns: i64) -> bool {
    let rows .= streamed;
    let restart = reset || !rows.valid || rows.paths != paths || choices.len < rows.size ||
                  (rows.next_byte > rows.size && choices.len > rows.size && choices[rows.size] != '\n');
    if restart || rows.query != query {
        if !restart && can_narrow(query) { rows.rescore = 0; }
        else { cancel_filter(); }
        rows.query.clear();
        rows.query.append(query);
        rows.paths = paths;
        rows.valid = true;
        fuzzy::parse(streamed_matcher,query,paths);
        candidates.clear();
        filtered.clear();
    }
    rows.size = choices.len;
    if rows.rescore >= 0 && narrow_rows(rows,streamed_matcher,choices,deadline_ns) {
        rows.pending = true;
        return true;
    }
    let first = candidates.len == 0;
    if first {
        let at,row = score_rows(streamed_matcher,choices,rows.next_byte,rows.row,rows.matches,deadline_ns);
        rows.next_byte = at;
        rows.row = row;
    } else {
        let at,row = score_rows(streamed_matcher,choices,rows.next_byte,rows.row,rows.added,deadline_ns);
        rows.next_byte = at;
        rows.row = row;
    }
    rows.pending = rows.next_byte < choices.len;
    if rows.pending { return true; }
    if first {
        if streamed_matcher.atoms.len > 0 { rank_with(rows.matches,rows.added); }
        publish(choices,rows.matches,candidates,filtered);
        return false;
    }
    if rows.added.len == 0 { return false; }
    var prefix = rows.matches.len;
    if streamed_matcher.atoms.len > 0 {
        rank(rows.added);
        let kept,removed = merge_rows(rows.matches,rows.added);
        prefix = kept;
        if prefix == 0 { filtered.clear(); }
        else { filtered.pop_n(removed); }
        candidates.pop_n(candidates.len - prefix);
    } else { rows.matches.append(rows.added); }
    publish(choices,rows.matches[prefix..],candidates,filtered);
    rows.added.clear();
    return false;
}

// Call with reset for a new source, and without reset for complete rows
// appended to the same source. A changed query invalidates prior scores.
fn filter_changes(choices: const u8[:], query: const u8[:], candidates: i64[>..]&,
                  filtered: u8[>..]&, reset: bool, paths: bool = true) {
    let _ = filter_step(choices,query,candidates,filtered,reset,paths,0);
}
