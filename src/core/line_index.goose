// Incremental indexing for complete, revisioned buffers. Chunks need not
// align to UTF-8 boundaries because LF is the only byte counted.
namespace hx;
import std;
import core.line_ending;
import core.transaction;
import core.position;

struct ChunkShift {
    first: i64,
    bytes: i64,
    rows: i64,
}

fn adjust_chunks(first: i64, past: i64, bytes: i64, rows: i64) {
    if bytes == 0 && rows == 0 { return; }
    for i in first..past {
        line_boundaries[i].past += bytes;
        line_boundaries[i].rows += rows;
    }
}

// One or more edits inside the same chunk need only one newline count.
// Moving the origin keeps an insert at either edge constant time after
// finding the chunk, independent of the number of intervening lines.
fn shift_one_chunk(text: const u8[:], t: const Transaction&, i: i64) -> bool {
    let prev = before_chunk(i);
    let end = line_boundary(i);
    let n = end.past + t.offset - prev.past;
    if n <= 0 || n > LINE_CHUNK*2 || (n < LINE_CHUNK/2 && i+1 != line_boundaries.len) { return false; }
    let rows = count_newlines(text[prev.past..prev.past+n],n) - (end.rows-prev.rows);
    if i < line_boundaries.len-i {
        line_origin.past += t.offset;
        line_origin.rows += rows;
        adjust_chunks(0,i,-t.offset,-rows);
    } else { adjust_chunks(i,line_boundaries.len,t.offset,rows); }
    true
}

// Prepare the cumulative displacement after each affected chunk without
// touching the live index. Keep the longest intervening run stationary.
// Cross-chunk replacements, rebalancing and large batches use the general
// rebuild below, which still reuses unchanged chunks' line counts.
fn shift_line_chunks(text: const u8[:], t: const Transaction&) -> bool {
    let count = line_boundaries.len;
    if count == 0 || t.edits.len == 0 { return false; }
    var i = min(chunk_at_byte(t.edits[0].start),count-1);
    if t.edits[t.edits.len-1].end <= line_boundary(i).past { return shift_one_chunk(text,t,i); }
    var runs: ChunkShift[..128] = [];
    var edit = 0;
    var bytes = 0;
    var rows = 0;
    var first = 0;
    var longest = 0;
    var anchor = ChunkShift { 0,0,0 };
    while edit < t.edits.len {
        if runs.len == runs.cap { return false; }
        let prev = before_chunk(i);
        let end = line_boundary(i);
        let start = prev.past+bytes;
        if i-first > longest {
            anchor = ChunkShift { first, bytes, rows };
            longest = i-first;
        }
        while edit < t.edits.len {
            let op = t.edits[edit];
            if op.start >= end.past && i+1 < count { break; }
            if op.end > end.past { return false; }
            bytes += (op.b-op.a)-(op.end-op.start);
            edit++;
        }
        let past = end.past+bytes;
        let n = past-start;
        if n <= 0 || n > LINE_CHUNK*2 || (n < LINE_CHUNK/2 && i+1 != count) { return false; }
        rows += count_newlines(text[start..past],n)-(end.rows-prev.rows);
        first = i;
        runs.push(ChunkShift { first, bytes, rows });
        if edit < t.edits.len { i = min(chunk_at_byte(t.edits[edit].start),count-1); }
    }
    if count-first > longest { anchor = runs[runs.len-1]; }
    line_origin.past += anchor.bytes;
    line_origin.rows += anchor.rows;
    adjust_chunks(0,runs[0].first,-anchor.bytes,-anchor.rows);
    for run,j in runs {
        let past = if j+1 < runs.len { runs[j+1].first } else { count };
        adjust_chunks(run.first,past,run.bytes-anchor.bytes,run.rows-anchor.rows);
    }
    true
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
        let old = line_boundary(i);
        let last = i+1 == line_boundaries.len;
        let before = before_chunk(i);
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
            past = line_boundary(i).past;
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
    line_origin = LineBoundary {};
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
    if t.edits.len > 0 && !shift_line_chunks(text,t) { replace_line_chunks(text,t); }
    line_revision = new_revision;
    line_size = text.len;
}
