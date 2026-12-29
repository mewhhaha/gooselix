// Incremental indexing for complete, revisioned buffers. Chunks need not
// align to UTF-8 boundaries because LF is the only byte counted.
namespace hx;
import std;
import core.line_ending;
import core.transaction;
import core.position;

fn shift_line_chunk(text: const u8[:], t: const Transaction&) -> bool {
    if t.edits.len != 1 || line_boundaries.len == 0 { return false; }
    let edit = t.edits[0];
    let i = min(chunk_at_byte(edit.start),line_boundaries.len-1);
    let prev = previous_boundary(line_boundaries,i);
    let end = line_boundaries[i];
    let n = end.past + t.offset - prev.past;
    if edit.end > end.past || n <= 0 || n > LINE_CHUNK*2 ||
       (n < LINE_CHUNK/2 && i+1 != line_boundaries.len) { return false; }

    let delta = count_newlines(text[prev.past..prev.past+n],n) - (end.rows-prev.rows);
    if t.offset != 0 || delta != 0 {
        for j in i..line_boundaries.len {
            line_boundaries[j].past += t.offset;
            line_boundaries[j].rows += delta;
        }
    }
    return true;
}

// Rebuild just the runs touched by a multi-edit. Edits are sorted in
// old coordinates by prepare(). An insertion at a boundary belongs to
// the following chunk, except for an insertion at EOF.
fn replace_line_chunks(text: const u8[:], t: const Transaction&) {
    var out: LineBoundary[>..] = [];
    var edit = 0;
    var shift = 0;
    var i = 0;
    while i < line_boundaries.len {
        let old = line_boundaries[i];
        let last = i+1 == line_boundaries.len;
        let before = previous_boundary(line_boundaries,i);
        let fresh = previous_boundary(out,out.len);
        if edit == t.edits.len || t.edits[edit].start > old.past ||
           (t.edits[edit].start == old.past && !last) {
            out.push(LineBoundary { past:old.past+shift,rows:fresh.rows+old.rows-before.rows });
            i += 1;
            continue;
        }
        var end = before.past;
        var past = old.past;
        while i < line_boundaries.len {
            past = line_boundaries[i].past;
            i += 1;
            while edit < t.edits.len {
                let op = t.edits[edit];
                if op.start > past || (op.start == past && i < line_boundaries.len) { break; }
                shift += (op.b-op.a)-(op.end-op.start);
                end = max(end,op.end);
                edit += 1;
            }
            if past >= end && past+shift-fresh.past >= LINE_CHUNK/2 { break; }
        }
        append_boundaries(out,text,past+shift);
    }
    line_boundaries.clear();
    line_boundaries.append(out);
}

// Call once after applying t to the text. A stale or absent cache means
// the edit is still valid, but the new revision needs a complete index.
fn update_lines(text: const u8[:], t: const Transaction&, old_revision: i64, new_revision: i64) {
    if !lines_indexed(text.len-t.offset,old_revision) || new_revision < 0 || line_boundaries.len == 0 {
        index_lines(text,new_revision);
        return;
    }
    if t.edits.len > 0 { invalidate_columns(t.edits[0].start,old_revision,new_revision); }
    if t.edits.len > 0 && !shift_line_chunk(text,t) { replace_line_chunks(text,t); }
    line_revision = new_revision;
    line_size = text.len;
}
