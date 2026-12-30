// Port of helix-loader/src/grammar.rs. Grammar sources are executable code.
// The workspace must have a current trust record to supply native sources,
// even when the editor accepts local configuration without prompting.
namespace grammar;
import os;
import stdx.path;
import stdx.token_list;
import loader.toml_tree;
import loader.toml_value;
import loader.language_config;
import loader.workspace_trust;
import loader.grammar_inputs;
import loader.runtime;
import stdx.wtime.digest;
import platform.process;
import platform.linux;

let DEFAULTS: const u8[:] = embed_file("../../languages.toml");
let BRIDGE: const u8[:] = embed_file("../core/syntax/bridge.c");
const EXECUTABLE = "gooselix-tree-sitter-8";
const EDIT_EXECUTABLE = "gooselix-tree-sitter-7";
const CAPTURE_EXECUTABLE = "gooselix-tree-sitter-6";
const POSITION_EXECUTABLE = "gooselix-tree-sitter-5";
const PARENT_EXECUTABLE = "gooselix-tree-sitter-4";
const PREVIOUS_EXECUTABLE = "gooselix-tree-sitter-3";
const LEGACY_EXECUTABLE = "gooselix-tree-sitter-2";
// Match the exact tree-house-bindings version in Helix's Cargo.lock. Its
// vendor/ directory holds the C implementation used by the source editor.
const BINDINGS = "tree-house-bindings-0.3.2";
const ARCHIVE = "https://static.crates.io/crates/tree-house-bindings/tree-house-bindings-0.3.2.crate";
const DIGEST = "6f5d0eed0db98578618e598b8f6f413f7c172bade1f12f8242d71c38dd5deb0f";

// Linux allows 255 bytes per component. Leave room for the .so suffix.
const MAX_NAME = 252;

struct Source {
    name: u8[..MAX_NAME] = "",
    remote: u8[..1024] = "",
    rev: u8[..128] = "",
    subpath: u8[..512] = "",
    is_local: bool = false,
    local: u8[..4096] = "",
}

root struct Plan {
    grammars: Source[>..] = [],
    selection: u8[>..] = [],
    only: bool = false,
}

fn identifier(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > MAX_NAME || name[0] == '.' || name[0] == '-' { return false; }
    for ch in name {
        if !ascii::is_alnum(ch) && ch != '-' && ch != '_' && ch != '+' && ch != '.' { return false; }
    }
    true
}

fn member(filter: const u8[:], name: const u8[:]) -> bool {
    for item in split(filter,',') {
        if trim(item) == name { return true; }
    }
    false
}

fn selected(plan: const Plan&, name: const u8[:], filter: const u8[:]) -> bool {
    if filter.len > 0 { return member(filter,name); }
    var at = 0;
    while at < plan.selection.len {
        if token_list::next(plan.selection,at) == name { return plan.only; }
    }
    return !plan.only;
}

fn insert(plan: Plan&, source: const Source&) -> bool {
    if !identifier(source.name) { return false; }
    if source.is_local && (source.remote.len != 0 || source.rev.len != 0 || source.subpath.len != 0) { return false; }
    if !source.is_local {
        if source.remote.len == 0 || source.rev.len == 0 || source.remote[0] == '-' ||
           source.rev[0] == '-' || starts_with(source.subpath,"/") { return false; }
        for part in split(source.subpath,'/') { if part == ".." { return false; } }
    }
    for &entry in plan.grammars {
        if entry.name == source.name { entry = source; return true; }
    }
    plan.grammars.push(source);
    true
}

fn selection_list(plan: Plan&, t: const toml::Tree&, list: i64) -> bool {
    plan.selection.clear();
    if !toml::is_array(t,list) { return false; }
    var i = toml::first(t,list);
    while i >= 0 {
        // Filter entries are comparison keys. Only validated Source
        // identifiers may be used for native library and checkout paths.
        if !toml::is_string(t,i) { return false; }
        token_list::add(plan.selection,toml::text(t,i));
        i = t.entries[i].next;
    }
    true
}

