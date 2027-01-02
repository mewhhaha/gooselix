// Port of helix-term/src/ui/picker/row_cache.rs. A formatted Goose row
// is the original UTF-8 label plus measured width and matching graphemes.
// Reuse those through cursor movement and reapply the live focus style.
namespace tui;
import std;
import core.fuzzy;
import tui.buffer;
import tui.text;

fn prepare_rows(cache: RowCache&, title: const u8[:], pattern: const u8[:],
                paths: bool, visible: i64, columns: i64 = 1) {
    // When the whole page cannot fit, a sequential repaint would evict
    // every entry just before reading it. Render that page directly.
    cache.enabled = title.len <= cache.title.cap && pattern.len <= cache.pattern.cap &&
                    visible*columns <= MAX_ROW_ENTRIES && columns >= 1;
    if !cache.enabled { return; }
    if title != cache.title || paths != cache.paths || columns != cache.columns {
        cache.entries.clear();
        cache.title.clear();
        cache.title.append(title);
        cache.paths = paths;
        cache.columns = columns;
    }
    if pattern != cache.pattern {
        cache.generation += 1;
        cache.pattern.clear();
        cache.pattern.append(pattern);
    }
}

// Only the first line of a cell is visible. See picker_lines.
fn cell_width(value: const u8[:]) -> i64 {
    let end = find(value, "\r");
    span_width(value[..if end < 0 { value.len } else { end }])
}

// One slot per absolute result index and column. The stream may reorder
// during a query, so always compare source text as well as coordinates.
fn measure_item(cache: RowCache&, item: i64, column: i64, value: const u8[:]) -> i64, i64 {
    if !cache.enabled || value.len > ROW_SOURCE_BYTES { return -1, cell_width(value); }
    cache.clock += 1;
    var replace = -1;
    // Every distinct item on a page maps to a distinct bucket. Adjacent
    // pages may alias; verify the full tag before reusing the fast lookup.
    let bucket = (item*cache.columns+column)%MAX_ROW_ENTRIES;
    let hint = cache.lookup[bucket];
    if hint < cache.entries.len {
        let known .= cache.entries[hint];
        if known.item == item && known.column == column {
            if known.source == value {
                known.used = cache.clock;
                return hint, known.width;
            }
            replace = hint;
        }
    }
    var oldest = 0;
    for &entry, i in cache.entries {
        if replace >= 0 { break; }
        if entry.item == item && entry.column == column {
            if entry.source == value {
                entry.used = cache.clock;
                cache.lookup[bucket] = i;
                return i, entry.width;
            }
            replace = i;
            break;
        }
        if entry.used < cache.entries[oldest].used { oldest = i; }
    }
    if replace < 0 {
        if cache.entries.len < MAX_ROW_ENTRIES {
            replace = cache.entries.len;
            cache.entries.push(RowCell { item: item, column: column, used: 0, width: 0, .. });
        } else { replace = oldest; }
    }
    cache.lookup[bucket] = replace;
    let entry .= cache.entries[replace];
    entry.item = item;
    entry.column = column;
    entry.used = cache.clock;
    entry.generation = -1;
    entry.source.clear();
    entry.source.append(value);
    entry.width = cell_width(value);
    return replace, entry.width;
}

fn row_matches(cache: RowCache&, slot: i64, matcher: fuzzy::Matcher&,
               value: const u8[:], out: i64[>..]&) {
    out.clear();
    if matcher.atoms.len == 0 { return; }
    if slot >= 0 && cache.entries[slot].generation == cache.generation {
        cache.hits += 1;
        out.append(cache.entries[slot].indices);
        return;
    }
    let _ = fuzzy::indices(matcher, value, out);
    if slot < 0 || out.len > cache.entries[slot].indices.cap { return; }
    let entry .= cache.entries[slot];
    entry.generation = cache.generation;
    entry.indices.clear();
    entry.indices.append(out);
}
