// helix-core/src/history.rs. The revision tree retains abandoned branches.
// Undo follows parent links, redo follows the latest child, and earlier/later
// move in creation order, even when that crosses a branch point.
namespace hx;
import os;
import stdx.named;
import core.chars;
import core.transaction;
import core.history.compose;
import core.live_text;
import core.selection;

struct State {
    start: i64 = 0,
    count: i64 = 0,
    primary: i64 = 0,
}

struct Revision {
    parent: i64 = -1,
    last_child: i64 = -1,
    previous_child: i64 = -1,
    prev: i64 = -1,
    next: i64 = -1,
    timestamp: i64 = 0,
    first: i64 = 0,
    end: i64 = 0,
    before: State = State {},
    after: State = State {},
    delta: i64 = 0,
    can_cancel: bool = true,
}

struct Branch {
    current: i64 = -1,
    latest: i64 = -1,
    saved: i64 = -1,
    pending: bool = false,
}

// A session owns one set of arenas. Each buffer has its own root and Branch.
// Preserve edited bytes instead of copying a large document on every key.
root struct History {
    revisions: Revision[>..] = [],
    ranges: Range[>..] = [],
    steps: Step[>..] = [],
    // See mark_step().
    mark: i64 = 0,
    patches: Patch[>..] = [],
    data: u8[>..] = [],
}

fn new_history(h: History&) -> Branch {
    let id = h.revisions.len;
    h.revisions.push(Revision { timestamp: clock_ns(), .. });
    Branch { current: id, latest: id, saved: id, .. }
}

fn modified(b: Branch) -> bool { b.pending || b.current != b.saved }

fn snapshot(h: History&, ranges: const Range[:], primary: i64) -> State {
    let first = h.ranges.len;
    h.ranges.append(ranges);
    State { first, ranges.len, primary }
}

fn restore(h: const History&, s: State, ranges: Range[>..]&, primary: i64&) {
    ranges.clear();
    ranges.append(h.ranges[s.start..s.start+s.count]);
    primary = s.primary;
}

// Steps of many cursors are combined once this many wait. Their memory
// then depends on the number of cursors, not of keys.
let MANY_STEPS = 32;
let MANY_PATCHES = 65536;

fn combine_waiting(h: History&, branch: Branch) {
    let first = h.revisions[branch.current].first;
    if branch.pending && h.mark <= first && h.steps.len-first >= MANY_STEPS &&
       h.patches.len-h.steps[first].first >= MANY_PATCHES { compose_revision(h, branch.current); }
}

// A later command may split the pending revision at the returned step, so
// the steps around it stay apart.
fn mark_step(h: History&, branch: Branch) -> i64 {
    h.mark = 0;
    combine_waiting(h, branch);
    h.mark = h.steps.len;
    h.mark
}

// Record each constituent transaction of the current edit, before it is
// applied. Finishing an insert, changing views or pressing Ctrl-s commits all
// these steps at once.
fn record(h: History&, branch: Branch&, text: const u8[:], ranges: const Range[:],
          primary: i64, t: const Transaction&) {
    record(h, branch, ranges, primary, t) { a, b => h.data.append(text[a..b]); };
}

fn record(h: History&, branch: Branch&, d: LiveText&, ranges: const Range[:],
          primary: i64, t: const Transaction&) {
    record(h, branch, ranges, primary, t) { a, b => append_range(d, a, b, h.data); };
}

// F appends the bytes between two places of the text to the data.
fn record<F>(h: History&, branch: Branch&, ranges: const Range[:], primary: i64, t: const Transaction&) {
    if t.edits.len == 0 { return; }
    if !branch.pending {
        let id = h.revisions.len;
        let before = snapshot(h, ranges, primary);
        let previous_child = h.revisions[branch.current].last_child;
        h.revisions[branch.current].last_child = id;
        h.revisions[branch.latest].next = id;
        h.revisions.push(Revision {
            parent: branch.current, prev: branch.latest, previous_child: previous_child, timestamp: clock_ns(),
            first: h.steps.len, before: before, ..
        });
        branch.latest = id;
        branch.current = id;
        branch.pending = true;
    } else {
        combine_waiting(h, branch);
    }
    let first = h.patches.len;
    var offset = 0;
    for op in t.edits {
        let old_pos = h.data.len;
        F(op.start, op.end);
        let new_pos = h.data.len;
        h.data.append(t.data[op.a..op.b]);
        h.patches.push(patch(op.start, op.start+offset, old_pos, new_pos, h.data.len));
        offset += op.b-op.a-(op.end-op.start);
    }
    h.steps.push(Step { first, h.patches.len });
    let revision .= h.revisions[branch.current];
    revision.end = h.steps.len;
    revision.delta += offset;
    if revision.delta < 0 { revision.can_cancel = false; }
}

