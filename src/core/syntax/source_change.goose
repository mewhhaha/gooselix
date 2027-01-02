// What stays the same between two revisions of a text. Parsers, lexers and
// views continue from there. Revisions are unique within an editor session.
namespace ts;

import std;
import core.transaction;

const RECENT_EDITS = 128;

// A transaction, as the bytes before its first and after its last edit.
struct SourceEdit {
    before: i64, revision: i64, old_size: i64, size: i64, first: i64, tail: i64,
}
var recent_edits: SourceEdit[RECENT_EDITS] = [SourceEdit { .. }; RECENT_EDITS];
var edit_count: i64 = 0;

// Collect the edits between two revisions in order, even if those of another
// document are interleaved. Return false if some of them are not known.
fn edits_between(before: i64, revision: i64, size: i64, out: SourceEdit[>..]&) -> bool {
    if before < 0 || revision < 0 { return false; }
    let begin = out.len;
    var wanted = revision;
    var length = size;
    for i in min(edit_count, RECENT_EDITS) {
        let edit .= recent_edits[(edit_count - 1 - i) % RECENT_EDITS];
        if edit.revision != wanted { continue; }
        if edit.size != length { break; }
        out.push(edit);
        wanted = edit.before;
        length = edit.old_size;
        if wanted == before { reverse(out[begin..]); return true; }
    }
    out.pop_n(out.len - begin);
    false
}

fn unchanged_prefix(before: i64, revision: i64, old_size: i64, size: i64) -> i64 {
    var edits: SourceEdit[>..] = [];
    if !edits_between(before, revision, size, edits) || edits[0].old_size != old_size { return -1; }
    var keep = size;
    for &edit in edits { keep = min(keep, edit.first); }
    keep
}

// Bytes that two versions have in common.
struct Run { old: i64, now: i64, len: i64 }

// The changes that no parser has seen yet, with all edits of a transaction
// apart, so that many cursors do not make it parse all that is between them.
root struct Unparsed {
    before: i64 = -1,
    revision: i64 = -1,
    runs: Run[>..] = [],
}
var unparsed = Unparsed {};
// With more runs, a transaction counts as one change.
const MAX_RUNS = 4096;

fn advance_document(before: i64, revision: i64, old_size: i64, size: i64, first: i64, tail: i64) {
    if before < 0 || revision < 0 || revision == before ||
       first < 0 || tail < 0 || first + tail > min(old_size, size) { return; }
    recent_edits[edit_count % RECENT_EDITS] = SourceEdit { before, revision, old_size, size, first, tail };
    edit_count += 1;
}

fn advance_document(before: i64, revision: i64, old_size: i64, size: i64, edits: const hx::Edit[:]) {
    if edits.len == 0 { return; }
    advance_document(before, revision, old_size, size, edits[0].start, old_size - edits[edits.len - 1].end);
    if unparsed.revision != before { forget_changes(before, old_size); }
    unparsed.revision = -1;
    if edits.len >= MAX_RUNS { return; }
    var runs: Run[>..] = [];
    var at = 0;
    var now = 0;
    for edit in edits {
        add_run(runs, Run { old: at, now: now, len: edit.start - at });
        now += edit.start - at + edit.b - edit.a;
        at = edit.end;
    }
    add_run(runs, Run { old: at, now: now, len: old_size - at });
    follow(unparsed.runs, runs);
    if unparsed.runs.len <= MAX_RUNS { unparsed.revision = revision; }
}

// A parser has this revision from here on.
fn forget_changes(revision: i64, size: i64) {
    unparsed.before = revision;
    unparsed.revision = revision;
    unparsed.runs.clear();
    add_run(unparsed.runs, Run { old: 0, now: 0, len: size });
}

fn add_run(runs: Run[>..]&, run: Run) {
    if run.len <= 0 { return; }
    if runs.len > 0 {
        let last .= runs[runs.len - 1];
        if last.old + last.len == run.old && last.now + last.len == run.now { last.len += run.len; return; }
    }
    runs.push(run);
}

// Carry the runs between two versions on to a third.
fn follow(runs: Run[>..]&, next: const Run[:]) {
    var out: Run[>..] = [];
    var i = 0;
    var j = 0;
    while i < runs.len && j < next.len {
        let a = runs[i];
        let b = next[j];
        let first = max(a.now, b.old);
        let past = min(a.now + a.len, b.old + b.len);
        add_run(out, Run { old: a.old + first - a.now, now: b.now + first - b.old, len: past - first });
        if a.now + a.len == past { i += 1; }
        if b.old + b.len == past { j += 1; }
    }
    runs.clear();
    runs.append(out);
}

// Find the runs between two revisions of a text.
fn runs_between(before: i64, revision: i64, old_size: i64, size: i64, out: Run[>..]&) -> bool {
    out.clear();
    if before >= 0 && unparsed.before == before && unparsed.revision == revision {
        out.append(unparsed.runs);
        return true;
    }
    var edits: SourceEdit[>..] = [];
    if !edits_between(before, revision, size, edits) || edits[0].old_size != old_size { return false; }
    add_run(out, Run { old: 0, now: 0, len: old_size });
    for &edit in edits {
        var runs: Run[>..] = [];
        add_run(runs, Run { old: 0, now: 0, len: edit.first });
        add_run(runs, Run { old: edit.old_size - edit.tail, now: edit.size - edit.tail, len: edit.tail });
        follow(out, runs);
    }
    true
}

// Part of a text that replaces another.
struct Replacement { old: i64, removed: i64, now: i64, inserted: i64 }

fn replacements(runs: const Run[:], old_size: i64, size: i64, out: Replacement[>..]&) {
    var old = 0;
    var now = 0;
    for run in runs {
        if run.old > old || run.now > now {
            out.push(Replacement { old: old, removed: run.old - old, now: now, inserted: run.now - now });
        }
        old = run.old + run.len;
        now = run.now + run.len;
    }
    if old < old_size || now < size || out.len == 0 {
        out.push(Replacement { old: old, removed: old_size - old, now: now, inserted: size - now });
    }
}
