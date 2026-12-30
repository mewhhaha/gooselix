// helix-vcs/src/diff/line_cache.rs
namespace vcs;

import core.diff;

let MAX_DIFF_LINES = 64 * 65535;
let MAX_DIFF_BYTES = MAX_DIFF_LINES * 128;

// Offsets remain valid across growth. Reuse the base's line index between
// edits and intern the two sets of lines together for collision-free equality.
fn index_base(base: const u8[:], cache: i64[>..]&) -> bool {
    cache.clear();
    return base.len <= MAX_DIFF_BYTES && diff::index_lines(base, cache, MAX_DIFF_LINES);
}

fn index_document(doc: const u8[:], offsets: i64[>..]&) -> bool {
    return doc.len <= MAX_DIFF_BYTES && diff::index_lines(doc, offsets, MAX_DIFF_LINES);
}
