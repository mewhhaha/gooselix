// A headless snapshot uses the same directed byte gaps as the editor.
namespace editor;
import os;
import json;
import core.syntax;
import view.document;
import view.editor;

fn snapshot_json(e: const Editor&, out: u8[>..]&) {
    out.append("{\"text\":");
    json::format_string(out,e.text);
    out.append(",\"selections\":[");
    for r,i in e.ranges {
        if i > 0 { out.push(','); }
        format(out,"[",r.anchor,",",r.head,"]");
    }
    format(out,"],\"index\":",e.primary,",\"mode\":");
    json::format_string(out,mode_name(e.mode));
    out.append(",\"file\":");
    json::format_string(out,e.docs[e.doc].path);
    out.append(",\"language\":");
    json::format_string(out,syntax::language_name(e.docs[e.doc].language));
    out.append(",\"modified\":");
    json::format_bool(out,dirty(e));
    out.append(",\"status\":");
    json::format_string(out,e.status);
    out.append(",\"error\":");
    json::format_bool(out,e.error);
    var buffers = 0;
    var active = 0;
    for doc,i in e.docs {
        if !doc.active { continue; }
        if i == e.doc { active = buffers; }
        buffers += 1;
    }
    format(out,",\"buffers\":",buffers,",\"buffer_index\":",active);
    format(out,",\"views\":",e.tree.count,",\"register\":",e.register,",\"pending\":");
    json::format_string(out,e.pending);
    out.append("}\n");
}
