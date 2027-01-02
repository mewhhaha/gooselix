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

// A stable radix pass counts each digit, turns the histogram into
// destination offsets, then scatters rows in their original order.
enum RankPhase { Inspect, Count, Fill, Copy }

struct RankState {
    phase: RankPhase = RankPhase.Inspect,
    at: i64 = 0,
    digit: i64 = -1,
    counts: i64[256] = [0;256],
    changes: i64[3] = [0;3],
    ordered: bool = true,
    prior: i64 = -1,
    swapped: bool = false,
}

fn rank_counts(src: const Match[:], key: RankKey, shift: i64, counts: i64[:]) {
    for item in src { counts[rank_byte(item, key, shift)] += 1; }
}

fn rank_starts(counts: i64[:]) {
    var start = 0;
    for &count in counts {
        let next = start+count;
        count = start;
        start = next;
    }
}

fn rank_fill(src: const Match[:], dst: Match[:], key: RankKey, shift: i64, counts: i64[:]) {
    for item in src {
        let digit = rank_byte(item, key, shift);
        dst[counts[digit]] = item;
        counts[digit] += 1;
    }
}

// Most path sets only vary in the low one or two bytes of each key.
// The least significant field (source index) needs no pass when rows
// were scored directly from the walk rather than a previous ranking.
fn next_digit(state: RankState&) {
    state.digit += 1;
    while state.digit < 24 && ((state.changes[state.digit/8] >> (state.digit%8*8))&255) == 0 {
        state.digit += 1;
    }
    state.phase = if state.digit < 24 { RankPhase.Count } else { RankPhase.Copy };
    state.counts = [0;256];
}

const RANK_SLICE = 8192;

// Each round touches at most RANK_SLICE rows, including allocation
// and copying after an odd number of passes. A pending sort owns both
// buffers until the next round or cancellation.
fn rank_step(matches: Match[>..]&, scratch: Match[>..]&, state: RankState&, deadline_ns: i64) -> bool {
    if matches.len < 512 {
        sort(matches) { a, b => precedes(a, b) };
        return false;
    }
    let size = matches.len;
    while true {
        let a = state.at;
        let b = if deadline_ns > 0 { min(a+RANK_SLICE, size) } else { size };
        if state.phase == RankPhase.Inspect {
            let first = matches[0];
            for item in matches[a..b] {
                if item.idx < 0 || item.score < 0 || item.length < 0 {
                    sort(matches) { x, y => precedes(x, y) };
                    return false;
                }
                if item.idx < state.prior { state.ordered = false; }
                state.prior = item.idx;
                state.changes[0] |= item.idx ^ first.idx;
                state.changes[1] |= item.length ^ first.length;
                state.changes[2] |= item.score ^ first.score;
            }
            if b == size {
                if state.ordered { state.changes[0] = 0; }
                next_digit(state);
            }
        } else if state.phase == RankPhase.Copy {
            matches[a..b].move_from(scratch[a..b]);
            if b == size { scratch.clear(); return false; }
        } else {
            let key = if state.digit < 8 { RankKey.Index }
                      else if state.digit < 16 { RankKey.Length } else { RankKey.Score };
            let shift = state.digit%8*8;
            if state.phase == RankPhase.Count {
                if scratch.len < b { scratch.resize(b, matches[0]); }
                if state.swapped { rank_counts(scratch[a..b], key, shift, state.counts[..]); }
                else { rank_counts(matches[a..b], key, shift, state.counts[..]); }
                if b == size {
                    rank_starts(state.counts[..]);
                    state.phase = RankPhase.Fill;
                }
            } else {
                if state.swapped { rank_fill(scratch[a..b], matches[..], key, shift, state.counts[..]); }
                else { rank_fill(matches[a..b], scratch[..], key, shift, state.counts[..]); }
                if b == size {
                    state.swapped = !state.swapped;
                    next_digit(state);
                }
            }
        }
        if state.phase == RankPhase.Copy && !state.swapped { scratch.clear(); return false; }
        state.at = if b == size { 0 } else { b };
        if deadline_ns > 0 && clock_ns() >= deadline_ns { return true; }
    }
}

fn rank(matches: Match[>..]&) {
    var scratch: Match[>..] = [];
    var state = RankState {};
    let _ = rank_step(matches, scratch, state, 0);
}

