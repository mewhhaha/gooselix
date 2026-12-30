// helix-lsp-types/src/color.rs and helix-term/src/handlers/document_colors.rs
namespace lsp;

import lsp.position_cache;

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

fn before_color(a: DocumentColor, b: DocumentColor) -> bool {
    if a.document != b.document { return a.document < b.document; }
    if a.start != b.start { return a.start < b.start; }
    if a.priority != b.priority { return a.priority < b.priority; }
    if a.end != b.end { return a.end < b.end; }
    a.order < b.order
}

fn append_color(doc: Document, item: json::WireNode?, server: i64, document: i64,
                priority: i64, order: i64, cursor: PositionCursor&, out: DocumentColor[>..]&) {
    let range = read_range(json::member(item, "range"));
    let span = cached_range(doc, range, cursor, true);
    if span.anchor < 0 || span.head <= span.anchor { return; }
    let color .= json::member(item, "color");
    let r, red = json::as_f64(json::member(color, "red"));
    let g, green = json::as_f64(json::member(color, "green"));
    let b, blue = json::as_f64(json::member(color, "blue"));
    let a, alpha = json::as_f64(json::member(color, "alpha"));
    if red && green && blue && alpha && r >= 0.0 && r <= 1.0 && g >= 0.0 && g <= 1.0 &&
       b >= 0.0 && b <= 1.0 && a >= 0.0 && a <= 1.0 {
        out.push(DocumentColor { span.anchor, span.head, r, g, b, a, server, document, priority, order });
    }
}

fn document_colors(doc: Document, body: json::WireNode?, server: i64, out: DocumentColor[>..]&,
                   document: i64 = -1, priority: i64 = 0) {
    var cursor = PositionCursor {};
    var item .= rpc::first(body);
    let initial = out.len;
    while item {
        append_color(doc, item, server, document, priority, out.len - initial, cursor, out);
        item .= item.next;
    }
    if out.len > initial { sort(out) { a, b => before_color(a, b) }; }
}