// GrammarSelection is untagged. After merging arrays from all layers,
// the source editor accepts the first complete variant in declaration
// order. An ill-typed "only" can still leave a valid "except".
fn selection(plan: Plan&, t: const toml::Tree&, id: i64) -> bool {
    if id < 0 { return true; }
    plan.only = selection_list(plan,t,toml::member(t,id,"only"));
    return plan.only || selection_list(plan,t,toml::member(t,id,"except"));
}

fn read_source(t: const toml::Tree&, id: i64, entry: Source&) -> bool {
    if !toml::record(t,id,2,"name source") { return false; }
    let name = toml::text(t,toml::field(t,id,"name",0));
    if !identifier(name) { return false; }
    entry.name.append(name);
    let source = toml::field(t,id,"source",1);
    if !toml::is_table(t,source) { return false; }
    // GrammarSource is also untagged. A string path selects Local even
    // when other keys are present. An empty path is a local source too.
    // Fetch skips it, and build reports the failed directory lookup.
    let local = toml::member(t,source,"path");
    if toml::is_string(t,local) {
        let path = toml::text(t,local);
        if path.len > entry.local.cap || contains(path,0) { return false; }
        entry.is_local = true;
        entry.local.append(path);
        return true;
    }
    let remote = toml::text(t,source,"git");
    let rev = toml::text(t,source,"rev");
    let subpath = toml::member(t,source,"subpath");
    if remote.len > entry.remote.cap || rev.len > entry.rev.cap || contains(remote,0) || contains(rev,0) { return false; }
    entry.remote.append(remote);
    entry.rev.append(rev);
    if subpath >= 0 {
        let path = toml::text(t,subpath);
        if !toml::is_string(t,subpath) || path.len > entry.subpath.cap || contains(path,0) { return false; }
        entry.subpath.append(path);
    }
    true
}

fn configure(plan: Plan&, t: const toml::Tree&) -> bool {
    plan.grammars.clear();
    plan.selection.clear();
    plan.only = false;
    if !selection(plan,t,toml::member(t,0,"use-grammars")) { return false; }
    let grammars = toml::member(t,0,"grammar");
    if !toml::is_array(t,grammars) { return false; }
    var i = toml::first(t,grammars);
    while i >= 0 {
        var entry = Source {};
        if !read_source(t,i,entry) || !insert(plan,entry) { return false; }
        i = t.entries[i].next;
    }
    true
}

fn settings(plan: Plan&) -> bool {
    var tree = toml::Tree {};
    if toml::document(tree,DEFAULTS) < 0 { return false; }
    var err: u8[>..] = [];
    var files: u8[>..] = [];
    langconfig::user_paths(files);
    for file in split(files,0) {
        if file.len == 0 { continue; }
        var text: u8[>..] = [];
        if !read_file(file,text) || !langconfig::add(tree,text,err) { return false; }
    }
    // Parse the bytes that were checked against the trust record. A
    // workspace path must not be re-opened between approval and parsing.
    var cwd: u8[>..] = [];
    var root: u8[>..] = [];
    var local: u8[>..] = [];
    if !path::working_dir(cwd) { return false; }
    path::workspace(cwd,root);
    path::join(root,".helix/languages.toml",local);
    if path::regular(path::metadata(local)) {
        var project = trust::Files { want_languages:true, .. };
        if trust::snapshot_status(root,project) == trust::Status.Trusted {
            if !langconfig::add(tree,project.languages,err) { return false; }
        } else {
            print("Note: workspace `",local,"` was skipped because the workspace is not trusted. Run ",
                  "`:workspace-trust` from an interactive helix session in this workspace to opt in.");
        }
    }
    return configure(plan,tree);
}

fn command(program: const u8[:], args: const u8[:], dir: const u8[:], data: const u8[:],
           out: u8[>..]&) -> bool {
    var err: u8[>..] = [];
    let status = proc::run(program,args,dir,data,out,err);
    if status == 0 { return true; }
    print(program," failed (",status,") ",trim(err));
    false
}

fn execute(program: const u8[:], args: const u8[:], dir: const u8[:], data: const u8[:] = "") -> bool {
    var out: u8[>..] = [];
    return command(program,args,dir,data,out);
}

