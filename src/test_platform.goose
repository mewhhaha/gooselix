import stdx.cpu;
import os;
import platform.process;
import platform.socket;
import platform.linux;

fn worker_isolation(inherited: i64, reader: bool = false) {
    var fd: i32[1] = [-1];
    let child = unix::hx_writer_start(fd[..]);
    if child == 0 {
        let rc = if reader { unix::hx_reader_isolate(fd[0]) } else { unix::hx_worker_isolate(fd[0]) };
        // Linux 5.9 introduced close_range. Older kernels and some
        // emulators lack it. The retained endpoint must work either way.
        if rc == 0 && unix::hx_send("unwanted", inherited) != -9 { unix::hx_writer_exit(1); }
        if rc < 0 && rc != -38 && rc != -1 { unix::hx_writer_exit(2); }
        if reader {
            var names: u8[>..] = [];
            var data: u8[>..] = [];
            if !list_dir("src", names) || names.len == 0 { unix::hx_writer_exit(4); }
            if !read_file("src/test_platform.goose", data) || data.len == 0 { unix::hx_writer_exit(5); }
        }
        if unix::hx_send("ok", fd[0]) != 2 { unix::hx_writer_exit(3); }
        unix::hx_writer_exit(0);
    }
    assert(child > 0);
    assert(unix::hx_wait(child, 1) == 0);
    var result: u8[2] = [0;2];
    assert(unix::hx_receive(result[..], fd[0]) == 2);
    assert(result[..] == "ok");
    let _ = unix::hx_close(fd[0]);
}

fn socket_literals() {
    var bytes: u8[..16] = [];
    assert(net::address("192.0.2.1", bytes) == 0 && bytes == "\xc0\0\x02\x01");
    assert(net::address("localhost", bytes) == 0 && bytes == "\x7f\0\0\x01");
    assert(net::address("[::]", bytes) == 0 && bytes.len == 16);
    for b in bytes { assert(b == 0); }
    assert(net::address("[::1]", bytes) == 0 && bytes.len == 16 && bytes[15] == 1);
    assert(net::address("[fe80::aBcD%4294967295]", bytes) == 4294967295);
    assert(bytes[..2] == "\xfe\x80" && bytes[14..] == "\xab\xcd");
    assert(net::address("[::ffff:192.0.2.129]", bytes) == 0);
    assert(bytes[10..] == "\xff\xff\xc0\0\x02\x81");
    assert(net::address("[1:2:3:4:5:6:7:8]", bytes) == 0);
    for i in 8 { assert(bytes[2*i] == 0 && bytes[2*i+1] == i+1); }
    for host in ["", "127.0.0.01", "0.0.1", "1.2.3.4.", "1111.2.3.4", "1.256.3.4", "1..2.3",
                 "[0.0.0.0]", "[]", "[:]", "[:::]", "[::1:]", "[::1::]", "[1::2:3::4]",
                 "[1:2:3:4:5:6:7]", "[1:2:3:4:5:6:7:8::]", "[1:2:3:4:5:6:7:8:9]",
                 "[1:2:3:4:5:6:7:8:127.0.0.1]", "[::1%]", "[::%eth0]", "[::%4294967296]",
                 "[::1%4%5]", "[::abcde]", "[::gh]", "[::1", "::1", "[::192.0.2.4:5]"] {
        assert(net::address(host, bytes) < 0);
    }
}

fn main() {
    assert(cpu::parallelism() >= 1);
    assert(cpu::limit(8, "max 100000") == 8);
    assert(cpu::limit(4, "900000 100000") == 4);
    assert(cpu::limit(8, "200000 100000\n") == 2);
    assert(cpu::limit(8, "10000 100000") == 1);
    assert(cpu::limit(8, "not-a-quota") == 8);
    assert(cpu::workers(1) == 1 && cpu::workers(5) == 2 && cpu::workers(16) == 4);
    assert(cpu::auxiliary_workers(5) == 1 && cpu::auxiliary_workers(16) == 2);
    socket_literals();
    let port = proc::free_port();
    assert(port > 0 && port < 65536);
    assert(proc::tcp("127.0.0.256", port) < 0);
    assert(proc::tcp("localhost", port) < 0);
    assert(proc::tcp_begin("127.0.0.1", 0) == -22);
    assert(proc::tcp_begin("localhost", 65536) == -22);
    assert(proc::tcp_status(0) == -9);
    let waiting = proc::tcp_begin("127.0.0.1", port);
    if waiting > 0 {
        var rc = -115;
        for _ in 2000 {
            rc = proc::tcp_status(waiting);
            if rc != -115 { break; }
            sleep_ms(1);
        }
        assert(rc == -111);
        proc::close(waiting);
        assert(proc::tcp_status(waiting) == -9);
    } else { assert(waiting == -111); }
    let cancelled = proc::tcp_begin("localhost", port);
    if cancelled > 0 {
        proc::close(cancelled);
        assert(proc::tcp_status(cancelled) == -9);
    }
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    var path: u8[>..] = [];
    assert(unix::cwd(path));
    assert(proc::run("pwd", "", "/", "", out) == 0 && out == "/\n");
    out.clear();
    assert(proc::run("sh", "-c\0echo yes; echo no >&2; exit 23", path, "", out, err) == 23);
    assert(out == "yes\n" && err == "no\n");
    out.clear();
    var data: u8[>..] = [];
    data.resize(1000000, 'z');
    assert(proc::run("cat", "", "", data, out) == 0);
    assert(out == data);
    assert(proc::spawn("no-such-bin-xyz", "", "") < 0);
    let h = proc::spawn("cat", "", "");
    assert(h > 0);
    worker_isolation(proc::children[h-1].io);
    worker_isolation(proc::children[h-1].io, true);
    assert(proc::send(h, "abc"));
    assert(proc::tcp_status(h) == -9);
    out.clear();
    for _ in 2000 {
        if proc::receive(h, out) != 0 { break; }
        sleep_ms(1);
    }
    assert(out == "abc");
    proc::close(h);
    print("platform tests passed");
}
