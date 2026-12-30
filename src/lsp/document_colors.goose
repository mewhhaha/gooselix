// helix-term/src/handlers/document_colors.rs. Positions are owned by the
// buffer, not the current view. Draw all swatches and leave compositing to
// the TUI so a theme change takes effect without a server round trip.
namespace svc;

import lsp.document_requests;
import lsp_types.color;
import core.transaction;

var colors: lsp::DocumentColor[>..] = [];

fn first_color(index: i64) -> i64 {
    var a = 0;
    var b = colors.len;
    while a < b {
        let p = (a + b) / 2;
        if colors[p].document < index { a = p + 1; }
        else { b = p; }
    }
    a
}

fn has_colors(index: i64) -> bool {
    if index < 0 || colors.len == 0 { return false; }
    let i = first_color(index);
    return i < colors.len && colors[i].document == index;
}

// Both inputs are in display order. Merge only the updated provider into
// the existing list so a small refresh need not sort other documents.
fn cache_colors(index: i64, server: i64, fresh: const lsp::DocumentColor[:]) {
    let limit = unix::document_limit() / 80;
    if colors.len + fresh.len > limit {
        var kept = 0;
        for color in colors { if color.document != index || color.server != server { kept++; } }
        if kept + fresh.len > limit { return; }
    }
    lsp::clear_colors(colors, server, index);
    var a = colors.len;
    var b = fresh.len;
    colors.append(fresh);
    if a == 0 || b == 0 { event::request_redraw(redraw); return; }
    while a > 0 && b > 0 {
        if lsp::before_color(fresh[b - 1], colors[a - 1]) {
            colors[a + b - 1] = colors[a - 1];
            a--;
        } else {
            colors[a + b - 1] = fresh[b - 1];
            b--;
        }
    }
    if b > 0 { colors[..b].copy_from(fresh[..b]); }
    event::request_redraw(redraw);
}

// Keep only swatches untouched by the current edit. Even insertion at
// either endpoint invalidates a token. An adjacent replacement does not.
fn map_colors(index: i64, old: const u8[:], transaction: const hx::Transaction&) {
    var keep = first_color(index);
    var from = keep;
    var cursor = 0;
    var mapping = hx::Mapping {};
    while from < colors.len && colors[from].document == index {
        var item = colors[from];
        from++;
        var affected = false;
        while cursor < transaction.edits.len {
            let edit = transaction.edits[cursor];
            let insertion = edit.start == edit.end;
            if edit.end < item.start || (edit.end == item.start && !insertion) {
                cursor++;
                continue;
            }
            affected = if insertion { edit.start <= item.end } else { edit.start < item.end };
            break;
        }
        if affected { continue; }
        item.start = hx::map_endpoint(old, transaction, mapping, item.start, hx::Assoc.After);
        var right = mapping;
        item.end = hx::map_endpoint(old, transaction, right, item.end, hx::Assoc.Before);
        colors[keep] = item;
        keep++;
    }
    if keep < from {
        let rest = colors.len - from;
        colors[keep..keep + rest].move_from(colors[from..]);
        colors.pop_n(from - keep);
    }
}