fn fetch_bindings(dir: const u8[:]) -> bool {
    var source: u8[>..] = [];
    format(source,dir,"/",BINDINGS,"/vendor/src/lib.c");
    if file_exists(source) { return true; }
    var bytes: u8[>..] = [];
    var args: u8[>..] = [];
    format(args,"-q\0-fsSL\0--retry\0",2,"\0",ARCHIVE);
    if !command("curl",args,dir,"",bytes) { return false; }
    var digest: u8[>..] = [];
    wrt::sha256_hex(bytes,digest);
    if digest != DIGEST {
        print("Tree-sitter source checksum mismatch");
        return false;
    }
    args.clear();
    format(args,"-xzf\0-\0",BINDINGS,"/vendor");
    return execute("tar",args,dir,bytes);
}

fn fetch(source: const Source&, dir: const u8[:]) -> bool {
    if !path::mkdir_all(dir) { return false; }
    let raw = source.rev[..];
    var hex = raw.len == 64;
    for b in raw {
        if !ascii::is_digit(b) && !(b >= 'a' && b <= 'f') && !(b >= 'A' && b <= 'F') {
            hex = false;
            break;
        }
    }
    let sha256 = starts_with(raw,"sha256:") || hex;
    let rev = if starts_with(raw,"sha256:") { raw[7..] }
        else if starts_with(raw,"sha1:") { raw[5..] } else { raw };
    if rev.len == 0 || rev[0] == '-' { return false; }
    var git: u8[>..] = [];
    path::join(dir,".git",git);
    if is_dir(git) {
        var head: u8[>..] = [];
        if proc::run("git","rev-parse\0HEAD",dir,"",head) == 0 && trim(head) == rev { return true; }
    } else {
        let flags = if sha256 { "init\0--quiet\0--object-format=sha256" } else { "init\0--quiet" };
        if !execute("git",flags,dir) { return false; }
    }
    var args: u8[>..] = [];
    format(args,"fetch\0--quiet\0--no-tags\0--depth=1\0--\0",source.remote,"\0",rev);
    return execute("git",args,dir) && execute("git","checkout\0--quiet\0--detach\0FETCH_HEAD",dir);
}

fn temporary(name: const u8[:]) -> u8[>..] {
    var tmp: u8[>..] = [];
    format(tmp,path::parent(name),"/.gooselix-",unix::hx_pid(),".",clock_ns(),".tmp");
    return tmp;
}

fn current_build(output: const u8[:], stamp_path: const u8[:], expected: const u8[:]) -> bool {
    var old: u8[>..] = [];
    return file_exists(output) && read_file(stamp_path,old) && old == expected;
}

// A fresh output needs no write access. Otherwise use the same per-library
// lock and stamp paths as helix-loader. A second caller may have already
// finished its build by the time the lock becomes available.
fn prepare_build(output: const u8[:], base: const u8[:], stamp: const u8[:],
                 stamp_path: u8[>..]&) -> i64,bool {
    format(stamp_path,base,".stamp");
    if current_build(output,stamp_path,stamp) { return -1,true; }
    var name: u8[>..] = [];
    format(name,base,".build-lock");
    // O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK. The host adds
    // O_CLOEXEC. The advisory flock itself is blocking.
    let fd = unix::hx_open(name,0x20841,438);
    if fd < 0 { return -1,false; }
    if !path::regular(path::descriptor(fd)) { let _ = unix::hx_close(fd); return -1,false; }
    var rc = unix::hx_lock(fd,2);
    while rc == -4 { rc = unix::hx_lock(fd,2); }
    if rc < 0 || current_build(output,stamp_path,stamp) {
        let _ = unix::hx_close(fd);
        return -1,rc == 0;
    }
    return fd,true;
}

// Compile to a private file. Only invalidate the old stamp after a
// successful link, before replacing the output. An interrupted publish
// then forces the next caller to rebuild rather than trusting stale data.
fn publish_build(tmp: const u8[:], output: const u8[:], stamp_path: const u8[:],
                 stamp: const u8[:]) -> bool {
    let rc = unix::hx_unlink(stamp_path);
    if (rc < 0 && rc != -2) || !rename_file(tmp,output) {
        let _ = delete_file(tmp);
        return false;
    }
    return write_file_atomic(stamp_path,stamp);
}