fn replace_steps(h: History&, revision: i64, batch: const Batch&) {
    let first = h.revisions[revision].first;
    let base = h.steps[first].first;
    let pos = h.patches[base].deleted;
    h.steps.pop_n(h.steps.len-first);
    h.patches.pop_n(h.patches.len-base);
    h.data.pop_n(h.data.len-pos);
    h.data.append(batch.data);
    for p in batch.patches {
        h.patches.push(patch(p.old_start, p.new_start, pos+p.deleted, pos+p.inserted, pos+p.end));
    }
    h.steps.push(Step { base, h.patches.len });
    h.revisions[revision].end = h.steps.len;
}

fn compose_revision(h: History&, id: i64) {
    let rev = h.revisions[id];
    // Switching documents always checkpoints the old one. Keep independent
    // histories safe for callers that interleaved two pending branches.
    if rev.end != h.steps.len || rev.end == rev.first+1 { return; }
    var a = Batch {};
    var b = Batch {};
    combine_steps(h.steps[rev.first..rev.end], h.patches, h.data, a);
    while a.steps.len > 1 {
        combine_steps(a.steps, a.patches, a.data, b);
        if b.steps.len == 1 { replace_steps(h, id, b); return; }
        combine_steps(b.steps, b.patches, b.data, a);
    }
    replace_steps(h, id, a);
}

fn drop_cancelled(h: History&, branch: Branch&) -> bool {
    let r = h.revisions[branch.current];
    if r.end == r.first+1 && h.steps[r.first].first == h.steps[r.first].end &&
       branch.current == h.revisions.len-1 && r.end == h.steps.len {
        // A run of typing followed by backspaces can cancel itself.
        h.revisions[r.parent].last_child = r.previous_child;
        h.revisions[r.prev].next = -1;
        h.steps.pop_n(1);
        h.revisions.pop_n(1);
        if h.ranges.len == r.before.start+r.before.count { h.ranges.pop_n(r.before.count); }
        branch.current = r.parent;
        branch.latest = r.prev;
        branch.pending = false;
        return true;
    }
    false
}

// Document::apply_inner snapshots the selection whenever the previously
// composed change is empty. Detect a cancellation before the next key,
// even if Insert mode continues. An original deletion can never cancel.
fn finish_cancelled(h: History&, branch: Branch&) {
    if !branch.pending { return; }
    let id = branch.current;
    if h.revisions[id].delta != 0 || !h.revisions[id].can_cancel { return; }
    compose_revision(h, id);
    if !drop_cancelled(h, branch) { h.revisions[id].can_cancel = false; }
}

fn checkpoint(h: History&, branch: Branch&, ranges: const Range[:], primary: i64) {
    if !branch.pending { return; }
    compose_revision(h, branch.current);
    if drop_cancelled(h, branch) { return; }
    let s = snapshot(h, ranges, primary);
    h.revisions[branch.current].after = s;
    h.revisions[branch.current].timestamp = clock_ns();
    branch.pending = false;
}

// Jump entries and the last committed edit are held in byte offsets.
// During Insert mode Helix can read one of them before appending changes
// to history. Its scalar ordinal stays fixed in the *new* text. Walk
// the previous text through retained spans and deleted patch bytes,
// without reverting the document or materializing another copy.
struct CommittedCursor {
    patch: i64 = 0,
    previous: i64 = 0,
    current: i64 = 0,
    result: i64 = 0,
}

fn committed_byte(h: const History&, step: Step, text: const u8[:],
                  c: CommittedCursor&, target: i64) -> i64 {
    if step.first == step.end { return min(target, text.len); }
    let first = h.patches[step.first].old_start;
    if target <= first { return target; }
    if c.previous < first {
        c.previous = first;
        c.current = first;
        c.result = first;
    }
    var ordinal = 0;
    while c.previous < target {
        let i = step.first+c.patch;
        if i >= step.end || c.previous < h.patches[i].old_start {
            var end = target;
            if i < step.end { end = min(end, h.patches[i].old_start); }
            let size = end-c.previous;
            ordinal += utf8_length(text[c.current..c.current+size]);
            c.current += size;
            c.previous = end;
        } else {
            let p = h.patches[i];
            let start = p.deleted+c.previous-p.old_start;
            let inserted: i64 = p.inserted;
            let end = min(inserted, start+target-c.previous);
            ordinal += utf8_length(h.data[start..end]);
            c.previous += end-start;
            if end == inserted {
                c.patch++;
                c.current = p.new_start+p.end-p.inserted;
            }
        }
    }
    let offset = utf8_offset(text[c.result..], ordinal);
    c.result = if offset < 0 { text.len } else { c.result+offset };
    c.result
}

