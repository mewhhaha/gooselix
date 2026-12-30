// helix-lsp-types/src/document_diagnostic.rs
namespace lsp;

import lsp.lib;
import core.diagnostic;

// Diagnostic ranges often share a very long line (generated source, minified
// JavaScript). Cache unit counts at absolute byte multiples inside each line.
// The two rows adjoining a newline cannot both own the same checkpoint.
// Counts are filled lazily, so short lines do not allocate a separate index.
root struct DiagnosticCursor {
    marks: u32[>..] = [],
    line: i64 = -1,
    last: i64 = 0,
    seen: i64 = 0,
}

let DIAGNOSTIC_STRIDE = 128;

fn diagnostic_position(doc: Document, pos: Position, cursor: DiagnosticCursor&) -> i64 {
    if doc.encoding == OffsetEncoding.Utf8 || pos.character < DIAGNOSTIC_STRIDE ||
       pos.line < 0 || pos.line >= indexed_lines(doc.starts) {
        return lsp_pos_to_pos(doc, pos);
    }
    let start = indexed_start(doc.text, doc.starts, pos.line);
    let end = line_end(doc, pos.line);
    // Each stored count excludes the current byte and includes a +1 bias
    // to distinguish initialized slots from holes in the sparse index.
    let first = start / DIAGNOSTIC_STRIDE + 1;
    var low = first;
    var high = min(cursor.marks.len, (end + DIAGNOSTIC_STRIDE - 1) / DIAGNOSTIC_STRIDE);
    while low < high {
        let mid = (low + high) / 2;
        let n = cursor.marks[mid] as i64;
        if n == 0 || n - 1 > pos.character { high = mid; }
        else { low = mid + 1; }
    }
    var a = if low == first { start } else { (low - 1) * DIAGNOSTIC_STRIDE };
    var seen = if low == first { 0 } else { (cursor.marks[low - 1] as i64) - 1 };
    if cursor.line == pos.line && cursor.last >= a && cursor.seen <= pos.character {
        a = cursor.last;
        seen = cursor.seen;
    }
    var checkpoint = low * DIAGNOSTIC_STRIDE;
    for i in a..end {
        if i == checkpoint {
            while cursor.marks.len <= low { cursor.marks.push(0); }
            cursor.marks[low] = (seen + 1) as u32;
            low++;
            checkpoint += DIAGNOSTIC_STRIDE;
        }
        let n = units(doc.text[i], doc.encoding);
        if n > 0 && seen + n > pos.character {
            cursor.line = pos.line;
            cursor.last = i;
            cursor.seen = seen;
            return i;
        }
        seen += n;
    }
    cursor.line = pos.line;
    cursor.last = end;
    cursor.seen = seen;
    end
}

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

// Keep one copy of the URI and identifier for each provider, regardless of
// the number of messages. An oversized provider leaves the previous list intact.
fn append_diagnostic(item: json::Node?, doc: Document, batch: DiagnosticBatch, cursor: DiagnosticCursor&,
                     fresh: diagnostic::Diagnostics&, unchanged: const u8[:] = "") -> bool {
    let level = rpc::integer(item, "severity");
    if level > batch.maximum && level <= 4 { return true; }
    let source = rpc::string(item, "source");
    if diagnostic::includes(unchanged, source) { return true; }
    let range = read_range(json::member(item, "range"));
    let start = diagnostic_position(doc, range.start, cursor);
    let b = diagnostic_position(doc, range.end, cursor);
    if start < 0 || b < 0 { return true; }
    let a = min(start, b);
    let message = rpc::string(item, "message");
    if fresh.entries.len >= unix::document_limit() / 192 ||
       fresh.data.len + message.len + source.len > unix::document_limit() { return false; }
    var d = diagnostic::Diagnostic {
        start: a, end: b, line: range.start.line, last_line: range.end.line,
        starts_at_word: a != b && hx::char_is_word(hx::char_at(doc.text, a)),
        ends_at_word: a != b && hx::char_is_word(hx::char_before(doc.text, b)),
        zero_width: a == b,
        level: if level >= 1 && level <= 4 { level } else { 2 },
        level_present: level >= 1 && level <= 4,
        server: batch.server, identifier: batch.identifier, path: batch.path,
        message: diagnostic::store(fresh, message), source: diagnostic::store(fresh, source),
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
    true
}

fn diagnostics(items: json::Node?, doc: Document, path: const u8[:], server: i64, identifier: const u8[:],
               out: diagnostic::Diagnostics&, maximum: i64 = 4, unchanged: const u8[:] = "") {
    var fresh = diagnostic::Diagnostics {};
    let batch = diagnostic_batch(fresh, path, identifier, server, maximum);
    var cursor = DiagnosticCursor {};
    var item .= rpc::first(items);
    while item {
        if !append_diagnostic(item, doc, batch, cursor, fresh, unchanged) { return; }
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
