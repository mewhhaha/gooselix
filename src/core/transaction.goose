// helix-core/src/transaction.rs
// An edit always addresses the *old* text. Store insertion bytes in a single
// arena so the operation list is cheap to copy, sort and invert.
namespace hx;
import std;
import core.chars;
import core.selection;

struct Edit {
    start: i64,
    end: i64,
    a: i64,
    b: i64,
}

// Growable Goose arrays occupy separate stack regions. Byte payloads,
// four-word edits and four-word selections have independent capacities.
// A negative byte limit leaves a standalone core transaction unbounded.
enum EditFailure { None, Document, History, Selection, Changes }
struct EditBudget {
    bytes: i64 = -1,
    history: i64 = 0,
    edits: i64 = 0,
    selections: i64 = 0,
}

root struct Transaction {
    budget: EditBudget = EditBudget {},
    failure: EditFailure = EditFailure.None,
    edits: Edit[>..] = [],
    data: u8[>..] = [],
    selection: Range[>..] = [],
    primary: i64 = -1,
    offset: i64 = 0,
}

// A count-sensitive builder checks the full insertion and all resulting
// cursors before allocation. No partial transaction can pass prepare().
fn edit_fits(t: Transaction&, added: i64, selections: i64 = 0) -> bool {
    if t.budget.bytes < 0 { return true; }
    if t.failure != EditFailure.None { return false; }
    if added > t.budget.bytes-t.data.len { t.failure = EditFailure.Document; }
    else if added > t.budget.history-t.data.len { t.failure = EditFailure.History; }
    else if selections > t.budget.selections-t.selection.len { t.failure = EditFailure.Selection; }
    else if t.edits.len >= t.budget.edits { t.failure = EditFailure.Changes; }
    return t.failure == EditFailure.None;
}

// Copy one normalized unit then double the filled prefix. In particular
// an empty register and a count of millions are still constant work.
fn repeat_bytes(out: u8[>..]&, unit: const u8[:], count: i64) {
    if unit.len == 0 || count <= 0 { return; }
    let start = out.len;
    let size = unit.len*count;
    if unit.len == 1 { out.resize(start+size,unit[0]); return; }
    out.append(unit);
    if count == 1 { return; }
    out.resize(start+size,0);
    var n = unit.len;
    while n < size {
        let amount = min(n,size-n);
        out[start+n..start+n+amount].move_from(out[start..start+amount]);
        n += amount;
    }
}

// A formatter can append its output directly to the insertion arena.
// The span a..data.len belongs to this edit. Empty insertions at an
// empty range are no-ops, just as when using change().
fn change_from(t: Transaction&, start: i64, end: i64, a: i64) {
    let b = t.data.len;
    assert(a >= 0 && a <= b);
    if start == end && a == b { return; }
    if t.budget.bytes >= 0 && !edit_fits(t,0) { return; }
    t.edits.push(Edit { start:start, end:end, a:a, b:b });
    t.offset += b-a-(end-start);
}

fn change(t: Transaction&, start: i64, end: i64, insert: const u8[:]) {
    if start == end && insert.len == 0 { return; }
    if t.budget.bytes >= 0 && !edit_fits(t,insert.len) { return; }
    let a = t.data.len;
    t.data.append(insert);
    change_from(t,start,end,a);
}

fn delete(t: Transaction&, start: i64, end: i64) {
    if start < end { change(t,start,end,""); }
}

fn reset(t: Transaction&) {
    t.edits.clear();
    t.data.clear();
    t.selection.clear();
    t.primary = -1;
    t.offset = 0;
    t.failure = EditFailure.None;
}

