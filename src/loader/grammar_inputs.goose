// helix-loader/src/grammar.rs grammar_inputs and build_stamp.
// Grammar workers share a directory but each owns its input list. The
// order of directory enumeration and temporary output paths must not
// affect the stamp.
namespace grammar;
import os;
import binary;
import stdx.path;
import stdx.directory;
import stdx.file_digest;
import stdx.wtime.digest;
import platform.linux;

struct InputPath { start: i64, end: i64 }
root struct Inputs {
    names: u8[>..] = [],
    files: InputPath[>..] = [],
    dirs: InputPath[>..] = [],
    seen: path::Metadata[>..] = [],
}

fn input_name(inputs: Inputs&, name: const u8[:], directory: bool = false) {
    let item = InputPath { inputs.names.len, inputs.names.len+name.len };
    inputs.names.append(name);
    if directory { inputs.dirs.push(item); }
    else { inputs.files.push(item); }
}

fn shared_headers(inputs: Inputs&, src: const u8[:], root_dir: const u8[:]) {
    input_name(inputs, src, true);
    var dir = path::parent(src);
    var common: u8[>..] = [];
    while path::in_tree(dir, root_dir) {
        common.clear();
        path::join(dir, "common", common);
        if path::directory(common) { input_name(inputs, common, true); }
        if dir == root_dir { break; }
        dir = path::parent(dir);
    }
}

// What a scanner may include.
fn is_source(extension: const u8[:]) -> bool {
    for known in ["h", "hpp", "inc", "c", "cc", "cpp"] { if extension == known { return true; } }
    false
}

// One write per message keeps those of parallel workers apart.
fn unreadable(problem: u8[>..]&, name: const u8[:]) -> bool {
    format(problem, "Cannot read grammar input ", name);
    false
}

fn collect_inputs(inputs: Inputs&, problem: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    var resolved: u8[>..] = [];
    var children: u8[>..] = [];
    var name: u8[>..] = [];
    while inputs.dirs.len > 0 {
        let item = inputs.dirs.pop();
        dir.clear();
        dir.append(inputs.names[item.start..item.end]);
        let meta = path::metadata(dir);
        if !path::directory(meta) { return unreadable(problem, dir); }
        var seen = false;
        for &old in inputs.seen { if path::same_file(meta, old) { seen = true; break; } }
        if seen { continue; }
        inputs.seen.push(meta);
        // Follow links to shared directories once. Use raw entry names,
        // including newlines, and retain the path used by the scanner.
        resolved.clear();
        if !path::resolve_target(dir, resolved) { return unreadable(problem, dir); }
        children.clear();
        if !disk::sorted_entries(resolved, meta, children) { return unreadable(problem, dir); }
        for child in split(children, 0) {
            if child.len == 0 { continue; }
            name.clear();
            path::join(dir, child, name);
            let info = path::metadata(name);
            if path::directory(info) {
                input_name(inputs, name, true);
            } else if is_source(path::extension(child)) {
                if !path::regular(info) { return unreadable(problem, name); }
                input_name(inputs, name);
            }
        }
    }
    true
}

fn stamp_field(data: u8[>..]&, value: const u8[:]) {
    binary::write_u64le(data, value.len as u64);
    data.append(value);
}

// The program is the compiler, so another build of it compiles anew.
fn compiler_stamp(data: u8[>..]&) -> bool {
    let meta = path::metadata("/proc/self/exe");
    if !path::regular(meta) { return false; }
    binary::write_u64le(data, meta.size as u64);
    binary::write_u64le(data, meta.mtime as! u64);
    true
}

fn stamp_inputs(names: const u8[:], files: InputPath[>..]&, data: u8[>..]&, problem: u8[>..]&) -> bool {
    sort(files) { a, b => path::component_order(names[a.start..a.end], names[b.start..b.end]) < 0 };
    var unused: u8[>..] = [];
    for file, i in files {
        let name = names[file.start..file.end];
        if i > 0 && name == names[files[i-1].start..files[i-1].end] { continue; }
        var state = wrt::Sha256 {};
        if !disk::hash_file(state, name, false, false, unused) {
            return unreadable(problem, name);
        }
        stamp_field(data, name);
        wrt::sha256_finish(state, data);
    }
    true
}

fn build_stamp(inputs: Inputs&, out: u8[>..]&, problem: u8[>..]&) -> bool {
    var data: u8[>..] = [];
    if !compiler_stamp(data) { return unreadable(problem, "/proc/self/exe"); }
    if !collect_inputs(inputs, problem) || !stamp_inputs(inputs.names, inputs.files, data, problem) { return false; }
    out.append("gooselix v3\n");
    wrt::sha256_hex(data, out);
    return true;
}
