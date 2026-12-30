// helix-lsp-types/src/document_diagnostic.rs
namespace lsp;

import lsp.lib;
import core.diagnostic;

fn diagnostics(items: json::Node?, doc: Document, path: const u8[:], server: i64, identifier: const u8[:],
               out: diagnostic::Diagnostics&, maximum: i64 = 4, unchanged: const u8[:] = "") {
    var fresh = diagnostic::Diagnostics {};
    var item .= rpc::first(items);
    while item {
        let level = rpc::integer(item, "severity");
        let source = rpc::string(item, "source");
        if (level > maximum && level <= 4) || diagnostic::includes(unchanged, source) {
            item .= item.next;
            continue;
        }
        let range = read_range(json::member(item, "range"));
        let selected = lsp_range_to_range(doc, range);
        if selected.anchor >= 0 {
            let a = selected.anchor;
            let b = selected.head;
            var d = diagnostic::Diagnostic {
                start: a, end: b, line: range.start.line, last_line: range.end.line,
                starts_at_word: a != b && hx::char_is_word(hx::char_at(doc.text, a)),
                ends_at_word: a != b && hx::char_is_word(hx::char_before(doc.text, b)),
                zero_width: a == b,
                level: if level >= 1 && level <= 4 { level } else { 2 },
                level_present: level >= 1 && level <= 4,
                server: server, identifier: diagnostic::store(fresh, identifier),
                path: diagnostic::store(fresh, path),
                message: diagnostic::store(fresh, rpc::string(item, "message")),
                source: diagnostic::store(fresh, source),
                ..
            };
            var tag .= rpc::first(json::member(item, "tags"));
            while tag {
                if rpc::number(tag) == 1 { d.unnecessary = true; }
                if rpc::number(tag) == 2 { d.deprecated = true; }
                tag .= tag.next;
            }
            let code .= json::member(item, "code");
            if rpc::nonnull(code) {
                let p = fresh.data.len;
                rpc::value(fresh.data, code);
                d.code = diagnostic::Field { p, fresh.data.len };
            }
            let data .= json::member(item, "data");
            if rpc::nonnull(data) {
                let p = fresh.data.len;
                rpc::value(fresh.data, data);
                d.data = diagnostic::Field { p, fresh.data.len };
            }
            fresh.entries.push(d);
        }
        item .= item.next;
    }
    diagnostic::replace_provider(out, path, server, identifier, fresh, unchanged);
}

fn diagnostic_to_lsp_diagnostic(out: u8[>..]&, doc: Document,
                                entries: const diagnostic::Diagnostics&, d: diagnostic::Diagnostic) {
    out.append("{\"range\":");
    write_range(out, range_to_lsp_range(doc, hx::range(d.start, d.end)));
    format(out, ",\"severity\":", d.level, ",\"message\":");
    json::format_string(out, diagnostic::field(entries, d.message));
    if d.source.a < d.source.b {
        out.append(",\"source\":");
        json::format_string(out, diagnostic::field(entries, d.source));
    }
    if d.code.a < d.code.b { format(out, ",\"code\":", diagnostic::field(entries, d.code)); }
    if d.data.a < d.data.b { format(out, ",\"data\":", diagnostic::field(entries, d.data)); }
    if d.unnecessary || d.deprecated {
        out.append(",\"tags\":[");
        if d.unnecessary { out.push('1'); }
        if d.unnecessary && d.deprecated { out.push(','); }
        if d.deprecated { out.push('2'); }
        out.push(']');
    }
    out.push('}');
}