fn committed_ranges(h: History&, id: i64, text: const u8[:], ranges: Range[:]) {
    compose_revision(h, id);
    let rev = h.revisions[id];
    if rev.end != rev.first+1 { return; }
    let step = h.steps[rev.first];
    var c = CommittedCursor {};
    for &r in ranges {
        let start = committed_byte(h, step, text, c, lo(r));
        let end = committed_byte(h, step, text, c, hi(r));
        let forward = r.head >= r.anchor;
        r.anchor = if forward { start } else { end };
        r.head = if forward { end } else { start };
    }
}

// helix-core/src/history.rs::last_edit_pos. Read the composed revision
// which entered history. Its inversion stores the original selection,
// and the first change overlapping its primary takes precedence.
fn last_edit_pos(h: History&, branch: Branch, text: const u8[:]) -> i64 {
    var id = branch.current;
    if branch.pending { id = h.revisions[id].parent; }
    let rev = h.revisions[id];
    if rev.parent < 0 { return -1; }
    let primary = h.ranges[rev.before.start+rev.before.primary];
    let step = h.steps[rev.first];
    var pos = -1;
    for patch in h.patches[step.first..step.end] {
        let start = patch.old_start;
        let end = start+patch.inserted-patch.deleted;
        let matched = overlaps(range(start, end), primary);
        if pos < 0 || matched { pos = patch.new_start+patch.end-patch.inserted; }
        if matched { break; }
    }
    if branch.pending && pos >= 0 {
        compose_revision(h, branch.current);
        let pending = h.revisions[branch.current];
        if pending.end == pending.first+1 {
            var c = CommittedCursor {};
            return committed_byte(h, h.steps[pending.first], text, c, pos);
        }
    }
    pos
}

// Where the latest step keeps the bytes that it replaced.
fn replaced_starts(h: const History&, starts: i64[>..]&) {
    let step = h.steps[h.steps.len-1];
    for patch in h.patches[step.first..step.end] { starts.push(patch.deleted); }
}

fn replay<T, F>(h: const History&, id: i64, reverse: bool, text: T&, ranges: Range[>..]&, primary: i64&) {
    let revision = h.revisions[id];
    var t = Transaction {};
    var starts: i64[>..] = [];
    for index in revision.end-revision.first {
        let step = h.steps[if reverse { revision.end-1-index } else { revision.first+index }];
        reset(t);
        starts.clear();
        for patch in h.patches[step.first..step.end] {
            let removed = patch.inserted-patch.deleted;
            let added = patch.end-patch.inserted;
            if reverse {
                change(t, patch.new_start, patch.new_start+added, h.data[patch.deleted..patch.inserted]);
                starts.push(patch.inserted);
            } else {
                change(t, patch.old_start, patch.old_start+removed, h.data[patch.inserted..patch.end]);
                starts.push(patch.deleted);
            }
        }
        F(t, starts, true);
        apply_text(text, t);
        F(t, starts, false);
    }
    restore(h, if reverse { revision.before } else { revision.after }, ranges, primary);
    ensure_invariants(text, ranges, primary);
}

fn target_revision(h: const History&, b: Branch, delta: i64, chronological: bool, by_time: bool) -> i64, bool {
    var id = b.current;
    let forward = delta > 0;
    let now = h.revisions[id].timestamp;
    var n = abs(delta);
    while n > 0 {
        let rev = h.revisions[id];
        var next = if forward { rev.last_child } else { rev.parent };
        if chronological { next = if forward { rev.next } else { rev.prev }; }
        if next < 0 { break; }
        if by_time {
            let distance = abs(h.revisions[next].timestamp-now);
            if distance > n {
                let previous = abs(rev.timestamp-now);
                if distance-n < n-previous || (distance-n == n-previous && forward) { id = next; }
                break;
            }
        } else { n--; }
        id = next;
    }
    return id, by_time || n == 0;
}