// Return the next byte and source row. When the input ends in a complete
// label rather than a newline the next byte is one beyond choices.len.
fn score_rows(matcher: fuzzy::Matcher&, choices: const u8[:], at: i64, row: i64,
              matches: Match[>..]&, deadline_ns: i64 = 0) -> i64, i64 {
    var start = at;
    var idx = row;
    while start < choices.len {
        let end, possible = fuzzy::next_row(matcher, choices, start);
        let score = if possible { fuzzy::score(matcher, choices[start..end], false, true) } else { -1 };
        if score >= 0 {
            matches.push(Match { idx:idx, start:start, end:end, score:score, length:matcher.length });
        }
        idx += 1;
        start = end + 1;
        if deadline_ns > 0 && (idx & 63) == 0 && clock_ns() >= deadline_ns { break; }
    }
    return start, idx;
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
    fuzzy::parse(matcher, query, paths);
    var matches: Match[>..] = [];
    let _, _ = score_rows(matcher, choices, 0, 0, matches);
    if sort && matcher.atoms.len > 0 { rank(matches); }
    candidates.clear();
    filtered.clear();
    publish(choices, matches, candidates, filtered);
}

// The foreground picker owns the stream. Keep row numbers and byte
// offsets so no editor reference survives a query change or append.
root struct RankedRows {
    query: u8[>..] = [],
    matches: Match[>..] = [],
    added: Match[>..] = [],
    scratch: Match[>..] = [],
    merge: MergeState = MergeState {},
    next_byte: i64 = 0,
    row: i64 = 0,
    size: i64 = 0,
    ranker: RankState = RankState {},
    publishing: bool = false,
    rescore: i64 = -1,
    kept: i64 = 0,
    paths: bool = false,
    pending: bool = false,
    valid: bool = false,
}
var streamed = RankedRows {};
var streamed_matcher = fuzzy::Matcher {};

// Merge a sorted incoming batch from the end. Nothing in the visible
// buffers changes until the merged order is known. The sorted prefix
// remains in place and needs no reformatting.
struct MergeState {
    old: i64 = -1,
    incoming: i64 = 0,
    removed: i64 = 0,
    total: i64 = 0,
}

fn merge_rows(matches: Match[>..]&, added: const Match[:], state: MergeState&, deadline_ns: i64) -> bool {
    if state.old < 0 {
        state.old = matches.len;
        state.incoming = added.len;
        state.total = matches.len+added.len;
    }
    while matches.len < state.total {
        let n = if deadline_ns > 0 { min(state.total, matches.len+RANK_SLICE) } else { state.total };
        matches.resize(n, added[0]);
        if deadline_ns > 0 && clock_ns() >= deadline_ns { return true; }
    }
    while state.incoming > 0 {
        let next = added[state.incoming-1];
        let pos = state.old+state.incoming-1;
        if state.old > 0 && precedes(next, matches[state.old-1]) {
            let item = matches[state.old-1];
            state.removed += item.end-item.start+1;
            matches[pos] = item;
            state.old -= 1;
        } else {
            matches[pos] = next;
            state.incoming -= 1;
        }
        if deadline_ns > 0 && pos%RANK_SLICE == 0 && clock_ns() >= deadline_ns { return true; }
    }
    return false;
}

fn cancel_filter() {
    streamed.matches.clear();
    streamed.added.clear();
    streamed.scratch.clear();
    streamed.merge = MergeState {};
    streamed.next_byte = 0;
    streamed.row = 0;
    streamed.size = 0;
    streamed.ranker = RankState {};
    streamed.publishing = false;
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
    if streamed.pending || !starts_with(query, streamed.query) { return false; }
    let atoms = streamed_matcher.atoms[..];
    return atoms.len > 0 && !atoms[atoms.len-1].invert;
}

