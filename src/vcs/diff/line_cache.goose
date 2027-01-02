// helix-vcs/src/diff/line_cache.rs
namespace vcs;

import core.diff;

let MAX_DIFF_LINES = 64 * 65535;
let MAX_DIFF_BYTES = MAX_DIFF_LINES * 128;

// InternedRopeLines::is_too_large for one side.
fn is_too_large(text: const u8[:]) -> bool {
    if text.len > MAX_DIFF_BYTES || text.len < MAX_DIFF_LINES { return text.len > MAX_DIFF_BYTES; }
    var count = 1;
    var at = hx::next_lf(text, 0);
    while at < text.len { count++; at = hx::next_lf(text, at + 1); }
    count > MAX_DIFF_LINES
}

// Offsets remain valid across growth. Reuse the base's line index between
// edits and intern the two sets of lines together for collision-free equality.
fn index_base(base: const u8[:], cache: i64[>..]&) -> bool {
    cache.clear();
    return base.len <= MAX_DIFF_BYTES && diff::index_lines(base, cache, MAX_DIFF_LINES);
}

fn index_document(doc: const u8[:], offsets: i64[>..]&) -> bool {
    return doc.len <= MAX_DIFF_BYTES && diff::index_lines(doc, offsets, MAX_DIFF_LINES);
}
