// helix-term/src/commands.rs::insert_newline computes each range's
// destination in scalar coordinates before applying later edits. If two
// cursors trim the same run of spaces or insert at the same line start,
// the UTF-8 bytes between a cursor and its anchor may no longer be the
// original bytes. Resolve just these groups against the resulting text.
namespace hx;

import std;
import core.chars;
import core.comment;
import core.selection;
import core.transaction;

struct NewlineEndpoint { ordinal: i64, endpoint: i64 }

struct NewlineCursor { byte: i64, ordinal: i64 = 0, index: i64 = 0 }

fn resolve_piece(piece: const u8[:], c: NewlineCursor&, targets: const NewlineEndpoint[:],
                 ranges: Range[>..]&) {
    var p = 0;
    while c.index < targets.len {
        let target = targets[c.index];
        while c.ordinal < target.ordinal && p < piece.len {
            p = next_char(piece, p);
            c.ordinal += 1;
        }
        if c.ordinal < target.ordinal { break; }
        let i = target.endpoint / 2;
        if target.endpoint % 2 == 0 { ranges[i].anchor = c.byte+p; }
        else { ranges[i].head = c.byte+p; }
        c.index += 1;
    }
    c.byte += p;
}

fn resolve_newline_group(text: const u8[:], ranges: const Range[:], t: Transaction&,
                         first: i64, past: i64, offset: i64,
                         targets: NewlineEndpoint[>..]&, aligned: bool) {
    targets.clear();
    let start = min(lo(ranges[first]), t.edits[first].start);
    var byte = start;
    var ordinal = 0;
    var bytes_added = offset;
    var added = 0;
    for i in first..past {
        let r = ranges[i];
        let op = t.edits[i];
        // The provisional byte shift gives us the cursor's position inside
        // an insertion, before the second newline of an auto-pair.
        let local = t.selection[i].head-r.head-bytes_added+(op.end-op.start);
        let deleted = scalar_count(text[op.start..op.end]);
        let shift = scalar_count(t.data[op.a..op.a+local])-deleted;
        let a = ordinal+scalar_count(text[byte..lo(r)]);
        let b = a+scalar_count(text[lo(r)..hi(r)]);
        let anchor = if r.anchor <= r.head { a } else { b };
        let head = if r.anchor <= r.head { b } else { a };
        let slide = if cursor(text, r, aligned) > r.anchor { 0 } else { shift };
        targets.push(NewlineEndpoint { ordinal: anchor+added+slide, endpoint: i*2 });
        targets.push(NewlineEndpoint { ordinal: head+added+shift, endpoint: i*2+1 });
        added += shift+scalar_count(t.data[op.a+local..op.b]);
        bytes_added += (op.b-op.a)-(op.end-op.start);
        byte = hi(r);
        ordinal = b;
    }
    sort(targets) { a, b => a.ordinal < b.ordinal };
    // Visit the old spans and the replacement spans in their new order,
    // without materializing another document or rescanning shared spans.
    var c = NewlineCursor { byte: start+offset, .. };
    byte = start;
    for i in first..t.edits.len {
        let op = t.edits[i];
        resolve_piece(text[byte..op.start], c, targets, t.selection);
        resolve_piece(t.data[op.a..op.b], c, targets, t.selection);
        if c.index == targets.len { return; }
        byte = op.end;
    }
    resolve_piece(text[byte..], c, targets, t.selection);
    // Keep distinct out-of-bounds positions until the final normalization.
    while c.index < targets.len {
        let target = targets[c.index];
        let pos = c.byte+target.ordinal-c.ordinal;
        if target.endpoint % 2 == 0 { t.selection[target.endpoint/2].anchor = pos; }
        else { t.selection[target.endpoint/2].head = pos; }
        c.index += 1;
    }
}

fn resolve_newlines(text: const u8[:], ranges: const Range[:], t: Transaction&, aligned: bool) {
    if t.edits.len != ranges.len || t.selection.len != ranges.len { return; }
    var targets: NewlineEndpoint[>..] = [];
    var offset = 0;
    var group_offset = 0;
    var first = 0;
    var affected = false;
    for r, i in ranges {
        let op = t.edits[i];
        if i > 0 && op.start >= hi(ranges[i-1]) {
            if affected { resolve_newline_group(text, ranges, t, first, i, group_offset, targets, aligned); }
            first = i;
            group_offset = offset;
            affected = false;
        }
        offset += (op.b-op.a)-(op.end-op.start);
        let crosses_suffix = t.selection[i].head != r.head+offset && hi(r) > op.end;
        let anchor_deleted = r.anchor > op.start && cursor(text, r, aligned) > r.anchor;
        if i != first || crosses_suffix || anchor_deleted { affected = true; }
    }
    if affected { resolve_newline_group(text, ranges, t, first, ranges.len, group_offset, targets, aligned); }
}
