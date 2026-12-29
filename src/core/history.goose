// helix-core/src/history.rs. The revision tree retains abandoned branches.
// Undo follows parent links, redo follows the latest child, and earlier/later
// move in creation order, even when that crosses a branch point.
namespace hx;
import os;
import core.transaction;
import core.history.compose;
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
    last_pos: i64 = 0,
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
    patches: Patch[>..] = [],
    data: u8[>..] = [],
}

fn new_history(h: History&) -> Branch {
    let id = h.revisions.len;
    h.revisions.push(Revision { timestamp:clock_ns(), .. });
    return Branch { current:id, latest:id, saved:id, .. };
}

fn modified(b: Branch) -> bool { b.pending || b.current != b.saved }

fn snapshot(h: History&, ranges: const Range[:], primary: i64) -> State {
    let first = h.ranges.len;
    h.ranges.append(ranges);
    return State { start:first, count:ranges.len, primary:primary };
}

fn restore(h: const History&, s: State, ranges: Range[>..]&, primary: i64&) {
    ranges.clear();
    ranges.append(h.ranges[s.start..s.start+s.count]);
    primary = s.primary;
}

// Record each constituent transaction of the current edit. Finishing an
// insert, changing views or pressing Ctrl-s commits all these steps at once.
fn record(h: History&, branch: Branch&, text: const u8[:], ranges: const Range[:],
          primary: i64, t: const Transaction&) {
    if t.edits.len == 0 { return; }
    if !branch.pending {
        let id = h.revisions.len;
        let before = snapshot(h,ranges,primary);
        let previous_child = h.revisions[branch.current].last_child;
        h.revisions[branch.current].last_child = id;
        h.revisions[branch.latest].next = id;
        h.revisions.push(Revision {
            parent:branch.current, prev:branch.latest, previous_child:previous_child, timestamp:clock_ns(),
            first:h.steps.len, before:before, ..
        });
        branch.latest = id;
        branch.current = id;
        branch.pending = true;
    }
    let first = h.patches.len;
    var offset = 0;
    var edit_pos = -1;
    for op in t.edits {
        let old_pos = h.data.len;
        h.data.append(text[op.start..op.end]);
        let new_pos = h.data.len;
        h.data.append(t.data[op.a..op.b]);
        h.patches.push(Patch {
            old_start:op.start, new_start:op.start+offset,
            deleted:old_pos, inserted:new_pos, end:h.data.len,
        });
        if edit_pos < 0 || overlaps(range(op.start,op.end),ranges[primary]) {
            edit_pos = op.start+offset+op.b-op.a;
        }
        offset += op.b-op.a-(op.end-op.start);
    }
    h.steps.push(Step { first:first, end:h.patches.len });
    h.revisions[branch.current].last_pos = edit_pos;
    h.revisions[branch.current].end = h.steps.len;
    h.revisions[branch.current].delta += offset;
    if h.revisions[branch.current].delta < 0 { h.revisions[branch.current].can_cancel = false; }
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
        h.patches.push(Patch { old_start:p.old_start, new_start:p.new_start,
            deleted:pos+p.deleted, inserted:pos+p.inserted, end:pos+p.end });
    }
    h.steps.push(Step { first:base,end:h.patches.len });
    h.revisions[revision].end = h.steps.len;
}

fn compose_revision(h: History&, id: i64) {
    let rev = h.revisions[id];
    // Switching documents always checkpoints the old one. Keep independent
    // histories safe for callers that interleaved two pending branches.
    if rev.end != h.steps.len || rev.end == rev.first+1 { return; }
    var a = Batch {};
    var b = Batch {};
    combine_steps(h.steps[rev.first..rev.end],h.patches,h.data,a);
    while a.steps.len > 1 {
        combine_steps(a.steps,a.patches,a.data,b);
        if b.steps.len == 1 { replace_steps(h,id,b); return; }
        combine_steps(b.steps,b.patches,b.data,a);
    }
    replace_steps(h,id,a);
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
    compose_revision(h,id);
    if !drop_cancelled(h,branch) { h.revisions[id].can_cancel = false; }
}

