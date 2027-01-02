// The included ranges of a parse, and where they differ from those of an
// earlier one. From Tree-sitter's get_changed_ranges.c, see
// LICENSE-tree-sitter.
namespace sitter;

import std;
import tree_sitter.length;
import tree_sitter.subtree;

fn add_range(ranges: Range[>..]&, start: Length, end: Length) {
    if ranges.len > 0 {
        let last .= ranges[ranges.len-1];
        if start.bytes <= last.end_byte {
            last.end_byte = end.bytes;
            last.end = extent(end);
            return;
        }
    }
    if start.bytes < end.bytes {
        ranges.push(Range { start_byte: start.bytes, end_byte: end.bytes, start: extent(start), end: extent(end) });
    }
}

// `ranges` are ordered, and those before `first` end before `start`.
fn ranges_intersect(ranges: const Range[:], first: i64, start: u32, end: u32) -> bool {
    for range in ranges[first..] {
        if range.end_byte > start { return range.start_byte < end; }
    }
    false
}

// The next place where a list of ranges begins or ends.
fn next_boundary(ranges: const Range[:], index: i64, inside: bool) -> Length {
    if index >= ranges.len { return max_length(); }
    let range .= ranges[index];
    if inside { length_at(range.end_byte, range.end) } else { length_at(range.start_byte, range.start) }
}

// Append the text that only one of the two lists covers.
fn range_differences(old: const Range[:], fresh: const Range[:], differences: Range[>..]&) {
    var old_index = 0;
    var new_index = 0;
    var at = Length {};
    var in_old = false;
    var in_new = false;
    while old_index < old.len || new_index < fresh.len {
        let next_old = next_boundary(old, old_index, in_old);
        let next_new = next_boundary(fresh, new_index, in_new);
        let next = if next_new.bytes <= next_old.bytes { next_new } else { next_old };
        if in_old != in_new { add_range(differences, at, next); }
        if next_old.bytes == next.bytes {
            if in_old { old_index += 1; }
            in_old = !in_old;
        }
        if next_new.bytes == next.bytes {
            if in_new { new_index += 1; }
            in_new = !in_new;
        }
        at = next;
    }
}
