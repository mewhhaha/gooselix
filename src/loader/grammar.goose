// Port of helix-loader/src/grammar.rs. Grammar sources are executable code.
// The workspace must have a current trust record to supply native sources,
// even when the editor accepts local configuration without prompting.
namespace grammar;
import os;
import stdx.path;
import stdx.token_list;
import loader.toml;
import loader.workspace_trust;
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

struct Source {
    name: u8[..64] = "",
    remote: u8[..1024] = "",
    rev: u8[..128] = "",
    subpath: u8[..512] = "",
    local: u8[..4096] = "",
}

root struct Plan {
    grammars: Source[>..] = [],
    selection: u8[>..] = [],
    only: bool = false,
}

fn identifier(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 64 || name[0] == '.' || name[0] == '-' { return false; }
    for ch in name {
        if !ascii::is_alnum(ch) && ch != '-' && ch != '_' && ch != '+' && ch != '.' { return false; }
    }
    true
}

fn configuration(out: u8[>..]&) -> bool {
    if env("XDG_CONFIG_HOME",out) && out.len > 0 && out[0] == '/' { return true; }
    out.clear();
    if !env("HOME",out) || out.len == 0 || out[0] != '/' { return false; }
    out.append("/.config");
    true
}

fn runtime(out: u8[>..]&) -> bool {
    for name in ["GOOSELIX_RUNTIME","HELIX_RUNTIME"] {
        var dir: u8[>..] = [];
        if env(name,dir) && dir.len > 0 { return path::canonicalize(dir,out); }
    }
    if !configuration(out) { return false; }
    out.append("/gooselix/runtime");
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
    if source.local.len > 0 && (source.remote.len != 0 || source.rev.len != 0 || source.subpath.len != 0) { return false; }
    if source.local.len == 0 {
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

// The source editor merges use-grammars arrays across config layers.
// Its untagged GrammarSelection checks "only" before "except".
fn selection(plan: Plan&, raw: const u8[:], only: bool) -> bool {
    if raw.len < 2 || raw[0] != '[' || raw[raw.len-1] != ']' { return false; }
    let body = raw[1..raw.len-1];
    if only && !plan.only { plan.selection.clear(); plan.only = true; }
    var name: u8[>..] = [];
    var pos = toml::skip(body,0);
    while pos < body.len {
        let end = toml::value_end(body,pos,true);
        if end <= pos || (body[pos] != '"' && body[pos] != '\'') { return false; }
        name.clear();
        // Filter entries are names to compare, including arbitrary
        // language IDs in --health. Paths only use validated sources.
        if !toml::decode(body[pos..end],name) { return false; }
        if only == plan.only { token_list::add(plan.selection,name); }
        pos = toml::advance(body,end);
        if pos < 0 { return false; }
    }
    true
}

fn configure(plan: Plan&, text: const u8[:]) -> bool {
    var r = toml::Reader {};
    var entry = Source {};
    var in_grammar = false;
    var value: u8[>..] = [];
    while toml::next(text,r) {
        if r.header {
            if in_grammar && r.section != "grammar.source" {
                if !insert(plan,entry) { return false; }
                entry = Source {};
                in_grammar = false;
            }
            if r.section == "grammar" {
                if !r.list { return false; }
                in_grammar = true;
            }
            if r.section == "grammar.source" && (!in_grammar || r.list) { return false; }
            if r.section == "use-grammars" && r.list { return false; }
            continue;
        }
        let raw = text[r.start..r.end];
        if r.section == "" && r.key == "use-grammars" {
            let only = toml::field(raw,"only");
            let except = toml::field(raw,"except");
            if only.len == 0 && except.len == 0 { return false; }
            if only.len > 0 && !selection(plan,only,true) { return false; }
            if except.len > 0 && !selection(plan,except,false) { return false; }
            continue;
        }
        if r.section == "use-grammars" || (r.section.len == 0 && starts_with(r.key,"use-grammars.")) {
            let option = if r.section.len > 0 { r.key[..] } else { r.key[13..] };
            if (option != "only" && option != "except") || !selection(plan,raw,option == "only") { return false; }
            continue;
        }
        if !in_grammar { continue; }
        if r.section == "grammar" && r.key == "name" {
            if raw[0] != '"' && raw[0] != '\'' { return false; }
            value.clear();
            if entry.name.len > 0 || !toml::decode(raw,value) || !identifier(value) { return false; }
            entry.name.append(value);
            continue;
        }
        let dotted = r.section == "grammar" && starts_with(r.key,"source.");
        if r.section == "grammar" && !dotted && r.key != "source" { return false; }
        for key in ["git","rev","subpath","path"] {
            let field = if r.section == "grammar.source" || dotted {
                if key == r.key[if dotted { 7 } else { 0 }..] { raw } else { "" }
            } else { toml::field(raw,key) };
            if field.len == 0 { continue; }
            value.clear();
            if (field[0] != '"' && field[0] != '\'') || !toml::decode(field,value) { return false; }
            for b in value { if b == 0 { return false; } }
            if key == "git" && entry.remote.len == 0 && value.len <= entry.remote.cap { entry.remote.append(value); }
            else if key == "rev" && entry.rev.len == 0 && value.len <= entry.rev.cap { entry.rev.append(value); }
            else if key == "subpath" && entry.subpath.len == 0 && value.len <= entry.subpath.cap { entry.subpath.append(value); }
            else if key == "path" && entry.local.len == 0 && value.len <= entry.local.cap { entry.local.append(value); }
            else { return false; }
        }
    }
    return !r.error && (!in_grammar || insert(plan,entry));
}

fn settings(plan: Plan&) -> bool {
    if !configure(plan,DEFAULTS) { return false; }
    var dir: u8[>..] = [];
    if configuration(dir) {
        for file in ["helix/languages.toml","gooselix/languages.toml"] {
            var name: u8[>..] = [];
            path::join(dir,file,name);
            if path::regular(path::metadata(name)) {
                var text: u8[>..] = [];
                if !read_file(name,text) || !configure(plan,text) { return false; }
            }
        }
    }
    var cwd: u8[>..] = [];
    var root: u8[>..] = [];
    var local: u8[>..] = [];
    if !path::working_dir(cwd) { return false; }
    path::workspace(cwd,root);
    path::join(root,".helix/languages.toml",local);
    if path::regular(path::metadata(local)) {
        var text: u8[>..] = [];
        if trust::snapshot_status(root,"languages.toml",text) == trust::Status.Trusted {
            return configure(plan,text);
        }
        print("Note: workspace `",local,"` was skipped because the workspace is not trusted. Run ",
              "`:workspace-trust` from an interactive helix session in this workspace to opt in.");
    }
    true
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
    if !command("sha256sum","",dir,bytes,digest) || !starts_with(digest,DIGEST) {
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
    format(tmp,name,".",unix::hx_pid(),".",clock_ns(),".tmp");
    return tmp;
}

fn compile_driver(src: const u8[:], dest: const u8[:]) -> bool {
    var dir: u8[>..] = [];
    format(dir,src,"/",BINDINGS,"/vendor");
    if !is_dir(dir) { print("Run -g fetch to install the parser runtime first"); return false; }
    var driver: u8[>..] = [];
    path::join(dest,EXECUTABLE,driver);
    let temp = temporary(driver);
    var stamp: u8[>..] = [];
    format(stamp,driver,".stamp");
    var old: u8[>..] = [];
    if file_exists(driver) && read_file(stamp,old) && old == BRIDGE { return true; }
    var args: u8[>..] = [];
    format(args,"-std=c11\0-O2\0-D_DEFAULT_SOURCE\0-D_POSIX_C_SOURCE=200809L\0",
        "-Isrc\0-Iinclude\0src/lib.c\0-x\0c\0-\0-ldl\0-o\0",temp);
    if !execute("cc",args,dir,BRIDGE) || !rename_file(temp,driver) {
        let _ = delete_file(temp);
        return false;
    }
    return write_file_atomic(stamp,BRIDGE);
}

// Include all generated headers, even nested ones, and the shared headers
// used by grammars with multiple entry points (TypeScript, Markdown, ...).
fn fingerprint(src: const u8[:], root_dir: const u8[:], stamp: u8[>..]&) -> bool {
    var paths: u8[>..] = [];
    paths.append(src);
    var common: u8[>..] = [];
    path::join(root_dir,"common",common);
    if is_dir(common) { paths.push(0); paths.append(common); }
    paths.append("\0-type\0f\0-print0");
    var files: u8[>..] = [];
    if !command("find",paths,root_dir,"",files) { return false; }
    var ordered: u8[>..] = [];
    if !command("sort","-z",root_dir,files,ordered) { return false; }
    stamp.append("cc -fPIC -shared -std=c11 -O2 c++14 v1\n");
    return ordered.len > 0 && command("sha256sum",ordered,root_dir,"",stamp);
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
    var stamp_path: u8[>..] = [];
    format(stamp_path,lib,".stamp");
    var stamp: u8[>..] = [];
    if !fingerprint(src,dir,stamp) { return false; }
    var old: u8[>..] = [];
    if file_exists(lib) && read_file(stamp_path,old) && old == stamp { return true; }
    let tmp = temporary(lib);
    var object: u8[>..] = [];
    format(object,tmp,".o");
    var args: u8[>..] = [];
    format(args,"-fPIC\0-shared\0-O2\0-std=c11\0-I\0",src,"\0-o\0",tmp,
        "\0-Wl,-z,relro,-z,now\0",parser);
    var cpp = false;
    for name in ["scanner.c","scanner.cc","scanner.cpp"] {
        var scanner: u8[>..] = [];
        path::join(src,name,scanner);
        if !file_exists(scanner) { continue; }
        if name == "scanner.c" { args.push(0); args.append(scanner); }
        else {
            var cc: u8[>..] = [];
            format(cc,"-fPIC\0-O2\0-fno-exceptions\0-std=c++14\0-I\0",src,
                "\0-c\0",scanner,"\0-o\0",object);
            if !execute("c++",cc,dir) { let _ = delete_file(object); return false; }
            format(args,"\0",object,"\0-lstdc++");
            cpp = true;
        }
        break;
    }
    let ok = execute("cc",args,dir) && rename_file(tmp,lib);
    if cpp { let _ = delete_file(object); }
    if !ok { let _ = delete_file(tmp); return false; }
    return write_file_atomic(stamp_path,stamp);
}

fn run_one(action: const u8[:], source: const Source&, sources: const u8[:], dest: const u8[:]) -> bool {
    var cwd: u8[>..] = [];
    if source.local.len > 0 {
        if !path::canonicalize(source.local,cwd) { return false; }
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
            if action == "fetch" && source.local.len > 0 { continue; }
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
    if !runtime(dir) { print("Cannot locate runtime directory"); return false; }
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
