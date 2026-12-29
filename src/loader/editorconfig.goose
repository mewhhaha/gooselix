// Search from a document's directory to the first EditorConfig root.
// Closer files take precedence, including explicit "unset" properties.
namespace ec;

import os;
import core.editor_config;
import stdx.path;
import view.document;
import view.encoding;

fn lookup(filename: const u8[:]) -> Properties {
    var props = Properties {};
    if filename.len == 0 { return props; }
    var full: u8[>..] = [];
    if !path::canonicalize(filename,full) { return props; }
    var dir = path::parent(full);
    var candidate: u8[>..] = [];
    var source: u8[>..] = [];
    while true {
        candidate.clear();
        path::join(dir,".editorconfig",candidate);
        source.clear();
        if path::regular(path::metadata(candidate)) && read_file(candidate,source) && encoding::valid_utf8(source) {
            let item,ok = properties(path::relative(full,dir),source);
            if ok {
                inherit(props,item);
                if item.root { break; }
            }
        }
        let parent = path::parent(dir);
        if parent == dir || parent == "." { break; }
        dir = parent;
    }
    return props;
}

fn apply_properties(doc: editor::Document&, props: Properties) {
    let indent,tabs = indent_settings(props);
    if indent >= 0 { doc.indent = indent; }
    if tabs > 0 { doc.tab_width = tabs; }
    if props.values[LINE_ENDING] >= 0 { doc.crlf = props.values[LINE_ENDING] == 1; }
    if props.values[TRIM] >= 0 { doc.trim_trailing = props.values[TRIM]; }
    if props.values[FINAL_NEWLINE] >= 0 { doc.insert_final_newline = props.values[FINAL_NEWLINE]; }
    if props.values[LINE_LENGTH] > 0 { doc.text_width = props.values[LINE_LENGTH]; }
    if props.values[CHARSET] >= 0 && !doc.bom {
        doc.encoding.clear();
        doc.encoding.append(ENCODINGS[props.values[CHARSET]]);
    }
}

fn apply(doc: editor::Document&) {
    apply_properties(doc,lookup(doc.path));
}
