import std;
import os;
import git.inflate;
import git.attributes;
import git.commit;
import git.filter;
import git.index;
import git.mapping;
import git.odb;
import git.repository;
import git.tree;
import binary;
import vcs.baseline;
import vcs.status;
import vcs.status_task;
import platform.linux;

fn inflate_file(name: const u8[:], size: i64, repeat: i64) {
    let fd = unix::hx_open(name, 0, 0);
    assert(fd >= 0);
    var out: u8[>..] = [];
    out.resize(size, 0);
    var z = git::Inflater {};
    let begin = clock_ns();
    var n = 0;
    var status = git::Inflated.End;
    for _ in repeat {
        git::open_stream(z, fd, 0, 1 << 40);
        n, status = git::inflate(z, out[..]);
    }
    let took = clock_ns()-begin;
    var line: u8[>..] = [];
    format(line, n, " ", status, " ", took/repeat, "\n");
    write_stderr(line);
    write_stdout(out[..n]);
}

fn open_store(repo: git::Repo&, dir: const u8[:], size: const u8[:]) {
    repo.common_dir.append(dir);
    let n, _ = parse_int(size);
    repo.id_size = n;
    if !git::open_objects(repo) { print("broken store\n"); }
}

fn word(kind: git::Kind) -> const u8[:] {
    match kind {
        Missing => "missing", Broken => "broken", Commit => "commit",
        Tree => "tree", Blob => "blob", Tag => "tag",
    }
}

// Print objects like git cat-file --batch.
fn print_objects(dir: const u8[:], size: const u8[:]) {
    var repo = git::Repo {};
    open_store(repo, dir, size);
    var line: u8[>..] = [];
    var data: u8[>..] = [];
    var out: u8[>..] = [];
    while read_line(line) {
        let name = trim(line);
        let id, _ = git::parse_id(name, repo.id_size);
        let kind = git::read_object(repo, id, data);
        if git::is_object(kind) {
            format(out, name, " ", word(kind), " ", data.len, "\n", data[..], "\n");
        } else { format(out, name, " ", word(kind), "\n"); }
        if out.len > 1 << 20 { write_stdout(out); out.clear(); }
        line.clear();
    }
    write_stdout(out);
}

fn print_id(out: u8[>..]&, repo: git::Repo&, id: git::Id) { git::write_id(out, id, repo.id_size); }

// Describe a repository found from a directory: its paths, HEAD and the
// root tree, one per line. With a path, look it up in the tree.
fn describe(dir: const u8[:], trusted: bool, path: const u8[:]) {
    var repo = git::Repo {};
    var config = git::Config {};
    if !git::discover(repo, config, dir, trusted) { print("none\n"); return; }
    var out: u8[>..] = [];
    format(out, "git ", repo.git_dir[..], "\ncommon ", repo.common_dir[..], "\nwork ",
           if repo.has_work_dir { repo.work_dir[..] } else { "-" }, "\nlimit ", repo.object_limit, "\n");
    var name: u8[>..] = [];
    var id = git::Id {};
    let state = git::head(repo, name, id);
    match state {
        Broken => { out.append("broken"); }, Unborn => { out.append("unborn "); out.append(name); },
        Branch => { out.append("branch "); out.append(name); }, Detached => { out.append("detached"); }
    }
    var data: u8[>..] = [];
    let tree, ok = git::commit_tree(repo, id, data);
    if ok {
        out.append("\ncommit ");
        print_id(out, repo, id);
        out.append("\ntree ");
        print_id(out, repo, tree);
        if path.len > 0 {
            var entry = git::TreeEntry {};
            let found = git::tree_entry(repo, tree, path, entry);
            if found == git::Lookup.Found {
                format(out, "\nentry ", entry.mode, " ");
                print_id(out, repo, entry.id);
            } else if found == git::Lookup.Missing { out.append("\nmissing"); } else { out.append("\ndamaged"); }
        }
    }
    out.push('\n');
    write_stdout(out);
}

// Print a tree like git ls-tree -r -t -z.
fn list_tree(dir: const u8[:]) {
    var repo = git::Repo {};
    var config = git::Config {};
    assert(git::discover(repo, config, dir, true));
    var name: u8[>..] = [];
    var id = git::Id {};
    let _ = git::head(repo, name, id);
    var data: u8[>..] = [];
    let tree, _ = git::commit_tree(repo, id, data);
    var out: u8[>..] = [];
    let ok = git::tree_walk(repo, tree) { path, mode, id =>
        for i in 6 { out.push('0'+(((mode >> ((5-i)*3)) & 7) as u8)); }
        let kind = git::entry_type(mode);
        out.append(if kind == git::MODE_TREE { " tree " } else if kind == git::MODE_COMMIT { " commit " } else { " blob " });
        print_id(out, repo, id);
        format(out, "\t", path, "\0");
        git::Walk.Enter
    };
    write_stdout(out);
    if !ok { print("damaged\n"); }
}

