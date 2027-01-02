// The commands of helix-loader/src/grammar.rs. Git fetches the sources.
// Grammars are compiled to `.tsg` files (tree_sitter/language.goose) by the
// program itself.
namespace grammar;
import os;
import stdx.fs;
import stdx.path;
import stdx.debug;
import stdx.remove;
import loader.grammar;
import loader.grammar_inputs;
import loader.runtime;
import stdx.wtime.digest;
import platform.process;
import platform.linux;
import tree_sitter.language;
import tree_sitter.cc.grammar;

// What one grammar came to. A job sends the letter through its socket, then
// the new revision or the reason of the failure.
const UNCHANGED: u8 = 'u';
const CHANGED: u8 = 'c';
const FAILED: u8 = 'f';

fn failed_call(status: i64, problem: u8[>..]&) -> u8 {
    path::os_error(problem, status);
    FAILED
}

fn git(args: const u8[:], dir: const u8[:], out: u8[>..]&, problem: u8[>..]&) -> bool {
    var err: u8[>..] = [];
    out.clear();
    let status = proc::run("git", args, dir, "", out, err);
    if status < 0 { let _ = failed_call(status, problem); return false; }
    if status > 0 { format(problem, "Git command failed.\nStdout: ", out, "\nStderr: ", err); return false; }
    while out.len > 0 && out[out.len-1] <= ' ' { out.pop_n(1); }
    true
}

// An object ID with 64 hexadecimal digits is a SHA-256 one. A prefix settles
// it for any other revision.
fn revision_format(raw: const u8[:]) -> bool, const u8[:] {
    if starts_with(raw, "sha1:") { return false, raw[5..]; }
    if starts_with(raw, "sha256:") { return true, raw[7..]; }
    var hex = raw.len == 64;
    for b in raw { if !ascii::is_digit(b) && !(b >= 'a' && b <= 'f') && !(b >= 'A' && b <= 'F') { hex = false; } }
    return hex, raw;
}

// VendoredGrammar::init
fn prepare_checkout(source: const Source&, dir: const u8[:], sha256: bool, problem: u8[>..]&) -> bool {
    if !path::mkdir_all(dir) {
        problem.append("Could not create grammar directory ");
        debug::quoted(problem, dir);
        return false;
    }
    var name: u8[>..] = [];
    var out: u8[>..] = [];
    var ignored: u8[>..] = [];
    path::join(dir, ".git", name);
    if !path::metadata(name).exists &&
       !git(if sha256 { "init\0--object-format\0sha256" } else { "init\0--object-format\0sha1" }, dir, out, problem) { return false; }
    if git("remote\0get-url\0origin", dir, out, ignored) && out == source.remote { return true; }
    var args: u8[>..] = [];
    format(args, "remote\0set-url\0origin\0", source.remote);
    if git(args, dir, out, ignored) { return true; }
    args.clear();
    format(args, "remote\0add\0origin\0", source.remote);
    git(args, dir, out, problem)
}

// A checkout of another revision is removed and cloned anew, including any
// change made to it.
fn fetch(source: const Source&, dir: const u8[:], problem: u8[>..]&) -> u8 {
    let sha256, rev = revision_format(source.rev);
    if rev.len == 0 || rev[0] == '-' { problem.append("Invalid revision"); return FAILED; }
    if !prepare_checkout(source, dir, sha256, problem) { return FAILED; }
    var out: u8[>..] = [];
    var ignored: u8[>..] = [];
    if git("rev-parse\0HEAD", dir, out, ignored) && out == rev { return UNCHANGED; }
    let status = disk::remove_directory(dir, true);
    if status < 0 { return failed_call(status, problem); }
    if !prepare_checkout(source, dir, sha256, problem) { return FAILED; }
    var args: u8[>..] = [];
    format(args, "fetch\0--depth\x001\0origin\0", rev);
    if !git(args, dir, out, problem) { return FAILED; }
    args.clear();
    format(args, "checkout\0", rev);
    if !git(args, dir, out, problem) { return FAILED; }
    problem.append(rev);
    CHANGED
}

fn temporary(name: const u8[:]) -> u8[>..] {
    var tmp: u8[>..] = [];
    format(tmp, path::parent(name), "/.goose-helix-", unix::hx_pid(), ".", clock_ns(), ".tmp");
    tmp
}