fn checkpoint(h: History&, branch: Branch&, ranges: const Range[:], primary: i64) {
    if !branch.pending { return; }
    compose_revision(h,branch.current);
    if drop_cancelled(h,branch) { return; }
    let s = snapshot(h,ranges,primary);
    h.revisions[branch.current].after = s;
    h.revisions[branch.current].timestamp = clock_ns();
    branch.pending = false;
}

fn replay<F>(h: const History&, id: i64, reverse: bool, text: u8[>..]&,
          ranges: Range[>..]&, primary: i64&) {
    let revision = h.revisions[id];
    var t = Transaction {};
    for index in revision.end-revision.first {
        let step = h.steps[if reverse { revision.end-1-index } else { revision.first+index }];
        reset(t);
        for patch in h.patches[step.first..step.end] {
            let removed = patch.inserted-patch.deleted;
            let added = patch.end-patch.inserted;
            if reverse {
                change(t,patch.new_start,patch.new_start+added,h.data[patch.deleted..patch.inserted]);
            } else {
                change(t,patch.old_start,patch.old_start+removed,h.data[patch.inserted..patch.end]);
            }
        }
        F(text,t,true);
        apply_text(text,t);
        F(text,t,false);
    }
    restore(h,if reverse { revision.before } else { revision.after },ranges,primary);
    ensure_invariants(text,ranges,primary);
}

fn target_revision(h: const History&, b: Branch, delta: i64, chronological: bool, by_time: bool) -> i64 {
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
        } else { n -= 1; }
        id = next;
    }
    return id;
}

fn travel_mapped<F>(h: History&, b: Branch&, text: u8[>..]&, ranges: Range[>..]&, primary: i64&,
          delta: i64, chronological: bool = false, by_time: bool = false) -> bool {
    checkpoint(h,b,ranges,primary);
    let goal = target_revision(h,b,delta,chronological,by_time);
    if b.current == goal { return false; }
    // A parent is always older than its children. Step the newer side up
    // until the two walks meet, reversing only the path to the destination.
    var up = b.current;
    var down = goal;
    var path: i64[>..] = [];
    while up != down {
        if up > down {
            replay(h,up,true,text,ranges,primary) { src,t,before => F(src,t,before) };
            up = h.revisions[up].parent;
        } else {
            path.push(down);
            down = h.revisions[down].parent;
        }
    }
    while path.len > 0 {
        replay(h,path.pop(),false,text,ranges,primary) { src,t,before => F(src,t,before) };
    }
    b.current = goal;
    return true;
}

fn travel(h: History&, b: Branch&, text: u8[>..]&, ranges: Range[>..]&, primary: i64&,
          delta: i64, chronological: bool = false, by_time: bool = false) -> bool {
    return travel_mapped(h,b,text,ranges,primary,delta,chronological,by_time) { src,t,before => };
}

// Plain numbers specify revisions. Compound durations use s, m, h and d.
fn parse_undo_kind(spec: const u8[:]) -> i64, bool, bool {
    let s = trim(spec);
    if s.len == 0 { return 1,false,true; }
    let steps, ok = parse_int(s);
    if ok { return steps,false,steps >= 0; }
    var seconds = 0;
    var i = 0;
    while i < s.len {
        let start = i;
        while i < s.len && ascii::is_digit(s[i]) { i += 1; }
        let value, valid = parse_int(s[start..i]);
        if !valid || value < 0 || value > 9000000000 { return 0,false,false; }
        while i < s.len && s[i] == ' ' { i += 1; }
        let unit_start = i;
        while i < s.len && ascii::is_alpha(s[i]) { i += 1; }
        let unit = s[unit_start..i];
        var mult = 0;
        if unit == "s" || unit == "sec" || unit == "second" || unit == "seconds" { mult = 1; }
        if unit == "m" || unit == "min" || unit == "minute" || unit == "minutes" { mult = 60; }
        if unit == "h" || unit == "hour" || unit == "hours" { mult = 3600; }
        if unit == "d" || unit == "day" || unit == "days" { mult = 86400; }
        if mult == 0 { return 0,false,false; }
        seconds += value*mult;
        if seconds > 9000000000 { return 0,false,false; }
        while i < s.len && s[i] == ' ' { i += 1; }
    }
    return seconds*1000000000,true,true;
}
