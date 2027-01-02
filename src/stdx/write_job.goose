// An interactive disk write uses a copy-on-write snapshot. Encoding,
// conflict checks and recovery use the same path as synchronous :write.
namespace disk;
import os;
import stdx.path;
import stdx.fs;
import platform.linux;
import core.chars;

struct Writer { pid: i64 = -1, fd: i64 = -1 }

let UNREPRESENTABLE = "Cannot represent text in the selected encoding";

// With TEXT the data has to be valid UTF-8, which the writer makes sure of.
fn submit(name: const u8[:], data: const u8[:], expected: path::Metadata,
          force: bool, atomic: bool, text: bool = false) -> Writer {
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid != 0 { return Writer { pid: pid, fd: fd[0] }; }

    // Only the writer process enters this block. It exits without running
    // the editor's terminal restoration or service shutdown handlers.
    let _ = unix::hx_worker_isolate(fd[0]);
    var error: u8[>..] = [];
    var stat: u8[256] = [0;256];
    if text && !hx::valid_utf8(data) { let _ = unix::hx_send(UNREPRESENTABLE, fd[0]); }
    else if save(name, data, expected, force, atomic, error) {
        if unix::hx_stat(name, stat[..], 0) == 0 && unix::hx_send(stat[..], fd[0]) == stat.len {
            unix::hx_writer_exit(0);
        }
    } else {
        let _ = unix::hx_send(error, fd[0]);
    }
    unix::hx_writer_exit(1);
    abort("writer did not exit");
}

// Wait only when an operation depends on the result, e.g. writing to the
// same file again. A completed writer owns no descriptor in the editor.
fn finish(w: Writer, wait: bool, saved: path::Metadata&, err: u8[>..]&) -> bool {
    let code = unix::hx_wait(w.pid, if wait { 1 } else { 0 });
    if code == unix::EAGAIN { return false; }
    var reply: u8[8192] = [0;8192];
    let n = unix::hx_receive(reply[..], w.fd);
    let _ = unix::hx_close(w.fd);
    if code == 0 && n == 256 { saved = path::stat_fields(reply[..n]); }
    else if code == 1 && n > 0 { err.append(reply[..n]); }
    else { err.append("File writer exited without reporting a result"); }
    true
}
