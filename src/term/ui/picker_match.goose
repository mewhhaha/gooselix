// Filtering and tie-breaking from helix-term/src/ui/picker.rs. The editor
// retains original indices for preview and activation after reordering.
namespace pick;

import std;
import core.fuzzy;

struct Match { idx: i64, start: i64, end: i64, score: i64, length: i64 }

fn rank(matches: Match[>..]&) {
    sort(matches) { a,b => a.score > b.score || (a.score == b.score &&
         (a.length < b.length || (a.length == b.length && a.idx < b.idx))) };
}

fn filter(choices: const u8[:], query: const u8[:], candidates: i64[>..]&,
          filtered: u8[>..]&, sort: bool = true) {
    var matcher = fuzzy::Matcher {};
    fuzzy::parse(matcher,query);
    var matches: Match[>..] = [];
    var start = 0;
    var idx = 0;
    while start < choices.len {
        var end = start;
        while end < choices.len && choices[end] != '\n' { end += 1; }
        let score = fuzzy::score(matcher,choices[start..end]);
        if score >= 0 {
            matches.push(Match { idx:idx,start:start,end:end,score:score,length:matcher.chars.len });
        }
        idx += 1;
        start = end + 1;
    }
    if sort && matcher.atoms.len > 0 { rank(matches); }
    candidates.clear();
    filtered.clear();
    for hit in matches {
        if candidates.len > 0 { filtered.push('\n'); }
        candidates.push(hit.idx);
        filtered.append(choices[hit.start..hit.end]);
    }
}