// Stable order is important when two selections paste at the same line
// boundary. Coalesce intersecting deletions, reject ambiguous replacements.
fn prepare(t: Transaction&, len: i64) -> bool {
    if t.failure != EditFailure.None { return false; }
    var ordered = true;
    var start = 0;
    for op in t.edits {
        if op.start < 0 || op.end < op.start || op.end > len { return false; }
        if op.start < start { ordered = false; }
        start = op.start;
    }
    // Interactive edits usually arrive in order. Server edits may arrive
    // backwards. Natural merge sort handles both orders in linear time
    // while preserving insertion order for edits sharing a source gap.
    if !ordered { stable_sort(t.edits) { a,b => a.start < b.start }; }
    var n = 0;
    var offset = 0;
    for op in t.edits {
        if n > 0 {
            let prev = t.edits[n-1];
            if prev.end > op.start || (prev.end == op.start && prev.a == prev.b && op.a == op.b) {
                if prev.a != prev.b || op.a != op.b { return false; }
                let end = max(prev.end,op.end);
                t.edits[n-1].end = end;
                offset -= end-prev.end;
                continue;
            }
            // ChangeSet inserts before an adjacent deletion and coalesces
            // consecutive inserts. Shared gaps are inside the replacement,
            // so this also affects sticky endpoint mapping.
            if prev.end == op.start && prev.b == op.a {
                t.edits[n-1].end = op.end;
                t.edits[n-1].b = op.b;
                offset += op.b-op.a-(op.end-op.start);
                continue;
            }
        }
        t.edits[n] = op;
        n += 1;
        offset += op.b-op.a-(op.end-op.start);
    }
    t.edits.pop_n(t.edits.len-n);
    t.offset = offset;
    return true;
}

enum Assoc { Before, After, BeforeSticky, AfterSticky, BeforeWord, AfterWord }

// Match ChangeSet::update_positions. Consecutive replacements can be
// coalesced into one edit covering many cursor and diagnostic endpoints.
// Keep the two word offsets and the last pair of corresponding scalar
// boundaries for this edit. The cache belongs to one transaction walk.
struct Mapping {
    index: i64 = 0,
    offset: i64 = 0,
    cached: i64 = -1,
    before_word: i64 = -1,
    after_word: i64 = -1,
    old_byte: i64 = -1,
    new_byte: i64 = 0,
    same_count: bool = false,
}

fn cache_edit(m: Mapping&) {
    if m.cached != m.index {
        m.cached = m.index;
        m.before_word = -1;
        m.after_word = -1;
        m.old_byte = -1;
    }
}

fn insertion_offset(data: const u8[:], assoc: Assoc, m: Mapping&) -> i64 {
    if assoc == Assoc.Before || assoc == Assoc.BeforeSticky { return 0; }
    if assoc == Assoc.AfterWord {
        cache_edit(m);
        if m.after_word < 0 {
            var i = 0;
            while i < data.len && char_is_word(char_at(data,i)) { i = next_char(data,i); }
            m.after_word = i;
        }
        return m.after_word;
    }
    if assoc == Assoc.BeforeWord {
        cache_edit(m);
        if m.before_word < 0 {
            var i = data.len;
            while i > 0 && char_is_word(char_before(data,i)) { i = prev_char(data,i); }
            m.before_word = i;
        }
        return m.before_word;
    }
    return data.len;
}

// Rust compares character counts, so the byte widths may differ. Check
// the lengths once and keep the first requested ordinal while counting.
// Subsequent endpoints traverse only the intervening scalar boundaries.
fn sticky_offset(source: const u8[:], inserted: const u8[:], target: i64, m: Mapping&) -> i64 {
    cache_edit(m);
    if m.old_byte < 0 {
        m.old_byte = 0;
        m.new_byte = 0;
        var a = 0;
        var b = 0;
        while a < source.len && b < inserted.len {
            if a == target { m.old_byte = a; m.new_byte = b; }
            a = next_char(source,a);
            b = next_char(inserted,b);
        }
        m.same_count = a == source.len && b == inserted.len;
    }
    if !m.same_count { return inserted.len; }
    while m.old_byte > target {
        m.old_byte = prev_char(source,m.old_byte);
        m.new_byte = prev_char(inserted,m.new_byte);
    }
    while m.old_byte < target {
        m.old_byte = next_char(source,m.old_byte);
        m.new_byte = next_char(inserted,m.new_byte);
    }
    if m.old_byte == target { m.new_byte } else { 0 }
}