fn current_build(output: const u8[:], stamp_path: const u8[:], expected: const u8[:]) -> bool {
    var old: u8[>..] = [];
    path::regular(output) && path::load(stamp_path, old) && old == expected
}

// A fresh output needs no write access. Otherwise lock it like helix-loader,
// whose locks and stamps for its .so files have other names. A second caller
// may have already finished its build by the time the lock is available.
fn prepare_build(output: const u8[:], base: const u8[:], stamp: const u8[:],
                 stamp_path: u8[>..]&) -> i64, bool {
    format(stamp_path, base, ".stamp");
    if current_build(output, stamp_path, stamp) { return -1, true; }
    var name: u8[>..] = [];
    format(name, base, ".build-lock");
    // O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK. The host adds
    // O_CLOEXEC. The advisory flock itself is blocking.
    let fd = unix::hx_open(name, unix::O_WRONLY | unix::O_CREAT | unix::O_NONBLOCK | unix::O_NOFOLLOW, 438);
    if fd < 0 { return -1, false; }
    if !path::regular(path::descriptor(fd)) { let _ = unix::hx_close(fd); return -1, false; }
    var rc = unix::hx_lock(fd, 2);
    while rc == unix::EINTR { rc = unix::hx_lock(fd, 2); }
    if rc < 0 || current_build(output, stamp_path, stamp) {
        let _ = unix::hx_close(fd);
        return -1, rc == 0;
    }
    return fd, true;
}

// `tmp` is a private file. Invalidate the old stamp before replacing the
// output. An interrupted publish then forces the next caller to rebuild
// rather than trusting stale data.
fn publish_build(tmp: const u8[:], output: const u8[:], stamp_path: const u8[:],
                 stamp: const u8[:]) -> bool {
    let rc = unix::hx_unlink(stamp_path);
    if (rc < 0 && rc != unix::ENOENT) || unix::hx_replace(tmp, output) != 0 {
        let _ = unix::hx_unlink(tmp);
        return false;
    }
    disk::store(stamp_path, stamp)
}

fn rejected(reason: const u8[:], problem: u8[>..]&) -> u8 {
    format(problem, "Parser compilation failed.\nStdout: \nStderr: ", reason);
    FAILED
}

// The source directory has to exist and hold something.
fn usable(name: const u8[:], dir: u8[>..]&, problem: u8[>..]&) -> bool {
    let meta = path::metadata(name);
    if !path::directory(meta) || !path::physical(name, dir, true) { problem.append("Failed to read directory "); }
    else if disk::empty_directory(dir, meta) { problem.append("Directory "); }
    else { return true; }
    debug::quoted(problem, name);
    if starts_with(problem, "Directory") { problem.append(" is empty"); }
    problem.append(". Did you use 'gx --grammar fetch'?");
    false
}

fn build(source: const Source&, dir: const u8[:], dest: const u8[:], problem: u8[>..]&) -> u8 {
    var src: u8[>..] = [];
    path::join(dir, source.subpath, src);
    if src[src.len-1] != '/' { src.push('/'); }
    src.append("src");
    if !path::directory(src) { return failed_call(-2, problem); }
    var parser: u8[>..] = [];
    path::join(src, "parser.c", parser);
    if !path::regular(parser) { let _ = unreadable(problem, parser); return FAILED; }
    var output: u8[>..] = [];
    format(output, dest, "/", source.name, ".tsg");
    var base: u8[>..] = [];
    // A valid filename may leave no room for a lock suffix or the temporary
    // filename used for atomic stamp replacement.
    if source.name.len > 192 {
        format(base, dest, "/.goose-helix-");
        wrt::sha256_hex(source.name, base);
    } else { base.append(output); }
    var inputs = Inputs {};
    input_name(inputs, parser);
    // A local path may already point at the dialect subdirectory.
    let header_root = if source.is_local { path::parent(dir) } else { dir };
    shared_headers(inputs, src, header_root);
    var scanner: u8[>..] = [];
    if cc::scanner_file(src, scanner) { input_name(inputs, scanner); }
    var stamp: u8[>..] = [];
    if !build_stamp(inputs, stamp, problem) { return FAILED; }
    var stamp_path: u8[>..] = [];
    let lock, ready = prepare_build(output, base, stamp, stamp_path);
    if lock < 0 {
        if ready { return UNCHANGED; }
        format(problem, "Cannot lock ", output);
        return FAILED;
    }
    defer { let _ = unix::hx_close(lock); }
    var language = language::Language {};
    var data: u8[>..] = [];
    var error: u8[>..] = [];
    if !cc::read_grammar(src, language, error, header_root) { return rejected(error, problem); }
    language::encode(language, data);
    if !language::decode(language, data) { return rejected("the grammar is inconsistent", problem); }
    let tmp = temporary(output);
    if !disk::write_new(tmp, data, error) { problem.append(error); return FAILED; }
    if publish_build(tmp, output, stamp_path, stamp) { return CHANGED; }
    format(problem, "Cannot write ", output);
    FAILED
}

