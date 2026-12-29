// helix-term/src/commands.rs -- filtering selections through a subprocess.
namespace editor;
import std;
import core.selection;
import core.transaction;
import view.editor;
import platform.process;

fn run_shell(e: const Editor&, cmd: const u8[:], input: const u8[:],
             out: u8[>..]&, err: u8[>..]&) -> i64 {
    var argv: u8[>..] = [];
    if e.config.shell_args.len > 0 {
        argv.append(e.config.shell_args);
        argv.push(0);
    }
    argv.append(cmd);
    return proc::run(e.config.shell,argv,e.cwd,input,out,err);
}

fn shell_selections(e: Editor&, cmd: const u8[:], kind: const u8[:]) {
    let append = kind == "shell_append_output";
    let filter = kind == "shell_keep_pipe";
    let pipe = kind == "shell_pipe" || kind == "shell_pipe_to" || filter;
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    var t = hx::Transaction {};
    for r,i in e.ranges {
        if i == 0 || pipe {
            out.clear();
            err.clear();
            let input = hx::fragment(e.text,r);
            let code = run_shell(e,cmd,if pipe { input } else { "" },out,err);
            if filter {
                if code == 0 { t.selection.push(r); }
                continue;
            }
            if code != 0 && err.len == 0 {
                format(err,"Shell command failed: status ",code);
                fail(e,err);
                return;
            }
            if err.len > 0 { out.clear(); out.append(err); }
            if !ends_with(input,"\n") && ends_with(out,"\n") {
                let _ = out.pop();
                if ends_with(out,"\r") { let _ = out.pop(); }
            }
        }
        let a = if append { hx::hi(r) } else { hx::lo(r) };
        let b = if pipe { hx::hi(r) } else { a };
        let pos = a+t.offset;
        t.selection.push(hx::with_direction(hx::range(pos,pos+out.len),r.anchor <= r.head));
        hx::change(t,a,b,out);
    }
    if kind == "shell_pipe_to" { return; }
    if filter && t.selection.len == 0 { fail(e,"No selections remaining"); return; }
    let _ = apply(e,t);
}
