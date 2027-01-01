// The commands of helix-loader/src/grammar.rs. Git fetches the sources.
// Grammars are compiled to `.tsg` files (tree_sitter/language.goose) by the
// program itself.
namespace grammar;
import os;
import stdx.fs;
import stdx.path;
import loader.grammar;
import loader.grammar_inputs;
import loader.runtime;
import stdx.wtime.digest;
import platform.process;
import platform.linux;
import tree_sitter.language;
import tree_sitter.cc.grammar;

fn command(program: const u8[:], args: const u8[:], dir: const u8[:], data: const u8[:],
           out: u8[>..]&) -> bool {
    var err: u8[>..] = [];
    let status = proc::run(program,args,dir,data,out,err);
    if status == 0 { return true; }
    var what: u8[>..] = [];
    format(what,program," failed (",status,") ");
    complain(what,trim(err))
}

fn execute(program: const u8[:], args: const u8[:], dir: const u8[:], data: const u8[:] = "") -> bool {
    var out: u8[>..] = [];
    return command(program,args,dir,data,out);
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
    if path::directory(git) {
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
    return path::regular(output) && path::load(stamp_path,old) && old == expected;
}

// A fresh output needs no write access. Otherwise lock it like helix-loader,
// whose locks and stamps for its .so files have other names. A second caller
// may have already finished its build by the time the lock is available.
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

// `tmp` is a private file. Invalidate the old stamp before replacing the
// output. An interrupted publish then forces the next caller to rebuild
// rather than trusting stale data.
fn publish_build(tmp: const u8[:], output: const u8[:], stamp_path: const u8[:],
                 stamp: const u8[:]) -> bool {
    let rc = unix::hx_unlink(stamp_path);
    if (rc < 0 && rc != -2) || unix::hx_replace(tmp,output) != 0 {
        let _ = unix::hx_unlink(tmp);
        return false;
    }
    return disk::store(stamp_path,stamp);
}

fn failed_build(source: const Source&, reason: const u8[:]) -> bool {
    var what: u8[>..] = [];
    format(what,source.name,": ");
    complain(what,reason)
}

fn build(source: const Source&, dir: const u8[:], dest: const u8[:]) -> bool {
    var src: u8[>..] = [];
    path::join(dir,source.subpath,src);
    if src[src.len-1] != '/' { src.push('/'); }
    src.append("src");
    var parser: u8[>..] = [];
    path::join(src,"parser.c",parser);
    if !path::regular(parser) { parser.append(". Run -g fetch first"); return complain("Missing ",parser); }
    var output: u8[>..] = [];
    format(output,dest,"/",source.name,".tsg");
    var base: u8[>..] = [];
    // A valid filename may leave no room for a lock suffix or the temporary
    // filename used for atomic stamp replacement.
    if source.name.len > 192 {
        format(base,dest,"/.gooselix-");
        wrt::sha256_hex(source.name,base);
    } else { base.append(output); }
    var inputs = Inputs {};
    input_name(inputs,parser);
    // A local path may already point at the dialect subdirectory.
    let header_root = if source.is_local { path::parent(dir) } else { dir };
    shared_headers(inputs,src,header_root);
    var scanner: u8[>..] = [];
    if cc::scanner_file(src,scanner) { input_name(inputs,scanner); }
    var stamp: u8[>..] = [];
    if !build_stamp(inputs,stamp) { return false; }
    var stamp_path: u8[>..] = [];
    let lock,ready = prepare_build(output,base,stamp,stamp_path);
    if lock < 0 { return ready; }
    defer { let _ = unix::hx_close(lock); }
    var language = language::Language {};
    var data: u8[>..] = [];
    var error: u8[>..] = [];
    if !cc::read_grammar(src,language,error,header_root) { return failed_build(source,error); }
    language::encode(language,data);
    if !language::decode(language,data) { return failed_build(source,"the grammar is inconsistent"); }
    let tmp = temporary(output);
    if !disk::write_new(tmp,data,error) { return failed_build(source,error); }
    return publish_build(tmp,output,stamp_path,stamp);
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

// Each worker reads its own copy-on-write snapshot of the plan. It only
// writes to its grammar's output and uses process-specific temporary names. The parent collects exit codes by PID, even after strict failures.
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
            // Also for a single job, so that sources which exhaust the
            // compiler do not end the whole command.
            let pid = unix::hx_writer_start(fd[..]);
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
                let source .= plan.grammars[job.grammar];
                if code > 128 { print(source.name,": stopped by signal ",code-128,". The sources may be nested too deeply"); }
                print(action," failed for ",source.name);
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
    let total,failed = run_parallel(action,plan,filter,sources,dir,jobs);
    print(total - failed,"/",total," grammars ready");
    return !strict || failed == 0;
}