// Document::undo_redo_impl applies every available revision, then
// reports whether the requested count was met. Keep these two results
// separate so a partial undo still refreshes the editor and its views.
// F sees each transaction before and after it is applied to TEXT, and where
// the history has the bytes that each edit replaces.
fn travel_steps<T, F>(h: History&, b: Branch&, text: T&, ranges: Range[>..]&, primary: i64&,
                      delta: i64, chronological: bool = false, by_time: bool = false) -> bool, bool {
    if delta == 0 { return false, true; }
    if delta > 0 && b.pending { return false, false; }
    checkpoint(h, b, ranges, primary);
    let goal, complete = target_revision(h, b, delta, chronological, by_time);
    if b.current == goal { return false, false; }
    // A parent is always older than its children. Step the newer side up
    // until the two walks meet, reversing only the path to the destination.
    var up = b.current;
    var down = goal;
    var path: i64[>..] = [];
    while up != down {
        if up > down {
            replay(h, up, true, text, ranges, primary) { t, starts, before => F(t, starts, before) };
            up = h.revisions[up].parent;
        } else {
            path.push(down);
            down = h.revisions[down].parent;
        }
    }
    while path.len > 0 {
        replay(h, path.pop(), false, text, ranges, primary) { t, starts, before => F(t, starts, before) };
    }
    b.current = goal;
    return true, complete;
}

fn travel(h: History&, b: Branch&, text: u8[>..]&, ranges: Range[>..]&, primary: i64&,
          delta: i64, chronological: bool = false, by_time: bool = false) -> bool {
    let moved, _ = travel_steps(h, b, text, ranges, primary, delta, chronological, by_time) { t, starts, before => };
    moved
}

// UndoKind::from_str. Plain numbers count revisions. Validate the entire
// duration before reporting an unknown unit, a repeat or an overflow.
fn duration_spaces(s: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < s.len {
        let c, q = decode_char(s, p);
        if !char_is_space(c) { break; }
        p = q;
    }
    p
}

struct TimeUnit { name: const u8[:], seconds: u64 }

const TIME_UNITS: TimeUnit[4] = [
    TimeUnit { "seconds", 1 }, TimeUnit { "minutes", 60 }, TimeUnit { "hours", 3600 }, TimeUnit { "days", 86400 },
];

// Names of each unit and its index above.
const TIME_NAMES: Named<i64>[15] = [
    Named { "s", 0 }, Named { "sec", 0 }, Named { "second", 0 }, Named { "seconds", 0 },
    Named { "m", 1 }, Named { "min", 1 }, Named { "minute", 1 }, Named { "minutes", 1 },
    Named { "h", 2 }, Named { "hr", 2 }, Named { "hour", 2 }, Named { "hours", 2 },
    Named { "d", 3 }, Named { "day", 3 }, Named { "days", 3 },
];

struct DurationPart { number: i64, end: i64, unit: i64, next: i64 }

fn duration_part(s: const u8[:], start: i64) -> DurationPart {
    var p = start;
    while p < s.len {
        let c, q = decode_char(s, p);
        if !((c >= '0' && c <= '9') || (c >= 128 && char_category_id(c) == 9)) { break; }
        p = q;
    }
    let a = duration_spaces(s, p);
    var b = a;
    while b < s.len && s[b] >= 'a' && s[b] <= 'z' { b++; }
    DurationPart { number: start, end: p, unit: a, next: b }
}

// A number of revisions or, if the second result is true, of nanoseconds.
fn parse_undo_kind(spec: const u8[:], err: u8[>..]&) -> i64, bool, bool {
    let a = duration_spaces(spec, 0);
    var b = spec.len;
    while b > a {
        let p = prev_char(spec, b);
        if !char_is_space(char_at(spec, p)) { break; }
        b = p;
    }
    let s = spec[a..b];
    if s.len == 0 { return 1, false, true; }
    let steps, ok = parse_uint(s);
    if ok {
        if steps > 9223372036854775807 { return 9223372036854775807, false, true; }
        return steps as i64, false, true;
    }
    var i = 0;
    while i < s.len {
        let part = duration_part(s, i);
        if part.number == part.end || part.unit == part.next {
            err.append("duration should be composed of positive integers followed by time units");
            return 0, false, false;
        }
        i = duration_spaces(s, part.next);
    }
    var seen = [false;4];
    let limit: u64 = 18446744073709551615;
    var seconds: u64 = 0;
    i = 0;
    while i < s.len {
        let part = duration_part(s, i);
        let number = s[i..part.end];
        let value, valid = parse_uint(number);
        if !valid { format(err, "integer too large: ", number); return 0, false, false; }
        let name = s[part.unit..part.next];
        let id, known = TIME_NAMES.named(name);
        guard known else { format(err, "incorrect time unit: ", name); return 0, false, false; }
        let unit = TIME_UNITS[id];
        if seen[id] { format(err, unit.name, " specified more than once"); return 0, false, false; }
        seen[id] = true;
        if value > (limit-seconds)/unit.seconds { err.append("duration too large"); return 0, false, false; }
        seconds += value*unit.seconds;
        i = duration_spaces(s, part.next);
    }
    // A nanosecond offset this large encompasses every reachable revision.
    if seconds > 9223372036 { return 9223372036854775807, true, true; }
    return (seconds as i64)*1000000000, true, true;
}

