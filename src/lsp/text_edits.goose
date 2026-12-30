namespace lsp;

import lsp.position_cache;
import core.diff;

// helix-lsp/src/lib.rs::generate_transaction_from_edits sorts by the
// requested LSP position before converting to document offsets. Different
// out-of-bounds positions may clamp to the same gap. Equal positions keep
// their server order, including multiple insertions at that gap.
fn generate_transaction_from_edits(doc: Document, edits: const TextEdit[:],
                                   changes: diff::Change[>..]&, data: u8[>..]&) {
    assert(changes.len == 0 && data.len == 0);
    fn precedes(i: i64, j: i64) -> bool {
        let a = edits[i].range.start;
        let b = edits[j].range.start;
        if a.line != b.line { return a.line < b.line; }
        if a.character != b.character { return a.character < b.character; }
        i < j
    }
    var order: u32[>..] = [];
    for i in 1..edits.len {
        if precedes(i, i - 1) {
            for j in edits.len { order.push(j as u32); }
            sort(order) { a, b => precedes(a as i64, b as i64) };
            break;
        }
    }
    var cursor = PositionCursor {};
    var last = 0;
    for i in edits.len {
        let edit = edits[if order.len == 0 { i } else { order[i] as i64 }];
        let start = cached_position(doc, edit.range.start, cursor);
        if start < last { continue; }
        let end = cached_position(doc, edit.range.end, cursor);
        if end < start { continue; }
        let a = data.len;
        data.append(edit.new_text);
        if edits.len == 1 && start == 0 && end == doc.text.len {
            var minimal: diff::Change[>..] = [];
            diff::compare_ropes(doc.text, data, minimal);
            changes.append(minimal);
            return;
        }
        // Earlier ranges win on overlapping edits (Helix #15514).
        changes.push(diff::Change { start, end, a, data.len });
        last = end;
    }
}
