// helix-term/src/commands.rs -- filtering selections through a subprocess.
namespace editor;
import std;
import stdx.string_list;
import stdx.path;
import core.selection;
import core.transaction;
import view.editor;
import view.encoding;
import platform.process;
import platform.linux;

fn shell_arguments(e: const Editor&, cmd: const u8[:], argv: u8[>..]&, err: u8[>..]&) -> bool {
    if !e.config.shell_present { err.append("No shell set"); return false; }
    if contains(cmd, 0) || !string_list::usable(e.config.shell) || !string_list::usable(e.config.shell_args) {
        err.append("nul byte found in provided data");
        return false;
    }
    argv.append(e.config.shell_args);
    argv.append(cmd);
    argv.push(0);
    return true;
}

fn shell_output(status: i64, stdout: const u8[:], stderr: const u8[:],
                out: u8[>..]&, err: u8[>..]&) -> bool {
    if status < 0 {
        if status == -27 { err.append("Shell output exceeds size limit"); }
        else { path::os_error(err, status); }
        return false;
    }
    // Helix treats stderr as the result, even on a nonzero exit status.
    if stderr.len == 0 && status != 0 {
        err.append("Shell command failed");
        if status <= 255 { format(err, ": status ", status); }
        return false;
    }
    let first = out.len;
    if !encoding::append_lossy_checked(if stderr.len > 0 { stderr } else { stdout }, out) {
        out.pop_n(out.len-first);
        err.append("Shell output exceeds size limit");
        return false;
    }
    return true;
}

fn run_shell(e: const Editor&, cmd: const u8[:], input: const u8[:],
             out: u8[>..]&, err: u8[>..]&, pipe: bool = false) -> bool {
    var argv: u8[>..] = [];
    if !shell_arguments(e, cmd, argv, err) { return false; }
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    let status = proc::run(e.config.shell, argv, e.cwd, input, stdout, stderr,
                             if pipe { proc::Mode.Filter } else { proc::Mode.Shell });
    return shell_output(status, stdout, stderr, out, err);
}

fn shell_selections(e: Editor&, cmd: const u8[:], action: ShellAction) {
    let filter = action == ShellAction.Keep;
    let replace = action == ShellAction.Pipe;
    let pipe = match action { Pipe, PipeTo, Keep => true, Insert, Append => false };
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    var t = hx::Transaction {};
    for r, i in e.ranges {
        if i == 0 || pipe {
            out.clear();
            err.clear();
            let input = hx::fragment(active_text(e), r);
            let ok = run_shell(e, cmd, if pipe { input } else { "" }, out, err, pipe);
            if filter {
                if ok {
                    if i >= e.primary && t.primary < 0 { t.primary = t.selection.len; }
                    t.selection.push(r);
                }
                continue;
            }
            if !ok { fail(e, err); return; }
            if action == ShellAction.PipeTo { continue; }
            if !ends_with(input, "\n") && ends_with(out, "\n") {
                let _ = out.pop();
                if ends_with(out, "\r") { let _ = out.pop(); }
            }
        }
        if out.len > unix::document_limit()-t.data.len {
            fail(e, "Shell output exceeds size limit");
            return;
        }
        let a = if action == ShellAction.Append { hx::hi(r) } else { hx::lo(r) };
        let b = if replace { hx::hi(r) } else { a };
        let pos = a+t.offset;
        t.selection.push(hx::with_direction(hx::range(pos, pos+out.len), r.anchor <= r.head));
        hx::change(t, a, b, out);
    }
    if action == ShellAction.PipeTo { return; }
    if filter {
        if t.selection.len == 0 { fail(e, "No selections remaining"); return; }
        if t.primary < 0 { t.primary = t.selection.len-1; }
    }
    if apply(e, t) && !filter { checkpoint(e); }
}
