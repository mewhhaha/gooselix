namespace tui;

import std;
import view.graphics;

// Port of helix-core/doc_formatter.rs's bounded checkpoint cache. A
// checkpoint starts a complete visual row, after word-boundary lookahead.
// Inline text can change independently of the document revision. Retain
// an annotated checkpoint only while its exact layout is still available.
const WRAP_INTERVAL = 1024;
const WRAP_LINES = 16;
const WRAP_POINTS = 256;
struct WrapPoint {
    byte: i64 = 0, part: i64 = 0, hint: i64 = -1, retained: i64 = 0,
    // Furthest byte inspected when choosing any preceding row break.
    through: i64 = 0,
}
struct WrapIndex {
    revision: i64 = -1, start: i64 = 0, end: i64 = 0,
    geometry: WrapGeometry = WrapGeometry {},
    count: i64 = 0, interval: i64 = WRAP_INTERVAL, used: i64 = 0,
}
var wrap_clock = 0;
var wrap_entries: WrapIndex[WRAP_LINES] = [WrapIndex {}; WRAP_LINES];
var wrap_points: WrapPoint[WRAP_LINES*WRAP_POINTS] = [WrapPoint {}; WRAP_LINES*WRAP_POINTS];

// A row can wrap before the last word it inspected. Keep a checkpoint
// only if that lookahead and its following grapheme are unchanged. Leave
// one extra byte for a possible CRLF at the edit. The logical line end
// is filled in on demand, even after several edits without a redraw.
fn advance_wraps(first: i64, old_revision: i64, new_revision: i64) {
    if old_revision < 0 || new_revision < 0 || wrap_clock == 0 { return; }
    for &entry,i in wrap_entries {
        if entry.revision != old_revision || entry.geometry.hints != 0 || entry.start >= first { continue; }
        entry.revision = new_revision;
        if entry.end >= 0 && entry.end + 1 < first { continue; }
        entry.end = -1;
        let base = i * WRAP_POINTS;
        while entry.count > 1 && wrap_points[base + entry.count - 1].through >= first - 1 {
            entry.count--;
        }
        if entry.count == 1 { entry.interval = WRAP_INTERVAL; }
    }
}

fn wrap_index(revision: i64, start: i64, end: i64, geometry: WrapGeometry, hint: i64) -> i64 {
    wrap_clock += 1;
    var oldest = 0;
    for &entry,i in wrap_entries {
        if entry.revision == revision && entry.start == start && (entry.end == end || entry.end < 0) &&
           entry.geometry == geometry {
            entry.end = end;
            entry.used = wrap_clock;
            return i;
        }
        if entry.used < wrap_entries[oldest].used { oldest = i; }
    }
    wrap_entries[oldest] = WrapIndex { revision: revision, start: start, end: end, geometry: geometry,
                                       count: 1, used: wrap_clock, .. };
    wrap_points[oldest*WRAP_POINTS] = WrapPoint { byte: start, hint: if geometry.hints > 0 { hint } else { -1 }, .. };
    oldest
}

fn wrap_start(index: i64, byte: i64, part: i64, radius: i64) -> WrapPoint {
    let base = index*WRAP_POINTS;
    var low = 0;
    var high = wrap_entries[index].count;
    while low < high {
        let mid = low+(high-low)/2;
        let p = wrap_points[base+mid];
        if (part >= 0 && p.part <= part) || (part < 0 && p.byte <= byte) { low = mid+1; }
        else { high = mid; }
    }
    var at = max(0,low-1);
    let cutoff = wrap_points[base+at].part-radius;
    while at > 0 && wrap_points[base+at].part > cutoff { at -= 1; }
    wrap_points[base+at]
}

fn record_wrap(index: i64, byte: i64, part: i64, hint: i64, retained: i64, through: i64) {
    let row .= wrap_entries[index];
    let base = index*WRAP_POINTS;
    let prev = wrap_points[base+row.count-1];
    let next = if row.geometry.hints > 0 { hint } else { -1 };
    if byte-prev.byte+next-prev.hint < row.interval { return; }
    if row.count == WRAP_POINTS {
        // Preserve checkpoints all the way back to column zero, increasing
        // their spacing instead of dropping the beginning of a long line.
        row.count /= 2;
        for i in row.count { wrap_points[base+i] = wrap_points[base+i*2]; }
        row.interval *= 2;
    }
    wrap_points[base+row.count] = WrapPoint { byte: byte, part: part, hint: next, retained: retained, through: through };
    row.count += 1;
}
