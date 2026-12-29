import os;
import platform.process;
import platform.linux;

fn main() {
    let port = proc::free_port();
    assert(port > 0 && port < 65536);
    assert(proc::tcp("127.0.0.256",port) < 0);
    assert(proc::tcp("localhost",port) < 0);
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
    assert(h > 0 && proc::send(h,"abc"));
    out.clear();
    for _ in 2000 {
        if proc::receive(h,out) != 0 { break; }
        sleep_ms(1);
    }
    assert(out == "abc");
    proc::close(h);
    print("platform tests passed");
}
