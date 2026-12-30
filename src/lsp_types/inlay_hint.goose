// helix-lsp-types/src/inlay_hint.rs
namespace lsp;

import lsp.position_cache;
import core.graphemes;

struct Inlay {
    pos: i64, a: i64, b: i64, server: i64,
    view: i64 = -1, kind: i64 = 0, left: bool = false, right: bool = false, original: i64 = 0,
}
root struct Inlays {
    labels: u8[>..] = [],
    items: Inlay[>..] = [],
}

fn remove_hints(hints: Inlays&, server: i64, view: i64 = -1) {
    var count = 0;
    var at = 0;
    for hint in hints.items {
        if (server < 0 || hint.server == server) && (view < 0 || hint.view == view) { continue; }
        var keep = hint;
        keep.a = at;
        let size = hint.b - hint.a;
        if at != hint.a { hints.labels[at..at + size].move_from(hints.labels[hint.a..hint.b]); }
        at += size;
        keep.b = at;
        hints.items[count] = keep;
        count++;
    }
    hints.items.pop_n(hints.items.len - count);
    hints.labels.resize(at, 0);
}

fn inlay_hints(doc: Document, result: json::WireNode?, server: i64, out: Inlays&, limit: i64 = 0) {
    remove_hints(out, server);
    append_inlay_hints(doc, result, server, out, limit);
}

fn append_inlay_hints(doc: Document, result: json::WireNode?, server: i64, out: Inlays&, limit: i64) {
    var item .= rpc::first(result);
    var cursor = PositionCursor {};
    while item {
        append_inlay(doc, item, server, out, limit, cursor);
        item .= item.next;
    }
}

fn append_inlay(doc: Document, item: json::WireNode?, server: i64, out: Inlays&, limit: i64, cursor: PositionCursor&) {
    let pos = cached_position(doc, read_position(json::member(item, "position")), cursor);
    if pos >= 0 {
        let start = out.labels.len;
        let left = rpc::boolean(item, "paddingLeft");
        let right = rpc::boolean(item, "paddingRight");
        if left { out.labels.push(' '); }
        var text: u8[>..] = [];
        let label .= json::member(item, "label");
        if rpc::array(label) {
            var chunk .= rpc::first(label);
            while chunk {
                text.append(rpc::string(chunk, "value"));
                chunk .= chunk.next;
            }
        } else { text.append(rpc::text(label)); }
        var usable = text.len;
        if limit > 0 {
            var width = 0;
            var p = 0;
            while p < text.len {
                let end = hx::next_grapheme(text, p);
                width += hx::grapheme_width(text, p, width, 4, end);
                if width > limit { usable = p; break; }
                p = end;
            }
        }
        out.labels.append(text[..usable]);
        if usable < text.len { out.labels.append("…"); }
        if right { out.labels.push(' '); }
        let kind = rpc::integer(item, "kind");
        out.items.push(Inlay { pos: hx::floor_grapheme(doc.text, pos), a: start, b: out.labels.len,
                              server: server, kind: if kind == 1 || kind == 2 { kind } else { 0 },
                              left: left, right: right, original: pos, .. });
    }
}
