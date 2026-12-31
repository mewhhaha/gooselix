import std;
import os;
import git.inflate;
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

fn main() {
    let av = args();
    if av.len > 3 && av[1] == "inflate" {
        let size,_ = parse_int(av[3]);
        let repeat,_ = parse_int(if av.len > 4 { av[4] } else { "1" });
        inflate_file(av[2],size,repeat);
    }
}
