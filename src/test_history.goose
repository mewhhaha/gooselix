// Compare sequential edits with the compact history used by undo/redo.
// Keep the two full snapshots here only, not in the editor.
import std;
import core.graphemes;
import core.chars;
import core.history;
import core.selection;
import core.transaction;
import view.document;
import view.jump;

fn generate(seed: rng&, text: const u8[:], t: hx::Transaction&) {
    hx::reset(t);
    let insert = ["", "q", "12", "\n", "β", "🐈", "XY", "👩‍💻", "é", "\r\n", "\t", "xyz"];
    var left = 0;
    for _ in 1+rand_int(seed, 5) {
        let start = hx::floor_grapheme(text, left+rand_int(seed, text.len-left+1));
        var end = start;
        for _ in rand_int(seed, 4) { end = hx::next_grapheme(text, end); }
        hx::change(t, start, end, insert[rand_int(seed, insert.len)]);
        left = end;
    }
    assert(hx::prepare(t, text.len));
}

fn batch(seed: rng&) {
    var text: u8[>..] = [];
    for _ in rand_int(seed, 5) { text.append("a_β\n🙂\t👩‍💻猫\r\n"); }
    var ranges: hx::Range[>..] = [hx::point(0), hx::range(text.len, 0)];
    var primary = 1;
    hx::ensure_invariants(text, ranges, primary);
    var before: u8[>..] = [];
    before.append(text);
    var old_ranges: hx::Range[>..] = [];
    old_ranges.append(ranges);
    let old_primary = primary;
    var h = hx::History {};
    var b = hx::new_history(h);
    var t = hx::Transaction {};
    for _ in 1+rand_int(seed, 24) {
        generate(seed, text, t);
        hx::record(h, b, text, ranges, primary, t);
        hx::apply_changes(text, ranges, primary, t);
    }
    hx::checkpoint(h, b, ranges, primary);
    if !hx::modified(b) { assert(text == before); return; }
    assert(h.steps.len == 1);
    var after: u8[>..] = [];
    after.append(text);
    var new_ranges: hx::Range[>..] = [];
    new_ranges.append(ranges);
    let new_primary = primary;
    var old = 0;
    var fresh = 0;
    for p in h.patches {
        let removed = p.inserted-p.deleted;
        let added = p.end-p.inserted;
        assert(before[old..p.old_start] == after[fresh..p.new_start]);
        old = p.old_start+removed;
        fresh = p.new_start+added;
        assert(before[p.old_start..old] == h.data[p.deleted..p.inserted]);
        assert(after[p.new_start..fresh] == h.data[p.inserted..p.end]);
    }
    assert(before[old..] == after[fresh..]);
    // A forward jump before committing keeps its previous scalar ordinal.
    // Compare every boundary to a direct walk through both snapshots.
    var c = hx::CommittedCursor {};
    old = 0;
    fresh = 0;
    loop {
        assert(hx::committed_byte(h, h.steps[0], after, c, old) == fresh);
        if old == before.len { break; }
        old = hx::next_char(before, old);
        if fresh < after.len { fresh = hx::next_char(after, fresh); }
    }
    assert(hx::travel(h, b, text, ranges, primary, -1));
    assert(text == before && primary == old_primary && ranges == old_ranges);
    assert(hx::travel(h, b, text, ranges, primary, 1));
    assert(text == after && primary == new_primary && ranges == new_ranges);
}

fn counted_travel() {
    var text: u8[>..] = "x";
    var ranges: hx::Range[>..] = [hx::range(0, 1)];
    var primary = 0;
    var h = hx::History {};
    var b = hx::new_history(h);
    for value in ["a", "b"] {
        var t = hx::Transaction {};
        hx::change(t, 0, 0, value);
        hx::record(h, b, text, ranges, primary, t);
        hx::apply_changes(text, ranges, primary, t);
        hx::checkpoint(h, b, ranges, primary);
    }
    let undone, full = hx::travel_steps(h, b, text, ranges, primary, -3) { t, starts, before => };
    assert(undone && !full && text == "x");
    let empty, done = hx::travel_steps(h, b, text, ranges, primary, -1) { t, starts, before => };
    assert(!empty && !done && text == "x");
    let redo, complete = hx::travel_steps(h, b, text, ranges, primary, 2) { t, starts, before => };
    assert(redo && complete && text == "bax");
    let moved, reached = hx::travel_steps(h, b, text, ranges, primary, -1, true) { t, starts, before => };
    assert(moved && reached && text == "ax");
    let later, all = hx::travel_steps(h, b, text, ranges, primary, 100000000, true) { t, starts, before => };
    assert(later && !all && text == "bax");
    assert(hx::travel(h, b, text, ranges, primary, -1));
    var t = hx::Transaction {};
    hx::change(t, 0, 0, "c");
    hx::record(h, b, text, ranges, primary, t);
    hx::apply_changes(text, ranges, primary, t);
    assert(b.pending && text == "cax");
    assert(!hx::travel(h, b, text, ranges, primary, 1) && b.pending && text == "cax");
    assert(hx::travel(h, b, text, ranges, primary, -1) && !b.pending && text == "ax");
}

