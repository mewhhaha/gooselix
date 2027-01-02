// Search from a document's directory to the first EditorConfig root.
// Closer files take precedence, including explicit "unset" properties.
namespace ec;

import os;
import core.editor_config;
import stdx.path;
import view.encoding;

fn lookup(filename: const u8[:]) -> Settings {
    var props = Properties {};
    if filename.len == 0 { return Settings {}; }
    var full: u8[>..] = [];
    if !path::canonicalize(filename, full) { return Settings {}; }
    var dir = path::parent(full);
    var candidate: u8[>..] = [];
    var source: u8[>..] = [];
    while true {
        candidate.clear();
        path::join(dir, ".editorconfig", candidate);
        source.clear();
        if path::regular(path::metadata(candidate)) && path::load(candidate, source) && encoding::valid_utf8(source) {
            let item, ok = properties(path::relative(full, dir), source);
            if ok {
                inherit(props, item);
                if item.root { break; }
            }
        }
        let parent = path::parent(dir);
        if parent == dir || parent == "." { break; }
        dir = parent;
    }
    return resolve(props);
}
