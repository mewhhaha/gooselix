import os;
import platform.process;
import platform.linux;

fn worker_isolation(inherited: i64, reader: bool = false) {
    var fd: i32[1] = [-1];
    let child = unix::hx_writer_start(fd[..]);
    if child == 0 {
        let rc = if reader { unix::hx_reader_isolate(fd[0]) } else { unix::hx_worker_isolate(fd[0]) };
        // Linux 5.9 introduced close_range. Older kernels and some
        // emulators lack it. The retained endpoint must work either way.
        if rc == 0 && unix::hx_send("unwanted",inherited) != -9 { unix::hx_writer_exit(1); }
        if rc < 0 && rc != -38 && rc != -1 { unix::hx_writer_exit(2); }
        if reader {
            var names: u8[>..] = [];
            var data: u8[>..] = [];
            if !list_dir("src",names) || names.len == 0 { unix::hx_writer_exit(4); }
            if !read_file("src/test_platform.goose",data) || data.len == 0 { unix::hx_writer_exit(5); }
        }
        if unix::hx_send("ok",fd[0]) != 2 { unix::hx_writer_exit(3); }
        unix::hx_writer_exit(0);
    }
    assert(child > 0);
    assert(unix::hx_wait(child,1) == 0);
    var result: u8[2] = [0;2];
    assert(unix::hx_receive(result[..],fd[0]) == 2);
    assert(result[..] == "ok");
    let _ = unix::hx_close(fd[0]);
}

fn main() {
    let port = proc::free_port();
    assert(port > 0 && port < 65536);
    assert(proc::tcp("127.0.0.256",port) < 0);
    assert(proc::tcp("localhost",port) < 0);
    assert(proc::tcp_begin("127.0.0.1",0) == -22);
    assert(proc::tcp_begin("localhost",65536) == -22);
    assert(proc::tcp_status(0) == -9);
    let waiting = proc::tcp_begin("127.0.0.1",port);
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
    let cancelled = proc::tcp_begin("localhost",port);
    if cancelled > 0 {
        proc::close(cancelled);
        assert(proc::tcp_status(cancelled) == -9);
    }
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    var path: u8[>..] = [];
    assert(unix::cwd(path));
    assert(proc::run("pwd","","/","",out) == 0 && out == "/\n");
    out.clear();
    assert(proc::run("sh","-c\0echo yes; echo no >&2; exit 23",path,"",out,err) == 23);
    assert(out == "yes\n" && err == "no\n");
    out.clear();
    var data: u8[>..] = [];
    data.resize(1000000,'z');
    assert(proc::run("cat","","",data,out) == 0);
    assert(out == data);
    assert(proc::spawn("no-such-bin-xyz","","") < 0);
    let h = proc::spawn("cat","","");
    assert(h > 0);
    worker_isolation(proc::children[h-1].io);
    worker_isolation(proc::children[h-1].io,true);
    assert(proc::send(h,"abc"));
    assert(proc::tcp_status(h) == -9);
    out.clear();
    for _ in 2000 {
        if proc::receive(h,out) != 0 { break; }
        sleep_ms(1);
    }
    assert(out == "abc");
    proc::close(h);
    print("platform tests passed");
}