fn cancelled_branch() {
    var text: u8[>..] = [];
    var ranges: hx::Range[>..] = [hx::point(0)];
    var primary = 0;
    var h = hx::History {};
    var b = hx::new_history(h);
    var t = hx::Transaction {};
    hx::change(t, 0, 0, "original");
    hx::record(h, b, text, ranges, primary, t);
    hx::apply_changes(text, ranges, primary, t);
    hx::checkpoint(h, b, ranges, primary);
    assert(hx::travel(h, b, text, ranges, primary, -1));
    for _ in 80 {
        hx::reset(t);
        hx::change(t, 0, 0, "a");
        hx::record(h, b, text, ranges, primary, t);
        hx::apply_changes(text, ranges, primary, t);
        hx::reset(t);
        hx::delete(t, 0, 1);
        hx::record(h, b, text, ranges, primary, t);
        hx::apply_changes(text, ranges, primary, t);
    }
    hx::checkpoint(h, b, ranges, primary);
    assert(!hx::modified(b) && h.steps.len == 1 && h.revisions.len == 2);
    assert(hx::travel(h, b, text, ranges, primary, 1) && text == "original");
}

fn jumps() {
    var list = editor::JumpList {};
    for i in 45 {
        let n = editor::remember(list, 1, i%2, [hx::point(i)], 0);
        assert(n == (if i >= 30 { 1 } else { 0 }));
    }
    assert(list.entries.len == 30 && list.current == 30);
    assert(editor::next_jump(list, 1, 1, 1, [hx::point(45)], 0) == -1);
    assert(editor::next_jump(list, -3, 1, 1, [hx::point(45)], 0) == 26);
    assert(editor::stored_ranges(list.entries[26])[0].head == 42);
    editor::forget_jumps(list, 1);
    assert(list.entries.len == 15 && list.current == 13);
    assert(editor::stored_ranges(list.entries[13])[0].head == 42);
    assert(editor::next_jump(list, -30, 1, 0, [hx::point(42)], 0) == -1);
    assert(editor::next_jump(list, 1, 1, 0, [hx::point(42)], 0) == 14);
    editor::clear_jumps(list);
}

// Long typing with many cursors combines its steps before it ends.
fn many_cursors() {
    var text: u8[>..] = [];
    for _ in 3000 { text.append("a\n"); }
    var before: u8[>..] = [];
    before.append(text);
    var ranges: hx::Range[>..] = [hx::point(0)];
    var primary = 0;
    var h = hx::History {};
    var b = hx::new_history(h);
    var t = hx::Transaction {};
    var starts: i64[>..] = [];
    for key in 100 {
        // Every third key replaces the last one instead of adding to it.
        let removed = if key%3 == 2 { 1 } else { 0 };
        hx::reset(t);
        for p in text.len { if text[p] == '\n' { hx::change(t, p-removed, p, "xyz"[key%3..key%3+1]); } }
        hx::record(h, b, text, ranges, primary, t);
        starts.clear();
        hx::replaced_starts(h, starts);
        assert(starts.len == t.edits.len);
        for op, i in t.edits { assert(h.data[starts[i]..starts[i]+removed] == text[op.start..op.end]); }
        hx::apply_changes(text, ranges, primary, t);
        assert(h.patches.len <= (hx::MANY_STEPS+1)*3000);
    }
    hx::checkpoint(h, b, ranges, primary);
    assert(h.steps.len == 1 && h.patches.len == 3000);
    var after: u8[>..] = [];
    after.append(text);
    assert(hx::travel(h, b, text, ranges, primary, -1) && text == before);
    assert(hx::travel(h, b, text, ranges, primary, 1) && text == after);
}

fn main() {
    var seed = rng { s: 71062 };
    for _ in 5000 { batch(seed); }
    counted_travel();
    many_cursors();
    cancelled_branch();
    jumps();
    print("5000 randomized history batches, cancelled edits and jump navigation passed");
}