// Print an index like git ls-files --stage --debug -z.
fn list_index(dir: const u8[:]) {
    var repo = git::Repo {};
    var config = git::Config {};
    assert(git::discover(repo, config, dir, true));
    var index = git::Index {};
    let begin = clock_ns();
    let status = git::read_index(repo, config, index);
    let took = clock_ns()-begin;
    var out: u8[>..] = [];
    if status < 0 { format(out, "error ", status, "\n"); }
    for e in index.entries {
        for i in 6 { out.push('0'+(((e.mode >> ((5-i)*3)) & 7) as u8)); }
        out.push(' ');
        print_id(out, repo, e.id);
        format(out, " ", git::entry_stage(e), "\t", git::entry_path(index, e), "\0",
               "  ctime: ", e.ctime.seconds, ":", e.ctime.nanoseconds, "\n  mtime: ", e.mtime.seconds, ":", e.mtime.nanoseconds,
               "\n  dev: ", e.device, "\tino: ", e.inode, "\n  uid: ", e.uid, "\tgid: ", e.gid,
               "\n  size: ", e.size, "\tflags: ", e.flags, "\n");
    }
    write_stdout(out);
    out.clear();
    format(out, if index.sparse { "sparse " } else { "" });
    if index.has_tree { out.append("tree "); print_id(out, repo, index.tree); }
    format(out, " ", took, "\n");
    write_stderr(out);
}

fn print_field(out: u8[>..]&, present: bool, data: const u8[:]) {
    binary::write_u32le(out, if present { data.len as u32 } else { 0xffffffff });
    if present { out.append(data); }
}

// Print the branch and the baseline of each file on stdin, with and
// without a trusted workspace.
fn print_baselines() {
    var names: u8[>..] = [];
    read_stdin(names);
    var out: u8[>..] = [];
    var job = vcs::BaseJob {};
    for name in split(names, '\0') {
        if name.len == 0 { continue; }
        for trusted in [false, true] {
            vcs::start_base(job, name, trusted);
            assert(vcs::pump_base(job, true));
            print_field(out, job.named, job.branch);
            print_field(out, job.success, job.data);
        }
    }
    vcs::cancel_base(job);
    write_stdout(out);
}

// Print the worktree form of the committed files on stdin.
fn convert_files(dir: const u8[:]) {
    var names: u8[>..] = [];
    read_stdin(names);
    var repo = git::Repo {};
    var config = git::Config {};
    var error: u8[>..] = [];
    var filters = git::Filters {};
    var attributes = git::AttributeStack {};
    var branch: u8[>..] = [];
    var id = git::Id {};
    assert(git::discover(repo, config, dir, true) && git::head(repo, branch, id) == git::Head.Branch);
    assert(git::open_filters(filters, attributes, repo, config, false, error));
    var blob: u8[>..] = [];
    let tree, ok = git::commit_tree(repo, id, blob);
    assert(ok);
    let map = git::BlobMap {};
    var out: u8[>..] = [];
    var result: u8[>..] = [];
    for name in split(names, '\n') {
        if name.len == 0 { continue; }
        var entry = git::TreeEntry {};
        assert(git::tree_entry(repo, tree, name, entry) == git::Lookup.Found);
        blob.clear();
        result.clear();
        assert(git::read_object(repo, entry.id, blob) == git::Kind.Blob);
        let conversion, known = git::conversion_at(filters, attributes, repo, map, name, error);
        let converted = known && git::to_worktree(filters, conversion, name, blob, result, error);
        binary::write_u16le(out, if converted { result.len as u16 } else { 0xffff });
        if converted { out.append(result); }
    }
    write_stdout(out);
}

// Read everything that the editor would read of a repository that may be
// damaged, in this process, so that a trap or a hang shows. Print the rows
// of the status and the size of the baseline.
fn survey(dir: const u8[:], file: const u8[:], trusted: bool) {
    var root: u8[>..] = [];
    var error: u8[>..] = [];
    var rows: u8[>..] = [];
    let found = vcs::for_each_changed_file(dir, trusted, root, error) { change => vcs::append_row(change, rows) };
    print(if found { "status" } else { "no status" }, if error.len > 0 { ": " } else { "" }, error);
    vcs::status_rows(rows) { change =>
        print(vcs::label(change.staged), "\t", vcs::label(change.unstaged), "\t", change.path);
        true
    };
    var base: u8[>..] = [];
    var branch: u8[>..] = [];
    let known = vcs::find_baseline(file, trusted, base) { name => branch.append(name) };
    if known { print("baseline ", base.len); }
    if branch.len > 0 { print("branch ", branch); }
}

fn main() {
    let av = args();
    if av.len > 3 && av[1] == "inflate" {
        let size, _ = parse_int(av[3]);
        let repeat, _ = parse_int(if av.len > 4 { av[4] } else { "1" });
        inflate_file(av[2], size, repeat);
    }
    if av.len == 2 && av[1] == "baselines" { print_baselines(); }
    if av.len == 3 && av[1] == "convert" { convert_files(av[2]); }
    if av.len == 5 && av[1] == "describe" { describe(av[2], av[3] == "yes", av[4]); }
    if av.len == 5 && av[1] == "survey" { survey(av[2], av[3], av[4] == "yes"); }
    if av.len == 3 && av[1] == "index" { list_index(av[2]); }
    if av.len == 3 && av[1] == "tree" { list_tree(av[2]); }
    if av.len == 4 && av[1] == "objects" { print_objects(av[2], av[3]); }
}
