// helix-lsp-types/src/color.rs
namespace lsp;

import lsp.lib;

struct DocumentColor { start: i64, end: i64, r: f64, g: f64, b: f64, a: f64, server: i64 }

fn clear_colors(out: DocumentColor[>..]&, server: i64) {
    var count = 0;
    for color in out {
        if color.server == server { continue; }
        out[count] = color;
        count++;
    }
    out.pop_n(out.len - count);
}

fn document_colors(doc: Document, body: json::Node?, server: i64, out: DocumentColor[>..]&) {
    clear_colors(out, server);
    var item .= rpc::first(body);
    while item {
        let span = lsp_range_to_range(doc, read_range(json::member(item, "range")));
        let color .= json::member(item, "color");
        let r, red = json::as_f64(json::member(color, "red"));
        let g, green = json::as_f64(json::member(color, "green"));
        let b, blue = json::as_f64(json::member(color, "blue"));
        let a, alpha = json::as_f64(json::member(color, "alpha"));
        if span.anchor >= 0 && span.head > span.anchor && red && green && blue && alpha &&
           r >= 0.0 && r <= 1.0 && g >= 0.0 && g <= 1.0 && b >= 0.0 && b <= 1.0 && a >= 0.0 && a <= 1.0 {
            out.push(DocumentColor { span.anchor, span.head, r, g, b, a, server });
        }
        item .= item.next;
    }
}
