// helix-lsp-types/src/lib.rs. Positions are protocol code units, not editor bytes.
namespace lsp;

import lsp.jsonrpc;
import lsp_types.request;
import lsp_types.notification;
import lsp_types.error_codes;

enum OffsetEncoding { Utf8, Utf16, Utf32 }
struct Position { line: i64 = 0, character: i64 = 0 }
struct Range { start: Position, end: Position }
struct Location { uri: const u8[:], range: Range }
struct TextEdit { range: Range, new_text: const u8[:] }

fn offset_encoding(name: const u8[:]) -> OffsetEncoding {
    if name == "utf-8" { return OffsetEncoding.Utf8; }
    if name == "utf-32" { return OffsetEncoding.Utf32; }
    OffsetEncoding.Utf16
}

fn read_position(n: json::WireNode?) -> Position {
    Position { rpc::number(rpc::field(n, "line", 0), -1), rpc::number(rpc::field(n, "character", 1), -1) }
}

fn read_range(n: json::WireNode?) -> Range {
    Range { read_position(rpc::field(n, "start", 0)), read_position(rpc::field(n, "end", 1)) }
}

fn read_location(n: json::WireNode?) -> Location {
    if json::member(n, "targetUri") != null {
        let range .= json::member(n, "targetRange");
        return Location { rpc::string(n, "targetUri"), read_range(if range != null { range }
                          else { json::member(n, "targetSelectionRange") }) };
    }
    Location { rpc::string(n, "uri"), read_range(json::member(n, "range")) }
}

fn write_position(out: u8[>..]&, pos: Position) {
    format(out, "{\"line\":", pos.line, ",\"character\":", pos.character, "}");
}

fn write_range(out: u8[>..]&, r: Range) {
    out.append("{\"start\":");
    write_position(out, r.start);
    out.append(",\"end\":");
    write_position(out, r.end);
    out.push('}');
}
