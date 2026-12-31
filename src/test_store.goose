import std;
import os;
import git.inflate;
import git.odb;
import platform.linux;

fn inflate_file(name: const u8[:], size: i64, repeat: i64) {
    let fd = unix::hx_open(name,0,0);
    assert(fd >= 0);
    var out: u8[>..] = [];
    out.resize(size,0);
    var z = git::Inflater {};
    let begin = clock_ns();
    var n = 0;
    var status = git::Inflated.End;
    for _ in repeat {
        git::open_stream(z,fd,0,1 << 40);
        n, status = git::inflate(z,out[..]);
    }
    let took = clock_ns()-begin;
    var line: u8[>..] = [];
    format(line,n," ",status," ",took/repeat,"\n");
    write_stderr(line);
    write_stdout(out[..n]);
}

fn open_store(repo: git::Repo&, dir: const u8[:], size: const u8[:]) {
    repo.common_dir.append(dir);
    let n,_ = parse_int(size);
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
    open_store(repo,dir,size);
    var line: u8[>..] = [];
    var data: u8[>..] = [];
    var out: u8[>..] = [];
    while read_line(line) {
        let name = trim(line);
        let id,_ = git::parse_id(name,repo.id_size);
        let kind = git::read_object(repo,id,data);
        if git::is_object(kind) {
            format(out,name," ",word(kind)," ",data.len,"\n",data[..],"\n");
        } else { format(out,name," ",word(kind),"\n"); }
        if out.len > 1 << 20 { write_stdout(out); out.clear(); }
        line.clear();
    }
    write_stdout(out);
}

fn main() {
    let av = args();
    if av.len > 3 && av[1] == "inflate" {
        let size,_ = parse_int(av[3]);
        let repeat,_ = parse_int(if av.len > 4 { av[4] } else { "1" });
        inflate_file(av[2],size,repeat);
    }
    if av.len == 4 && av[1] == "objects" { print_objects(av[2],av[3]); }
}
