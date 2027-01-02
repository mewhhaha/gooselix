// Files that few sessions read: themes, queries, languages.toml, the tutor
// and the tables of old encodings. scripts/bundle.sh appends them to the
// executable. As constants of the program, all of them would be copied into
// memory at each start.
namespace bundle;
import std;
import platform.linux;
import stdx.bytes;
import stdx.path;

// A line for each file with its name, where it starts and its size, sorted
// by name. The last 16 bytes of the executable tell where this list starts.
var index: u8[>..] = [];
const TRAILER = 16;

fn append_range(fd: i64, start: i64, size: i64, out: u8[>..]&) -> bool {
    var part: u8[32768] = [0;32768];
    var at = start;
    while at < start+size {
        let n = unix::hx_pread(part[..min(part.len, start+size-at)], fd, at);
        if n <= 0 { return false; }
        out.append(part[..n]);
        at += n;
    }
    true
}

// Opens the executable. The caller closes it.
fn open_self() -> i64 {
    let fd = unix::hx_open("/proc/self/exe", 0x80000, 0); // O_CLOEXEC
    assert(fd >= 0);
    fd
}

fn load_index() {
    if index.len > 0 { return; }
    let fd = open_self();
    defer { let _ = unix::hx_close(fd); }
    var trailer: u8[>..] = [];
    let end = path::descriptor(fd).size-TRAILER;
    assert(append_range(fd, end, TRAILER, trailer));
    let start = number(trim(trailer));
    assert(append_range(fd, start, end-start, index));
}

// The name of the file whose line starts at a position, and where it is.
fn entry(first: i64) -> const u8[:], const u8[:] {
    let line = index[first..bytes::next(index, first, '\n')];
    let space = bytes::next(line, 0, ' ');
    return line[..space], line[min(space+1, line.len)..];
}

// The start of the first line that does not sort before a name.
fn lower_line(name: const u8[:]) -> i64 {
    load_index();
    var lo = 0;
    var hi = index.len;
    while lo < hi {
        var first = (lo+hi)/2;
        while first > lo && index[first-1] != '\n' { first--; }
        let file, place = entry(first);
        if bytes::compare(file, name) < 0 { lo = first+file.len+place.len+2; } else { hi = first; }
    }
    lo
}

// Where a file is in the executable, or a size of -1.
fn locate(name: const u8[:]) -> i64, i64 {
    let file, place = entry(lower_line(name));
    if file != name { return 0, -1; }
    let start, size, _ = split_once(place, ' ');
    return number(start), number(size);
}

fn number(digits: const u8[:]) -> i64 {
    let value, _ = parse_int(digits);
    value
}

fn read(name: const u8[:], out: u8[>..]&) -> bool {
    let start, size = locate(name);
    if size < 0 { return false; }
    let fd = open_self();
    defer { let _ = unix::hx_close(fd); }
    append_range(fd, start, size, out)
}

// The names that start with folder and end with suffix, without both.
fn names(folder: const u8[:], suffix: const u8[:]) -> const u8[:][>..] {
    var out: const u8[:][>..] = [];
    var at = lower_line(folder);
    while at < index.len {
        let name, place = entry(at);
        if !starts_with(name, folder) { break; }
        if ends_with(name, suffix) { out.push(name[folder.len..name.len-suffix.len]); }
        at += name.len+place.len+2;
    }
    out
}
