// helix-lsp-types/src/document_diagnostic.rs
namespace lsp;

import lsp.position_cache;
import lsp.lib;
import core.diagnostic;
import stdx.token_list;

struct DiagnosticBatch {
    path: diagnostic::Field,
    identifier: diagnostic::Field,
    server: i64,
    maximum: i64,
}

fn diagnostic_batch(fresh: diagnostic::Diagnostics&, path: const u8[:], identifier: const u8[:],
                    server: i64, maximum: i64) -> DiagnosticBatch {
    DiagnosticBatch { diagnostic::store(fresh, path), diagnostic::store(fresh, identifier), server, maximum }
}

struct PreparedTags {
    supplied: bool = false, values: const u8[:] = "",
    unnecessary: bool = false, deprecated: bool = false,
}

// Keep one copy of the URI and identifier for each provider, regardless of
// the number of messages. An oversized provider leaves the previous list intact.
fn append_diagnostic(item: json::WireNode?, doc: Document, batch: DiagnosticBatch, cursor: PositionCursor&,
                     fresh: diagnostic::Diagnostics&, partial: i64&, deadline_ns: i64,
                     unchanged: const u8[:] = "", wire_code: const u8[:] = "",
                     wire_data: const u8[:] = "", tags: PreparedTags = PreparedTags {}) -> diagnostic::Stored {
    let level = rpc::integer(item, "severity");
    if level > batch.maximum && level <= 4 { return diagnostic::Stored.Ready; }
    let source, present = json::as_string(json::member(item, "source"));
    if present && token_list::includes(unchanged, source) { return diagnostic::Stored.Ready; }
    let range = read_range(json::member(item, "range"));
    let start = cached_position(doc, range.start, cursor);
    let b = cached_position(doc, range.end, cursor);
    if start < 0 || b < 0 { return diagnostic::Stored.Ready; }
    let a = min(start, b);
    let message = rpc::string(item, "message");
    let code .= json::member(item, "code");
    let data .= json::member(item, "data");
    let encoded_code = if rpc::nonnull(code) { wire_code } else { "" };
    let encoded_data = if rpc::nonnull(data) { wire_data } else { "" };
    if partial < 0 { partial = fresh.data.len; }
    var at = partial;
    if fresh.entries.len >= unix::document_limit() / 192 ||
       at + message.len + source.len + encoded_code.len + encoded_data.len + tags.values.len > unix::document_limit() {
        return diagnostic::Stored.Overflow;
    }
    var d = diagnostic::Diagnostic {
        start: a, end: b, line: range.start.line, last_line: range.end.line,
        starts_at_word: a != b && hx::char_is_word(hx::char_at(doc.text, a)),
        ends_at_word: a != b && hx::char_is_word(hx::char_before(doc.text, b)),
        zero_width: a == b, column: range.start.character,
        level: if level >= 1 && level <= 4 { level } else { 2 },
        level_present: level >= 1 && level <= 4,
        server: batch.server, identifier: batch.identifier, source_present: present, path: batch.path,
        ..
    };
    if !diagnostic::store_until(fresh, message, at, d.message, deadline_ns) ||
       !diagnostic::store_until(fresh, source, at, d.source, deadline_ns) ||
       !diagnostic::store_until(fresh, encoded_code, at, d.code, deadline_ns) ||
       !diagnostic::store_until(fresh, encoded_data, at, d.data, deadline_ns) {
        return diagnostic::Stored.Pending;
    }
    // Rendering uses the two flags. A code action also needs the
    // recognized tags in their original order, including duplicates.
    if tags.supplied {
        if !diagnostic::store_until(fresh, tags.values, at, d.tags, deadline_ns) {
            return diagnostic::Stored.Pending;
        }
        d.unnecessary = tags.unnecessary;
        d.deprecated = tags.deprecated;
    } else {
        let first_tag = fresh.data.len;
        var tag .= rpc::first(json::member(item, "tags"));
        while tag {
            let kind = rpc::number(tag);
            if kind == 1 || kind == 2 {
                if fresh.data.len == unix::document_limit() { return diagnostic::Stored.Overflow; }
                fresh.data.push(kind as u8);
                if kind == 1 { d.unnecessary = true; } else { d.deprecated = true; }
            }
            tag .= tag.next;
        }
        d.tags = diagnostic::Field { first_tag, fresh.data.len };
    }
    partial = -1;
    // A small synchronous report has no wire offsets. Keep its original
    // serialization path, including when restoring a stored report.
    if encoded_code.len == 0 && rpc::nonnull(code) {
        let p = fresh.data.len;
        rpc::value(fresh.data, code);
        d.code = diagnostic::Field { p, fresh.data.len };
    }
    if encoded_data.len == 0 && rpc::nonnull(data) {
        let p = fresh.data.len;
        rpc::value(fresh.data, data);
        d.data = diagnostic::Field { p, fresh.data.len };
    }
    fresh.entries.push(d);
    diagnostic::Stored.Ready
}

fn diagnostics(items: json::WireNode?, doc: Document, path: const u8[:], server: i64, identifier: const u8[:],
               out: diagnostic::Diagnostics&, maximum: i64 = 4, unchanged: const u8[:] = "") {
    var fresh = diagnostic::Diagnostics {};
    let batch = diagnostic_batch(fresh, path, identifier, server, maximum);
    var cursor = PositionCursor {};
    var item .= rpc::first(items);
    while item {
        var partial = -1;
        if append_diagnostic(item, doc, batch, cursor, fresh, partial, -1, unchanged) != diagnostic::Stored.Ready {
            return;
        }
        item .= item.next;
    }
    diagnostic::replace_provider(out, path, server, identifier, fresh, unchanged);
}

fn diagnostic_to_lsp_diagnostic(out: u8[>..]&, doc: Document,
                                entries: const diagnostic::Diagnostics&, d: diagnostic::Diagnostic) {
    var cursor = PositionCursor {};
    diagnostic_to_lsp_diagnostic(out, doc, entries, d, cursor);
}

fn diagnostic_to_lsp_diagnostic(out: u8[>..]&, doc: Document,
                                entries: const diagnostic::Diagnostics&, d: diagnostic::Diagnostic,
                                cursor: PositionCursor&) {
    let a = cached_protocol_position(doc, min(d.start, d.end), cursor);
    let b = cached_protocol_position(doc, max(d.start, d.end), cursor);
    out.append("{\"range\":");
    write_range(out, Range { a, b });
    if d.level_present { format(out, ",\"severity\":", d.level); }
    out.append(",\"message\":");
    rpc::write_string(out, diagnostic::field(entries, d.message));
    if d.source_present {
        out.append(",\"source\":");
        rpc::write_string(out, diagnostic::field(entries, d.source));
    }
    if d.code.a < d.code.b { format(out, ",\"code\":", diagnostic::field(entries, d.code)); }
    if d.data.a < d.data.b { format(out, ",\"data\":", diagnostic::field(entries, d.data)); }
    if d.tags.a < d.tags.b {
        out.append(",\"tags\":[");
        for tag, i in diagnostic::field(entries, d.tags) {
            if i > 0 { out.push(','); }
            out.push('0' + tag);
        }
        out.push(']');
    }
    out.push('}');
}
