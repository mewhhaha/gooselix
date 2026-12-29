// helix-lsp-types/src/inlay_hint.rs
namespace lsp;

import lsp.lib;

struct Inlay { pos: i64, a: i64, b: i64, server: i64 }
root struct Inlays {
    labels: u8[>..] = [],
    items: Inlay[>..] = [],
}

fn remove_hints(hints: Inlays&, server: i64) {
    var count = 0;
    var at = 0;
    for hint in hints.items {
        if server < 0 || hint.server == server { continue; }
        let start = at;
        for i in hint.a..hint.b { hints.labels[at] = hints.labels[i]; at++; }
        hints.items[count] = Inlay { hint.pos, start, at, hint.server };
        count++;
    }
    hints.items.pop_n(hints.items.len - count);
    hints.labels.resize(at, 0);
}

fn inlay_hints(doc: Document, result: json::Node?, server: i64, out: Inlays&) {
    remove_hints(out, server);
    var item .= rpc::first(result);
    while item {
        let pos = lsp_pos_to_pos(doc, read_position(json::member(item, "position")));
        if pos >= 0 {
            let start = out.labels.len;
            if rpc::boolean(item, "paddingLeft") { out.labels.push(' '); }
            let label .= json::member(item, "label");
            if rpc::array(label) {
                var chunk .= rpc::first(label);
                while chunk {
                    out.labels.append(rpc::string(chunk, "value"));
                    chunk .= chunk.next;
                }
            } else { out.labels.append(rpc::text(label)); }
            if rpc::boolean(item, "paddingRight") { out.labels.push(' '); }
            out.items.push(Inlay { pos, start, out.labels.len, server });
        }
        item .= item.next;
    }
}
