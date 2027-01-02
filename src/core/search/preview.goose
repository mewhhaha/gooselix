// helix-core/src/selection.rs. Regex previews receive disjoint ordered
// selections. Coalesce each completed grapheme and store consecutive
// matches with the same width as a run until it is time to publish them.
namespace hx;

import std;
import core.search;
import core.graphemes;
import core.selection;

// Negative width references an original range by index. This retains
// direction, preferred column and row for keep, remove and empty splits.
struct PreviewRun { first: i64, width: i64, count: i64 = 1 }

fn retain_preview(runs: PreviewRun[>..]&, index: i64) {
    if runs.len > 0 {
        let last .= runs[runs.len-1];
        if last.width < 0 && last.first+last.count == index { last.count++; return; }
    }
    runs.push(PreviewRun { first: index, width: -1, .. });
}

// Zero-width splits can share their start with the following segment.
// Different matches may also lie in one grapheme. Only the last result
// can overlap the next one, even across a yield or a source boundary.
fn append_preview(text: const u8[:], boundaries: GraphemeBoundaryCursor&, r: Range,
                  runs: PreviewRun[>..]&) {
    var first, _ = boundary_bounds(text, boundaries, r.anchor);
    var past = r.head;
    if r.anchor == r.head { past = boundary_next(text, boundaries, r.head); }
    else { let _, end = boundary_bounds(text, boundaries, r.head); past = end; }
    if runs.len > 0 {
        let last = runs[runs.len-1];
        if last.width >= 0 {
            let end = last.first + last.width*last.count;
            let start = end-last.width;
            if first < end || first == start {
                if past <= end { return; }
                first = start;
                if last.count == 1 { runs.pop_n(1); }
                else { runs[runs.len-1].count--; }
            } else if first == end && past-first == last.width {
                runs[runs.len-1].count++;
                return;
            }
        }
    }
    runs.push(PreviewRun { first: first, width: past-first, .. });
}

fn preview_matches(text: const u8[:], source: const Range[:], runs: PreviewRun[>..]&,
                   state: SelectionScan&, boundaries: GraphemeBoundaryCursor&,
                   limit: i64, deadline_ns: i64) -> MatchProgress {
    scan_selection_ranges(text, source, state, limit, deadline_ns) { r, original =>
        if original >= 0 { retain_preview(runs, original); }
        else { append_preview(text, boundaries, r, runs); }
    }
}

fn publish_preview(source: const Range[:], runs: const PreviewRun[:], ranges: Range[>..]&) {
    ranges.clear();
    for run in runs {
        if run.width < 0 {
            ranges.append(source[run.first..run.first+run.count]);
        } else {
            var start = run.first;
            for _ in run.count {
                ranges.push(range(start, start+run.width));
                start += run.width;
            }
        }
    }
}
