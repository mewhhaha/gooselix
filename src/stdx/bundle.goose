// Files that few sessions read: themes, queries, languages.toml, the tutor
// and the tables of old encodings. scripts/bundle.sh appends them to the
// executable. As constants of the program, all of them would be copied into
// memory at each start.
namespace bundle;
import std;
import platform.linux;
import stdx.path;

// A line for each file with its name, where it starts and its size. The last
// 16 bytes of the executable tell where this list starts.
var index: u8[>..] = [];
const TRAILER = 16;

fn append_range(fd: i64, start: i64, size: i64, out: u8[>..]&) -> bool {
    var part: u8[32768] = [0;32768];
    var at = start;
    while at < start+size {
        let n = unix::hx_pread(part[..min(part.len,start+size-at)],fd,at);
        if n <= 0 { return false; }
        out.append(part[..n]);
        at += n;
    }
    true
}

fn read_index(fd: i64) {
    var trailer: u8[>..] = [];
    let end = path::descriptor(fd).size-TRAILER;
    assert(append_range(fd,end,TRAILER,trailer));
    let start,_ = parse_int(trim(trailer));
    assert(append_range(fd,start,end-start,index));
}

// Opens the executable. The caller closes it.
fn open_files() -> i64 {
    let fd = unix::hx_open("/proc/self/exe",0x80000,0); // O_CLOEXEC
    assert(fd >= 0);
    if index.len == 0 { read_index(fd); }
    fd
}

fn read(name: const u8[:], out: u8[>..]&) -> bool {
    let fd = open_files();
    defer { let _ = unix::hx_close(fd); }
    var key: u8[>..] = [];
    format(key,"\n",name," ");
    let found = find(index,key);
    if found < 0 { return false; }
    let line = index[found+key.len..];
    let place,length,_ = split_once(line[..position(line,'\n')],' ');
    let start,_ = parse_int(place);
    let size,_ = parse_int(length);
    append_range(fd,start,size,out)
}

// The names that start with folder and end with suffix, without both.
fn names(folder: const u8[:], suffix: const u8[:]) -> const u8[:][>..] {
    let _ = unix::hx_close(open_files());
    var out: const u8[:][>..] = [];
    for line in split(index,'\n') {
        let name,_,_ = split_once(line,' ');
        if starts_with(name,folder) && ends_with(name,suffix) { out.push(name[folder.len..name.len-suffix.len]); }
    }
    return out;
}