fn narrow_rows(rows: RankedRows&, matcher: fuzzy::Matcher&, choices: const u8[:],
               deadline_ns: i64) -> bool {
    while rows.rescore < rows.matches.len {
        var hit = rows.matches[rows.rescore];
        hit.score = fuzzy::score(matcher, choices[hit.start..hit.end], false, true);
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

// A sorted prefix has its final ranks. Expose at least the selected
// row before yielding so the picker can preview or accept it.
fn publish_step(rows: RankedRows&, choices: const u8[:], candidates: i64[>..]&,
                filtered: u8[>..]&, deadline_ns: i64, selected: i64) -> bool {
    while candidates.len < rows.matches.len {
        let end = if deadline_ns > 0 { min(rows.matches.len, candidates.len+2048) } else { rows.matches.len };
        publish(choices, rows.matches[candidates.len..end], candidates, filtered);
        if deadline_ns > 0 && end > selected && end < rows.matches.len && clock_ns() >= deadline_ns {
            rows.publishing = true;
            rows.pending = true;
            return true;
        }
    }
    rows.publishing = false;
    rows.pending = false;
    return false;
}

// Score at most one time slice of a large immutable choice snapshot.
// As in fuzzy_match_cancelable, check cancellation every 64 rows. Keep
// existing rows visible while a batch of new labels is being scored.
fn filter_step(choices: const u8[:], query: const u8[:], candidates: i64[>..]&,
               filtered: u8[>..]&, reset: bool, paths: bool, deadline_ns: i64,
               selected: i64 = 0) -> bool {
    let rows .= streamed;
    let restart = reset || !rows.valid || rows.paths != paths || choices.len < rows.size ||
                  (rows.pending && rows.size != choices.len) ||
                  (rows.next_byte > rows.size && choices.len > rows.size && choices[rows.size] != '\n');
    if restart || rows.query != query {
        if !restart && can_narrow(query) { rows.rescore = 0; }
        else { cancel_filter(); }
        rows.query.clear();
        rows.query.append(query);
        rows.paths = paths;
        rows.valid = true;
        fuzzy::parse(streamed_matcher, query, paths);
        candidates.clear();
        filtered.clear();
    }
    rows.size = choices.len;
    if rows.publishing {
        return publish_step(rows, choices, candidates, filtered, deadline_ns, selected);
    }
    if rows.rescore >= 0 && narrow_rows(rows, streamed_matcher, choices, deadline_ns) {
        rows.pending = true;
        return true;
    }
    let first = candidates.len == 0;
    if first {
        let at, row = score_rows(streamed_matcher, choices, rows.next_byte, rows.row, rows.matches, deadline_ns);
        rows.next_byte = at;
        rows.row = row;
    } else {
        let at, row = score_rows(streamed_matcher, choices, rows.next_byte, rows.row, rows.added, deadline_ns);
        rows.next_byte = at;
        rows.row = row;
    }
    rows.pending = rows.next_byte < choices.len;
    if rows.pending { return true; }
    if first {
        let until = if rows.matches.len > RANK_SLICE { deadline_ns } else { 0 };
        if streamed_matcher.atoms.len > 0 && rank_step(rows.matches, rows.added, rows.ranker, until) {
            rows.pending = true;
            return true;
        }
        rows.ranker = RankState {};
        return publish_step(rows, choices, candidates, filtered, until, selected);
    }
    if rows.added.len == 0 { return false; }
    let until = if rows.matches.len+rows.added.len > RANK_SLICE { deadline_ns } else { 0 };
    if streamed_matcher.atoms.len > 0 {
        if rows.merge.old < 0 && rank_step(rows.added, rows.scratch, rows.ranker, until) {
            rows.pending = true;
            return true;
        }
        if merge_rows(rows.matches, rows.added, rows.merge, until) {
            rows.pending = true;
            return true;
        }
        if rows.merge.old == 0 { filtered.clear(); }
        else { filtered.pop_n(rows.merge.removed); }
        candidates.pop_n(candidates.len-rows.merge.old);
        rows.ranker = RankState {};
        rows.merge = MergeState {};
    } else { rows.matches.append(rows.added); }
    rows.added.clear();
    return publish_step(rows, choices, candidates, filtered, until, selected);
}

// Call with reset for a new source, and without reset for complete rows
// appended to the same source. A changed query invalidates prior scores.
fn filter_changes(choices: const u8[:], query: const u8[:], candidates: i64[>..]&,
                  filtered: u8[>..]&, reset: bool, paths: bool = true) {
    let _ = filter_step(choices, query, candidates, filtered, reset, paths, 0);
}
