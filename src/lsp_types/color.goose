// helix-lsp-types/src/color.rs and helix-term/src/handlers/document_colors.rs
namespace lsp;

import lsp.lib;

struct DocumentColor {
    start: i64, end: i64, r: f64, g: f64, b: f64, a: f64,
    server: i64, document: i64 = -1, priority: i64 = 0, order: i64 = 0,
}

fn clear_colors(out: DocumentColor[>..]&, server: i64, document: i64 = -1) {
    var count = 0;
    for color in out {
        if (server < 0 || color.server == server) && (document < 0 || color.document == document) { continue; }
        out[count] = color;
        count++;
    }
    out.pop_n(out.len - count);
}

fn document_colors(doc: Document, body: json::Node?, server: i64, out: DocumentColor[>..]&,
                   document: i64 = -1, priority: i64 = 0) {
    var item .= rpc::first(body);
    var order = 0;
    while item {
        let range = read_range(json::member(item, "range"));
        let span = lsp_range_to_range(doc, range);
        let color .= json::member(item, "color");
        let r, red = json::as_f64(json::member(color, "red"));
        let g, green = json::as_f64(json::member(color, "green"));
        let b, blue = json::as_f64(json::member(color, "blue"));
        let a, alpha = json::as_f64(json::member(color, "alpha"));
        // Most LSP commands accept clamped positions. A swatch must not
        // move onto a different token or split a scalar or surrogate pair.
        if span.anchor >= 0 && span.head > span.anchor && red && green && blue && alpha &&
           r >= 0.0 && r <= 1.0 && g >= 0.0 && g <= 1.0 && b >= 0.0 && b <= 1.0 && a >= 0.0 && a <= 1.0 &&
           pos_to_lsp_pos(doc, span.anchor) == range.start && pos_to_lsp_pos(doc, span.head) == range.end {
            out.push(DocumentColor { span.anchor, span.head, r, g, b, a, server, document, priority, order });
            order++;
        }
        item .= item.next;
    }
    if order == 0 { return; }
    // Server priority is independent of request completion order.
    sort(out) { a, b =>
        if a.document != b.document { a.document < b.document }
        else if a.start != b.start { a.start < b.start }
        else if a.priority != b.priority { a.priority < b.priority }
        else if a.end != b.end { a.end < b.end }
        else { a.order < b.order }
    };
}
