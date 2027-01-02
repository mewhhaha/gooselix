// xtask/src/helpers.rs.
namespace xtask;
import os;
import stdx.directory;
import stdx.path;
import stdx.fs;
import view.encoding;
import xtask.path;

let FEATURES = ["highlights", "textobjects", "indents", "tags", "rainbows"];

// Use the editor's file reader for paths supplied on the command line.
// The OS resolves parent components after following directory symlinks.
fn read_source(file: const u8[:], text: u8[>..]&) -> bool {
    let meta = path::metadata(file);
    if !path::regular(meta) || !disk::read(file, meta, text) {
        print("Could not read ", file);
        return false;
    }
    if !encoding::valid_utf8(text) {
        print(file, ": stream did not contain valid UTF-8");
        return false;
    }
    true
}

// Traverse without following directory symlinks. Each item is relative
// to the base directory so a result's first component is its language ID.
fn files(base: const u8[:], filename: const u8[:], out: u8[>..]&) -> bool {
    var dirs: u8[>..] = [];
    dirs.push(0);
    var at = 0;
    while at < dirs.len {
        let end = at + find(dirs[at..], "\0");
        var relative: u8[>..] = [];
        relative.append(dirs[at..end]);
        at = end+1;
        var dir: u8[>..] = [];
        path::join(base, relative, dir);
        var names: u8[>..] = [];
        if !disk::sorted_entries(dir, names) { return false; }
        for name in split(names, 0) {
            if name.len == 0 { continue; }
            var file: u8[>..] = [];
            path::join(dir, name, file);
            let meta = path::metadata(file, false);
            if (meta.mode & 0xf000) == 0x4000 {
                format(dirs, relative, name, "/\0");
            } else if path::regular(meta) && (filename.len == 0 || filename == name) {
                format(out, relative, name, "\0");
            }
        }
    }
    true
}

fn has_feature(files: const u8[:], language: const u8[:], kind: const u8[:]) -> bool {
    var filename: u8[>..] = [];
    format(filename, kind, ".scm");
    for name in split(files, 0) {
        if starts_with(name, language) && name.len > language.len && name[language.len] == '/' &&
           path::basename(name) == filename { return true; }
    }
    false
}

fn selected(name: const u8[:]) -> bool {
    if arg_count() <= 2 { return true; }
    var value: u8[>..] = [];
    for i in 2..arg_count() {
        value.clear();
        arg(i, value);
        if name == value { return true; }
    }
    false
}