fn run_one(action: const u8[:], source: const Source&, sources: const u8[:], dest: const u8[:], problem: u8[>..]&) -> u8 {
    var name: u8[>..] = [];
    // GrammarSource::Local uses std::fs::canonicalize directly. Tildes are
    // literal and ".." follows the previous component, which may be a symlink.
    if source.is_local { name.append(source.local); } else { path::join(sources, source.name, name); }
    if action == "fetch" { return fetch(source, name, problem); }
    var dir: u8[>..] = [];
    if !usable(name, dir, problem) { return FAILED; }
    build(source, dir, dest, problem)
}

// Each worker reads its own copy-on-write snapshot of the plan. It only
// writes to its grammar's output and uses process-specific temporary names.
// The parent collects reports by PID, even after strict failures.
struct Job { pid: i64, fd: i64, grammar: i64 }
struct Outcome { grammar: i64, kind: u8, a: i64, b: i64 }
// A socket holds this much without a reader.
const REPORT_BYTES = 65536;

root struct Outcomes {
    list: Outcome[>..] = [],
    text: u8[>..] = [],
}

fn settle(results: Outcomes&, grammar: i64, kind: u8, text: const u8[:]) {
    let a = results.text.len;
    results.text.append(text);
    results.list.push(Outcome { grammar: grammar, kind: kind, a: a, b: results.text.len });
}

fn work(fd: i64, action: const u8[:], source: const Source&, sources: const u8[:], dest: const u8[:]) {
    // Grammar commands run before editor services start. Keep wtime's
    // preopened directories for read_file and stat.
    let _ = unix::hx_skip_core_dump();
    var problem: u8[>..] = [];
    var report: u8[>..] = [];
    report.push(run_one(action, source, sources, dest, problem));
    report.append(problem[..min(problem.len, REPORT_BYTES)]);
    let _ = unix::hx_send(report, fd);
    unix::hx_writer_exit(0);
    abort("grammar worker did not exit");
}

fn collect(job: Job, code: i64, results: Outcomes&) {
    var data: u8[REPORT_BYTES+1] = [0;REPORT_BYTES+1];
    let n = unix::hx_receive(data[..], job.fd);
    let _ = unix::hx_close(job.fd);
    if n > 0 { settle(results, job.grammar, data[0], data[1..n]); return; }
    var problem: u8[>..] = [];
    // On AArch64 the runtime notices an exhausted stack itself and exits.
    if code > 128 { format(problem, "stopped by signal ", code-128); }
    else { format(problem, "stopped with status ", code); }
    problem.append(". The sources may be nested too deeply");
    settle(results, job.grammar, FAILED, problem);
}

fn run_parallel(action: const u8[:], plan: const Plan&, chosen: const i64[:],
                sources: const u8[:], dest: const u8[:], jobs: i64, results: Outcomes&) {
    var active: Job[..32] = [];
    var next = 0;
    while next < chosen.len || active.len > 0 {
        while next < chosen.len && active.len < jobs {
            let i = chosen[next];
            next += 1;
            let source .= plan.grammars[i];
            print(if action == "fetch" { "Fetching" } else { "Building" }, " grammars (", next, "/", chosen.len, "): ", source.name);
            flush_stdout();
            var fd: i32[1] = [-1];
            // Also for a single job, so that sources which exhaust the
            // compiler do not end the whole command.
            let pid = unix::hx_writer_start(fd[..]);
            if pid == 0 { work(fd[0], action, source, sources, dest); }
            if pid > 0 { active.push(Job { pid: pid, fd: fd[0], grammar: i }); continue; }
            var problem: u8[>..] = [];
            let kind = run_one(action, source, sources, dest, problem);
            settle(results, i, kind, problem);
        }
        let count = active.len;
        var keep = 0;
        for job in active {
            let code = unix::hx_wait(job.pid, if count == 1 { 1 } else { 0 });
            if code == unix::EAGAIN || code == unix::EINTR { active[keep] = job; keep += 1; }
            else { collect(job, code, results); }
        }
        active.pop_n(count-keep);
        if count > 1 && count == keep { sleep_ms(2); }
    }
}