fn compile_driver(src: const u8[:], dest: const u8[:]) -> bool {
    var dir: u8[>..] = [];
    format(dir,src,"/",BINDINGS,"/vendor");
    if !is_dir(dir) { print("Run -g fetch to install the parser runtime first"); return false; }
    var driver: u8[>..] = [];
    path::join(dest,EXECUTABLE,driver);
    var base: u8[>..] = [];
    format(base,dest,"/.",EXECUTABLE);
    var args: u8[>..] = [];
    format(args,"-std=c11\0-O2\0-D_DEFAULT_SOURCE\0-D_POSIX_C_SOURCE=200809L\0",
        "-Isrc\0-Iinclude\0src/lib.c\0-x\0c\0-\0-ldl\0-o\0");
    var inputs = Inputs {};
    input_name(inputs,dir,true);
    var stamp: u8[>..] = [];
    if !build_stamp(inputs,args,"",BRIDGE,stamp) { return false; }
    var stamp_path: u8[>..] = [];
    let lock,ready = prepare_build(driver,base,stamp,stamp_path);
    if lock < 0 { return ready; }
    defer { let _ = unix::hx_close(lock); }
    let temp = temporary(driver);
    args.append(temp);
    if !execute("cc",args,dir,BRIDGE) { let _ = delete_file(temp); return false; }
    return publish_build(temp,driver,stamp_path,stamp);
}

fn build(source: const Source&, dir: const u8[:], dest: const u8[:]) -> bool {
    var src: u8[>..] = [];
    path::join(dir,source.subpath,src);
    if src[src.len-1] != '/' { src.push('/'); }
    src.append("src");
    var parser: u8[>..] = [];
    path::join(src,"parser.c",parser);
    if !file_exists(parser) { print("Missing ",parser,". Run -g fetch first"); return false; }
    var lib: u8[>..] = [];
    format(lib,dest,"/",source.name,".so");
    var base: u8[>..] = [];
    // A valid shared object filename may leave no room for a lock
    // suffix or the temporary filename used for atomic stamp replacement.
    if source.name.len > 192 {
        format(base,dest,"/.gooselix-");
        wrt::sha256_hex(source.name,base);
    } else { path::join(dest,source.name,base); }
    var inputs = Inputs {};
    input_name(inputs,parser);
    // A local path may already point at the dialect subdirectory.
    let header_root = if source.is_local { path::parent(dir) } else { dir };
    shared_headers(inputs,src,header_root);
    var args: u8[>..] = [];
    format(args,"-fPIC\0-shared\0-O2\0-std=c11\0-I\0",src,
        "\0-Wl,-z,relro,-z,now\0",parser);
    var cpp: u8[>..] = [];
    for name in ["scanner.c","scanner.cc","scanner.cpp"] {
        var scanner: u8[>..] = [];
        path::join(src,name,scanner);
        if !file_exists(scanner) { continue; }
        input_name(inputs,scanner);
        if name == "scanner.c" { args.push(0); args.append(scanner); }
        else {
            format(cpp,"-fPIC\0-O2\0-fno-exceptions\0-std=c++14\0-I\0",src,
                "\0-c\0",scanner,"\0-o\0");
        }
        break;
    }
    var stamp: u8[>..] = [];
    if !build_stamp(inputs,args,cpp,"",stamp) { return false; }
    var stamp_path: u8[>..] = [];
    let lock,ready = prepare_build(lib,base,stamp,stamp_path);
    if lock < 0 { return ready; }
    defer { let _ = unix::hx_close(lock); }
    let tmp = temporary(lib);
    var object: u8[>..] = [];
    if cpp.len > 0 {
        format(object,tmp,".o");
        cpp.append(object);
        if !execute("c++",cpp,dir) { let _ = delete_file(object); return false; }
        format(args,"\0",object,"\0-lstdc++");
    }
    format(args,"\0-o\0",tmp);
    let ok = execute("cc",args,dir);
    if cpp.len > 0 { let _ = delete_file(object); }
    if !ok { let _ = delete_file(tmp); return false; }
    return publish_build(tmp,lib,stamp_path,stamp);
}

