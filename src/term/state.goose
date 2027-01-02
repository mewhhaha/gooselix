// A headless snapshot uses the same directed byte gaps as the editor.
namespace editor;
import os;
import json;
import core.syntax;
import view.document;
import view.encoding;
import view.editor;

// JSON escaping can increase the output size sixfold. The writer
// escapes individual bytes, so a UTF-8 scalar can straddle two chunks.
fn snapshot_json(e: const Editor&, out: u8[>..]&, stream: bool = false) {
    out.append("{\"text\":\"");
    var pos = 0;
    while pos < active_text(e).len {
        let end = min(pos+32768, active_text(e).len);
        json::format_escaped(out, active_text(e)[pos..end]);
        if stream && out.len >= 32768 { write_stdout(out); out.clear(); }
        pos = end;
    }
    out.push('"');
    out.append(",\"selections\":[");
    for r, i in e.ranges {
        if i > 0 { out.push(','); }
        format(out, "[", r.anchor, ",", r.head, "]");
        if stream && out.len >= 32768 { write_stdout(out); out.clear(); }
    }
    format(out, "],\"index\":", e.primary, ",\"mode\":");
    json::format_string(out, mode_name(e.mode));
    out.append(",\"file\":");
    var label: u8[>..] = [];
    encoding::append_lossy(e.docs[e.doc].path, label);
    json::format_string(out, label);
    out.append(",\"language\":");
    json::format_string(out, syntax::language_name(e.docs[e.doc].language));
    out.append(",\"modified\":");
    json::format_bool(out, dirty(e));
    out.append(",\"status\":");
    label.clear();
    encoding::append_lossy(e.status, label);
    json::format_string(out, label);
    out.append(",\"error\":");
    json::format_bool(out, e.error);
    var buffers = 0;
    var active = 0;
    for doc, i in e.docs {
        if !doc.active { continue; }
        if i == e.doc { active = buffers; }
        buffers += 1;
    }
    format(out, ",\"buffers\":", buffers, ",\"buffer_index\":", active);
    format(out, ",\"views\":", e.tree.count, ",\"register\":", e.register, ",\"pending\":");
    json::format_string(out, if e.pending == keys::Waiting.None { "" }
                            else { keys::command_name(keys::Command.Wait { e.pending }) });
    out.append("}\n");
}
