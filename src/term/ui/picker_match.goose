// Filtering and tie-breaking from helix-term/src/ui/picker.rs. The editor
// retains original indices for preview and activation after reordering.
namespace pick;

import std;
import core.fuzzy;

struct Match { idx: i64, start: i64, end: i64, score: i64, length: i64 }

inline fn precedes(a: Match, b: Match) -> bool {
    return a.score > b.score || (a.score == b.score &&
           (a.length < b.length || (a.length == b.length && a.idx < b.idx)));
}

fn rank(matches: Match[>..]&) {
    sort(matches) { a,b => precedes(a,b) };
}

// Return the next byte and source row. When the input ends in a complete
// label rather than a newline the next byte is one beyond choices.len.
fn score_rows(matcher: fuzzy::Matcher&, choices: const u8[:], at: i64, row: i64,
              matches: Match[>..]&) -> i64, i64 {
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
    paths: bool = false,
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

// Call with reset for a new source, and without reset for complete rows
// appended to the same source. A changed query invalidates prior scores.
fn filter_changes(choices: const u8[:], query: const u8[:], candidates: i64[>..]&,
                  filtered: u8[>..]&, reset: bool, paths: bool = true) {
    let rows .= streamed;
    if reset || rows.query != query || rows.paths != paths || choices.len < rows.size ||
       (rows.next_byte > rows.size && choices.len > rows.size && choices[rows.size] != '\n') {
        rows.query.clear();
        rows.query.append(query);
        rows.matches.clear();
        rows.next_byte = 0;
        rows.row = 0;
        rows.paths = paths;
        fuzzy::parse(streamed_matcher,query,paths);
        candidates.clear();
        filtered.clear();
    }
    rows.size = choices.len;
    rows.added.clear();
    let at,row = score_rows(streamed_matcher,choices,rows.next_byte,rows.row,rows.added);
    rows.next_byte = at;
    rows.row = row;
    if rows.added.len == 0 { return; }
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
}
