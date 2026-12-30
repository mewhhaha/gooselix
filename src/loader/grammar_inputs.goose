// helix-loader/src/grammar.rs grammar_inputs and build_stamp.
// Grammar workers share a directory but each owns its input list. The
// order of directory enumeration and temporary output paths must not
// affect the stamp.
namespace grammar;
import os;
import binary;
import stdx.path;
import stdx.fs;
import stdx.remove;
import stdx.wtime.digest;
import platform.process;
import platform.linux;

struct InputPath { start: i64, end: i64 }
root struct Inputs {
    names: u8[>..] = [],
    files: InputPath[>..] = [],
    dirs: InputPath[>..] = [],
    seen: path::Metadata[>..] = [],
}

fn input_name(inputs: Inputs&, name: const u8[:], directory: bool = false) {
    let item = InputPath { inputs.names.len,inputs.names.len+name.len };
    inputs.names.append(name);
    if directory { inputs.dirs.push(item); }
    else { inputs.files.push(item); }
}

// Resolve the actual directory before looking for a local dialect's
// shared headers. The configured path can itself go through a symlink.
fn actual_directory(name: const u8[:], out: u8[>..]&) -> bool {
    let fd = unix::hx_open(name,0x210000,0); // O_PATH | O_DIRECTORY
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    var link: u8[>..] = [];
    format(link,"/proc/self/fd/",fd);
    var dir: u8[4096] = [0;4096];
    let len = unix::hx_readlink(link,dir[..]);
    if len <= 0 || len >= dir.len || dir[0] != '/' { return false; }
    out.append(dir[..len]);
    return true;
}

fn shared_headers(inputs: Inputs&, src: const u8[:], root_dir: const u8[:]) {
    input_name(inputs,src,true);
    var dir = path::parent(src);
    var common: u8[>..] = [];
    while path::in_tree(dir,root_dir) {
        common.clear();
        path::join(dir,"common",common);
        if is_dir(common) { input_name(inputs,common,true); }
        if dir == root_dir { break; }
        dir = path::parent(dir);
    }
}

fn collect_inputs(inputs: Inputs&, driver: bool) -> bool {
    var dir: u8[>..] = [];
    var resolved: u8[>..] = [];
    var children: u8[..255][>..] = [];
    var name: u8[>..] = [];
    while inputs.dirs.len > 0 {
        let item = inputs.dirs.pop();
        dir.clear();
        dir.append(inputs.names[item.start..item.end]);
        let meta = path::metadata(dir);
        if !path::directory(meta) { return false; }
        var seen = false;
        for &old in inputs.seen { if path::same_file(meta,old) { seen = true; break; } }
        if seen { continue; }
        inputs.seen.push(meta);
        // Follow links to shared directories once. Use raw entry names,
        // including newlines, and retain the path used by the scanner.
        resolved.clear();
        if !path::resolve_target(dir,resolved) { return false; }
        children.clear();
        let ok = disk::every_entry(resolved,meta) { child =>
            var part: u8[..255] = "";
            part.append(child);
            children.push(part);
            true
        };
        if !ok { return false; }
        sort(children) { a,b => compare(a[..],b[..]) < 0 };
        for &child in children {
            name.clear();
            path::join(dir,child,name);
            let info = path::metadata(name);
            if path::directory(info) {
                input_name(inputs,name,true);
            } else if path::extension(child) == "h" || (driver && path::extension(child) == "c") {
                if !path::regular(info) { return false; }
                input_name(inputs,name);
            }
        }
    }
    true
}

fn stamp_field(data: u8[>..]&, value: const u8[:]) {
    binary::write_u64le(data,value.len as u64);
    data.append(value);
}

fn compiler_stamp(program: const u8[:], args: const u8[:], data: u8[>..]&) -> bool {
    var exe: u8[>..] = [];
    if !proc::which(program,exe) { print("Could not locate ",program); return false; }
    let meta = path::metadata(exe);
    if !path::regular(meta) { return false; }
    stamp_field(data,program);
    stamp_field(data,exe);
    binary::write_u64le(data,meta.size as u64);
    binary::write_u64le(data,meta.mtime as! u64);
    stamp_field(data,args);
    return true;
}

fn stamp_inputs(names: const u8[:], files: InputPath[>..]&, data: u8[>..]&) -> bool {
    sort(files) { a,b => path::component_order(names[a.start..a.end],names[b.start..b.end]) < 0 };
    var content: u8[>..] = [];
    for file,i in files {
        let name = names[file.start..file.end];
        if i > 0 && name == names[files[i-1].start..files[i-1].end] { continue; }
        let info = path::metadata(name);
        content.clear();
        if !path::regular(info) || !disk::read(name,info,content) {
            print("Cannot read grammar input ",name);
            return false;
        }
        stamp_field(data,name);
        wrt::sha256(content,data);
    }
    true
}

fn build_stamp(inputs: Inputs&, cc: const u8[:], cpp: const u8[:],
               bridge: const u8[:], out: u8[>..]&) -> bool {
    var data: u8[>..] = [];
    if !compiler_stamp("cc",cc,data) { return false; }
    if cpp.len > 0 && !compiler_stamp("c++",cpp,data) { return false; }
    stamp_field(data,bridge);
    for key in ["CPATH","C_INCLUDE_PATH","CPLUS_INCLUDE_PATH","LIBRARY_PATH",
                "SDKROOT","INCLUDE","LIB","CL","_CL_","LINK"] {
        var value: u8[>..] = [];
        if env(key,value) { stamp_field(data,key); stamp_field(data,value); }
    }
    if !collect_inputs(inputs,bridge.len > 0) || !stamp_inputs(inputs.names,inputs.files,data) { return false; }
    out.append("gooselix v2\n");
    wrt::sha256_hex(data,out);
    return true;
}
