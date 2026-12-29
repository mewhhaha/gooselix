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

fn index_document(base: const u8[:], cached: const i64[:], doc: const u8[:],
                  input: diff::Input&) -> bool {
    if base.len > MAX_DIFF_BYTES || doc.len > MAX_DIFF_BYTES ||
       cached.len < 2 || cached[cached.len - 1] != base.len { return false; }
    if !diff::index_lines(doc, input.after_offsets, MAX_DIFF_LINES) { return false; }
    input.before_offsets.clear();
    input.before_offsets.append(cached);
    var table = dictionary<const u8[:],i64> {};
    diff::intern_lines(table, base, cached, input.before);
    diff::intern_lines(table, doc, input.after_offsets, input.after);
    input.tokens = table.count;
    true
}