fn map_endpoint(text: const u8[:], t: const Transaction&, m: Mapping&, pos: i64, assoc: Assoc,
                originals: const i64[:] = []) -> i64 {
    // Diagnostic ends and externally supplied selections may be out of
    // order. Replay insertions at the old gap with the new association.
    while m.index > 0 {
        let op = t.edits[m.index-1];
        if pos >= op.end && pos != op.start { break; }
        m.offset -= op.b-op.a-(op.end-op.start);
        m.index -= 1;
    }
    while m.index < t.edits.len {
        let op = t.edits[m.index];
        if pos < op.start { break; }
        let base = op.start+m.offset;
        if op.start == op.end && pos == op.start {
            return base+insertion_offset(t.data[op.a..op.b],assoc,m);
        }
        if pos < op.end {
            if op.a == op.b || (pos == op.start && assoc != Assoc.BeforeWord && assoc != Assoc.AfterWord) {
                return base;
            }
            let inserted = t.data[op.a..op.b];
            if assoc == Assoc.AfterSticky {
                // A committed history entry keeps the original bytes of
                // changed spans only. Live transactions use the full text.
                let start = if originals.len > 0 { originals[m.index] } else { op.start };
                let source = text[start..start+op.end-op.start];
                return base+sticky_offset(source,inserted,pos-op.start,m);
            }
            return base+insertion_offset(inserted,assoc,m);
        }
        m.offset += op.b-op.a-(op.end-op.start);
        m.index += 1;
    }
    return pos+m.offset;
}

fn map_pos(text: const u8[:], t: const Transaction&, pos: i64, assoc: Assoc) -> i64 {
    var m = Mapping {};
    return map_endpoint(text,t,m,pos,assoc);
}

// The two endpoints of a nonempty selection stick to the selected text.
// Walking sorted ranges and edits together avoids a quadratic multi-edit.
fn map_ranges(text: const u8[:], t: const Transaction&, ranges: Range[:], originals: const i64[:] = []) {
    var m = Mapping {};
    for &r in ranges {
        let left = map_endpoint(text,t,m,lo(r),Assoc.AfterSticky,originals);
        let right = if r.anchor == r.head { left } else { map_endpoint(text,t,m,hi(r),Assoc.BeforeSticky,originals) };
        r = if r.anchor > r.head { range(right,left) } else { range(left,right) };
    }
}

// One memmove for ordinary typing. For many cursors build the new text in
// a single forward pass instead of shifting the tail once per selection.
fn apply_text(text: u8[>..]&, t: const Transaction&) {
    if t.edits.len == 0 { return; }
    if t.edits.len == 1 {
        let op = t.edits[0];
        let length = text.len;
        if t.offset > 0 { text.resize(length+t.offset,0); }
        if t.offset != 0 && op.end < length {
            text[op.end+t.offset..length+t.offset].move_from(text[op.end..length]);
        }
        if t.offset < 0 { text.pop_n(-t.offset); }
        text[op.start..op.end+t.offset].move_from(t.data[op.a..op.b]);
        return;
    }
    // The gaps between edits are the only original bytes we need.
    // Move gaps whose destination is to the left in ascending order,
    // and those moving to the right in descending order. Destinations
    // are disjoint and ordered. A gap moving left cannot cover the
    // source of an earlier gap moving right, or vice versa.
    let length = text.len;
    if t.offset > 0 { text.resize(length+t.offset,0); }
    var shift = 0;
    var start = 0;
    for op in t.edits {
        if shift < 0 && start < op.start {
            text[start+shift..op.start+shift].move_from(text[start..op.start]);
        }
        shift += op.b-op.a-(op.end-op.start);
        start = op.end;
    }
    if shift < 0 && start < length {
        text[start+shift..length+shift].move_from(text[start..length]);
    }
    var end = length;
    for i in t.edits.len {
        let op = t.edits[t.edits.len-1-i];
        if shift > 0 && op.end < end {
            text[op.end+shift..end+shift].move_from(text[op.end..end]);
        }
        // Every untouched gap to our left either already moved, or
        // ends before this replacement in both coordinate systems.
        let past = op.end+shift;
        shift -= op.b-op.a-(op.end-op.start);
        if op.b > op.a { text[op.start+shift..past].move_from(t.data[op.a..op.b]); }
        end = op.start;
    }
    if t.offset < 0 { text.pop_n(-t.offset); }
}

fn apply_changes(text: u8[>..]&, ranges: Range[>..]&, primary: i64&, t: const Transaction&) {
    if t.selection.len == 0 { map_ranges(text,t,ranges[..]); }
    else {
        ranges.clear();
        ranges.append(t.selection);
        if t.primary >= 0 { primary = t.primary; }
    }
    apply_text(text,t);
    ensure_invariants(text,ranges,primary);
}

fn invert(text: const u8[:], t: const Transaction&, inverse: Transaction&) {
    for op in t.edits {
        let start = op.start-inverse.offset;
        change(inverse,start,start+op.b-op.a,text[op.start..op.end]);
    }
}
