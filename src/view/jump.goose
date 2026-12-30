// helix-view/src/view.rs. Every pane owns a bounded jumplist. Its cursor
// may point one past the last entry until the user traverses backwards.
namespace editor;
import std;
import core.selection;
import core.history;
import core.transaction;
import view.document;

struct JumpList {
    entries: ViewState[..30] = [],
    current: i64 = 0,
    last_modified: i64[2] = [-1,-1],
}

fn clear_jumps(list: JumpList&) {
    for &s in list.entries { release_state(s); }
    list.entries.clear();
    list.current = 0;
    list.last_modified = [-1,-1];
}

// A split of the same document clones its view. Duplicate range storage
// as well, so navigating or closing either pane is independent.
fn clone_jumps(dst: JumpList&, src: const JumpList&, view: i64) {
    var copy: hx::Range[>..] = [];
    for entry in src.entries {
        copy.clear();
        copy.append(stored_ranges(entry));
        let item .= dst.entries.push(ViewState { view:view,doc:entry.doc, .. });
        store_selection(item,copy,entry.primary);
    }
    dst.current = src.current;
    dst.last_modified = src.last_modified;
}

fn forget_jumps(list: JumpList&, doc: i64) {
    var count = 0;
    var current = list.current;
    for s,i in list.entries {
        if s.doc == doc {
            if i < list.current { current -= 1; }
            release_state(list.entries[i]);
        } else {
            list.entries[count] = s;
            count += 1;
        }
    }
    list.entries.pop_n(list.entries.len-count);
    list.current = min(count,current);
    // View::remove_document retains the two last-modified IDs. A later
    // gm which names a closed document silently leaves the view in place.
}

fn same_jump(s: ViewState, doc: i64, ranges: const hx::Range[:], primary: i64) -> bool {
    if s.doc != doc || primary != s.primary || s.end-s.start != ranges.len { return false; }
    for r,i in stored_ranges(s) { if r != ranges[i] { return false; } }
    return true;
}

fn remember(list: JumpList&, view: i64, doc: i64, ranges: const hx::Range[:], primary: i64) -> i64 {
    for i in list.current..list.entries.len { release_state(list.entries[i]); }
    list.entries.pop_n(list.entries.len-list.current);
    if list.current > 0 && same_jump(list.entries[list.current-1],doc,ranges,primary) { return 0; }
    var removed = 0;
    if list.entries.len == list.entries.cap {
        release_state(list.entries[0]);
        for i in 1..list.entries.len { list.entries[i-1] = list.entries[i]; }
        list.entries.pop_n(1);
        removed = 1;
    }
    let entry .= list.entries.push(ViewState { view:view, doc:doc, .. });
    store_selection(entry,ranges,primary);
    list.current = list.entries.len;
    return removed;
}

fn next_jump(list: JumpList&, delta: i64, view: i64, doc: i64,
             ranges: const hx::Range[:], primary: i64) -> i64 {
    if delta >= 0 {
        if delta >= list.entries.len-list.current { return -1; }
        list.current += delta;
    } else {
        var target = list.current+delta;
        if target < 0 { return -1; }
        if list.current == list.entries.len {
            target = max(0,target-remember(list,view,doc,ranges,primary));
        }
        list.current = target;
        if same_jump(list.entries[target],doc,ranges,primary) {
            if list.current == 0 { return -1; }
            list.current -= 1;
        }
    }
    return list.current;
}

// The mapped endpoints use the old text to count scalar offsets. Once the
// edit has been applied, realign them to grapheme boundaries in the new text.
fn map_state(s: ViewState&, text: const u8[:], t: const hx::Transaction&, before: bool) {
    if before { hx::map_ranges(text,t,stored_ranges(s)); return; }
    var mapped: hx::Range[>..] = [];
    mapped.append(stored_ranges(s));
    var primary = s.primary;
    hx::ensure_invariants(text,mapped,primary);
    store_selection(s,mapped,primary);
}

fn map_panes(views: ViewState[:], view: i64, doc: i64,
             text: const u8[:], t: const hx::Transaction&, before: bool) {
    for &s in views {
        if s.doc == doc && s.view > 0 && s.view != view { map_state(s,text,t,before); }
    }
}

fn map_views(views: ViewState[:], jumps: JumpList[:], view: i64, doc: i64,
             text: const u8[:], t: const hx::Transaction&, before: bool) {
    map_panes(views,view,doc,text,t,before);
    for &list in jumps {
        for &s in list.entries {
            if s.doc == doc { map_state(s,text,t,before); }
        }
    }
}

// Helix updates the jumplist when pending changes enter history. Applying
// each keystroke separately would move a jump at the start of a replacement
// to the end of the inserted string.
fn map_committed(jumps: JumpList[:], doc: i64, history: const hx::History&, id: i64, text: const u8[:]) {
    let rev = history.revisions[id];
    let step = history.steps[rev.first];
    var t = hx::Transaction {};
    var offsets: i64[>..] = [];
    for p in history.patches[step.first..step.end] {
        hx::change(t,p.old_start,p.old_start+p.inserted-p.deleted,history.data[p.inserted..p.end]);
        offsets.push(p.deleted);
    }
    for &list in jumps {
        for &s in list.entries {
            if s.doc != doc { continue; }
            hx::map_ranges(history.data,t,stored_ranges(s),offsets);
            map_state(s,text,t,false);
        }
    }
}
