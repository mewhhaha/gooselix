// Stream a regular file into wtime's digest. Helix workspace records
// include the byte length before each field. Grammar stamps use the
// unframed bytes of each parser input.
namespace disk;
import binary;
import stdx.path;
import stdx.fs;
import stdx.wtime.digest;
import platform.linux;

fn hash_length(state: wrt::Sha256&, size: i64) {
    var bytes: u8[>..] = [];
    binary::write_u64le(bytes, size as u64);
    wrt::sha256_update(state, bytes);
}

// Read the size and the bytes from the same descriptor. An incomplete
// or changed file must not grant trust to a partial configuration.
fn hash_file(state: wrt::Sha256&, name: const u8[:], framed: bool,
             keep: bool, snapshot: u8[>..]&) -> bool {
    let fd = unix::hx_open(name, unix::O_NONBLOCK, 0);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    let meta = path::descriptor(fd);
    if !path::regular(meta) || meta.size < 0 { return false; }
    if keep && meta.size > unix::document_limit()-snapshot.len { return false; }
    if framed { hash_length(state, meta.size); }
    var chunk: u8[32768] = [0;32768];
    var left = meta.size;
    loop {
        let n = unix::hx_read(chunk[..], fd);
        if n == 0 { return left == 0 && same(meta, path::descriptor(fd)); }
        if n < 0 || n > left { return false; }
        wrt::sha256_update(state, chunk[..n]);
        if keep { snapshot.append(chunk[..n]); }
        left -= n;
    }
}
