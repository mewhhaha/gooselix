// Long wrap indicators stay with the configuration or language that
// owns them. Motion and wrap checkpoints only need their cell widths.
namespace tui;
import std;
import core.syntax.languages;
import core.graphemes;
import view.graphics;

struct MarkerMeasurement {
    language: i64 = -2,
    revision: i64 = -1,
    tab: i64 = 0,
    width: MarkerWidth = MarkerWidth {},
}

var measurements: MarkerMeasurement[8] = [MarkerMeasurement {};8];
var updated = 0;

// The first tab aligns everything after it to a tab stop. Only its
// width depends on the indentation retained on this particular row.
fn measure_marker(text: const u8[:], tab: i64) -> MarkerWidth {
    var p = 0;
    var col = 0;
    var first = -1;
    var skip = 0;
    while p < text.len && text[p] != '\n' && text[p] != '\r' {
        let after = hx::next_grapheme(text, p, true);
        let width = hx::grapheme_width(text, p, col, tab, after);
        if first < 0 && text[p] == '\t' { first = col; skip = width; }
        col += width;
        p = after;
    }
    MarkerWidth { fixed: col-skip, first_tab: first }
}

fn prepare_marker(opts: Options&, text: const u8[:], language: i64 = -1) {
    opts.wrap_indicator.clear();
    opts.marker_language = -1;
    opts.long_marker = MarkerWidth {};
    if text.len <= opts.wrap_indicator.cap {
        opts.wrap_indicator.append(text);
        return;
    }
    let revision = if language < 0 { opts.layout.revision } else { syntax::generation };
    opts.marker_language = language;
    for &entry in measurements {
        if entry.language == language && entry.revision == revision && entry.tab == opts.tab_width {
            opts.long_marker = entry.width;
            return;
        }
    }
    opts.long_marker = measure_marker(text, opts.tab_width);
    measurements[updated] = MarkerMeasurement {
        language: language, revision: revision, tab: opts.tab_width, width: opts.long_marker
    };
    updated = (updated+1)%measurements.len;
}

fn global_marker(opts: Options&, data: const u8[:]) {
    if layout_size(opts.layout, LAYOUT_MARKER) > 0 {
        prepare_marker(opts, layout_value(opts.layout, data, LAYOUT_MARKER, ""));
    }
}

fn indicator_text(opts: const Options&, data: const u8[:]) -> const u8[:] {
    if opts.long_marker.fixed < 0 { return opts.wrap_indicator; }
    if opts.marker_language >= 0 { return syntax::language(opts.marker_language).wrap_indicator; }
    layout_value(opts.layout, data, LAYOUT_MARKER, "")
}