fn run_one(action: const u8[:], source: const Source&, sources: const u8[:], dest: const u8[:]) -> bool {
    var cwd: u8[>..] = [];
    if source.is_local {
        // GrammarSource::Local uses std::fs::canonicalize directly.
        // Tildes are literal and ".." follows the previous component,
        // which may itself be a symlink.
        if !path::physical(source.local,cwd,true) { return false; }
    } else { path::join(sources,source.name,cwd); }
    return if action == "fetch" { fetch(source,cwd) } else { build(source,cwd,dest) };
}

// Each worker reads its own copy-on-write snapshot of the plan. Compilers
// only write to their grammar's output and use process-specific temporary
// names. The parent collects exit codes by PID, even after strict failures.
struct Job { pid: i64, grammar: i64 }

fn run_parallel(action: const u8[:], plan: const Plan&, filter: const u8[:],
                sources: const u8[:], dest: const u8[:], jobs: i64) -> i64, i64 {
    var active: Job[..32] = [];
    var total = 0;
    var failed = 0;
    var next = 0;
    while next < plan.grammars.len || active.len > 0 {
        while next < plan.grammars.len && active.len < jobs {
            let i = next;
            next += 1;
            let source .= plan.grammars[i];
            if action == "fetch" && source.is_local { continue; }
            if !selected(plan,source.name,filter) { continue; }
            total += 1;
            print(action," ",source.name);
            flush_stdout();
            var fd: i32[1] = [-1];
            let pid = if jobs > 1 { unix::hx_writer_start(fd[..]) } else { -1 };
            if pid == 0 {
                // Grammar commands run before editor services start. Keep
                // wtime's preopened directories for read_file and stat.
                let _ = unix::hx_close(fd[0]);
                let ok = run_one(action,source,sources,dest);
                flush_stdout();
                unix::hx_writer_exit(if ok { 0 } else { 1 });
                abort("grammar worker did not exit");
            } else if pid > 0 {
                let _ = unix::hx_close(fd[0]);
                active.push(Job { pid:pid, grammar:i });
            } else if !run_one(action,source,sources,dest) {
                print(action," failed for ",source.name);
                failed += 1;
            }
        }
        let count = active.len;
        var keep = 0;
        for job in active {
            let code = unix::hx_wait(job.pid,if count == 1 { 1 } else { 0 });
            if code == -11 || code == -4 {
                active[keep] = job;
                keep += 1;
            } else if code != 0 {
                print(action," failed for ",plan.grammars[job.grammar].name);
                failed += 1;
            }
        }
        active.pop_n(count-keep);
        if count > 1 && count == keep { sleep_ms(2); }
    }
    return total,failed;
}

fn run(action: const u8[:], languages: const u8[:] = "", strict: bool = true) -> bool {
    if action != "fetch" && action != "build" { print("Expected fetch or build"); return false; }
    var dir: u8[>..] = [];
    var jobs = 4;
    var setting: u8[>..] = [];
    if env("GOOSELIX_GRAMMAR_JOBS",setting) && setting.len > 0 {
        let n,ok = parse_int(setting,10);
        if !ok || n < 1 || n > 32 { print("Expected GOOSELIX_GRAMMAR_JOBS between 1 and 32"); return false; }
        jobs = n;
    }
    var git: u8[>..] = [];
    if !proc::which("git",git) { print("Git is required for grammar commands"); return false; }
    if !runtime::installation(dir) { print("Cannot locate runtime directory"); return false; }
    dir.append("/grammars");
    var sources: u8[>..] = [];
    path::join(dir,"sources",sources);
    if !path::mkdir_all(sources) { print("Cannot create ",sources); return false; }
    var plan = Plan {};
    if !settings(plan) { print("Invalid grammar configuration"); return false; }
    var filter: u8[>..] = [];
    if languages.len > 0 { filter.append(languages); }
    else { let _ = env("GOOSELIX_GRAMMARS",filter); }
    for item in split(filter,',') {
        if trim(item).len == 0 { continue; }
        var found = false;
        for &source in plan.grammars { if source.name == trim(item) { found = true; break; } }
        if !found { print("Unknown grammar ",item); return false; }
    }
    if action == "fetch" {
        if !fetch_bindings(sources) { return false; }
    } else if !compile_driver(sources,dir) { return false; }
    let total,failed = run_parallel(action,plan,filter,sources,dir,jobs);
    print(total - failed,"/",total," grammars ready");
    return !strict || failed == 0;
}