fn describe_changes(action: const u8[:], plan: const Plan&, results: const Outcomes&) {
    var unchanged = 0;
    var width = 0;
    var changed: Outcome[>..] = [];
    for item in results.list {
        if item.kind == UNCHANGED { unchanged += 1; }
        if item.kind == CHANGED { changed.push(item); width = max(width, plan.grammars[item.grammar].name.len); }
    }
    sort(changed[..]) { a, b => compare(plan.grammars[a.grammar].name, plan.grammars[b.grammar].name) < 0 };
    let fetched = action == "fetch";
    if unchanged > 0 { print(unchanged, if fetched { " up to date git grammars" } else { " grammars already built" }); }
    if changed.len == 0 { return; }
    print(changed.len, if fetched { " updated grammars" } else { " grammars built now" });
    var line: u8[>..] = [];
    if !fetched { line.append("\t["); }
    for item, i in changed {
        let name = plan.grammars[item.grammar].name[..];
        if fetched {
            line.clear();
            format(line, "\t", name);
            line.resize(1+width, ' ');
            format(line, " now on ", results.text[item.a..item.b]);
            print(line);
        } else {
            if i > 0 { line.append(", "); }
            debug::quoted(line, name);
        }
    }
    if !fetched { line.push(']'); print(line); }
}

fn describe_failures(plan: const Plan&, results: const Outcomes&) -> i64 {
    var total = 0;
    for item in results.list { if item.kind == FAILED { total += 1; } }
    var index = 0;
    for item in results.list {
        if item.kind != FAILED { continue; }
        index += 1;
        print("Failure ", index, "/", total, ": ", plan.grammars[item.grammar].name, " ", results.text[item.a..item.b]);
    }
    total
}

fn choose(action: const u8[:], plan: const Plan&, languages: const u8[:], chosen: i64[>..]&, err: u8[>..]&) -> bool {
    var filter: u8[>..] = [];
    if languages.len > 0 { filter.append(languages); }
    else { let _ = env("GOOSE_HELIX_GRAMMARS", filter); }
    for item in split(filter, ',') {
        if trim(item).len == 0 { continue; }
        var found = false;
        for &source in plan.grammars { if source.name == trim(item) { found = true; break; } }
        if !found { format(err, "Unknown grammar ", item); return false; }
    }
    for &source, i in plan.grammars {
        if action == "fetch" && source.is_local { continue; }
        if selected(plan, source.name, filter) { chosen.push(i); }
    }
    true
}

fn run(action: const u8[:], languages: const u8[:], strict: bool, err: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    var jobs = 4;
    var setting: u8[>..] = [];
    if env("GOOSE_HELIX_GRAMMAR_JOBS", setting) && setting.len > 0 {
        let n, ok = parse_int(setting, 10);
        if !ok || n < 1 || n > 32 { err.append("Expected GOOSE_HELIX_GRAMMAR_JOBS between 1 and 32"); return false; }
        jobs = n;
    }
    var git: u8[>..] = [];
    if !proc::which("git", git) { err.append("command 'git' not found: cannot find binary path"); return false; }
    if !runtime::installation(dir) { err.append("Cannot locate runtime directory"); return false; }
    dir.append("/grammars");
    var sources: u8[>..] = [];
    path::join(dir, "sources", sources);
    if !path::mkdir_all(sources) { format(err, "Cannot create ", sources); return false; }
    var plan = Plan {};
    var chosen: i64[>..] = [];
    if !settings(plan, err) || !choose(action, plan, languages, chosen, err) { return false; }
    print(if action == "fetch" { "Fetching " } else { "Building " }, chosen.len, " grammars");
    var results = Outcomes {};
    run_parallel(action, plan, chosen, sources, dir, jobs, results);
    describe_changes(action, plan, results);
    let failed = describe_failures(plan, results);
    if !strict || failed == 0 { return true; }
    format(err, failed, " grammars failed to ", action);
    false
}
