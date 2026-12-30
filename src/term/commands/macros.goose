// helix-term/src/commands.rs and application.rs. Replays use an explicit
// stack: a macro invoked by a macro runs before its caller resumes.
namespace editor;
import std;
import view.editor;
import view.register;
import term.keymap;

fn record_macro(e: Editor&) {
    var msg: u8[>..] = [];
    if e.recording >= 0 {
        let name = e.recording;
        e.recording = -1;
        if e.record_start < e.macro_keys.len { e.macro_keys.pop_n(e.macro_keys.len-e.record_start); }
        if !reg::set(e.registers,name,e.macro_keys) {
            register_write_error(e,name,msg);
            fail(e,msg);
            return;
        }
        msg.append("Recorded to register [");
        push_utf8(msg,name);
    } else {
        e.recording = selected_register(e,'@');
        e.macro_keys.clear();
        msg.append("Recording to register [");
        push_utf8(msg,e.recording);
    }
    msg.push(']');
    message(e,msg);
}

fn queue_macro(e: Editor&, name: i64, macro: const u8[:], n: i64) {
    if macro.len == 0 && name != -3 { return; }
    for frame in e.replaying {
        if frame.name == name {
            var msg: u8[>..] = [];
            if name >= 0 {
                msg.append("Cannot replay from register [");
                push_utf8(msg,name);
                msg.append("] because already replaying from same register");
            } else { msg.append("Cannot replay a recursive key mapping"); }
            fail(e,msg);
            return;
        }
    }
    var key: u8[>..] = [];
    var pos = 0;
    var error: u8[>..] = [];
    while pos < macro.len {
        pos = keys::parse_key(macro,pos,key,error,name < 0);
        if pos < 0 {
            var msg: u8[>..] = [];
            format(msg,"Invalid macro: ",error);
            fail(e,msg);
            return;
        }
    }
    let a = e.queued.len;
    e.queued.append(macro);
    e.replaying.push(Replay { name:name, first:a, pos:a, end:e.queued.len, remaining:n, enter:name == -3 });
}

fn replay_macro(e: Editor&) {
    let name = selected_register(e,'@');
    var values = reg::Values {};
    read_register(e,name,values);
    if values.items.len != 1 {
        var msg: u8[>..] = [];
        msg.append("Register [");
        push_utf8(msg,name);
        msg.append("] empty");
        fail(e,msg);
        return;
    }
    queue_macro(e,name,reg::get(values,0),count(e));
}

fn next_replay(e: Editor&, key: u8[>..]&) -> bool {
    while e.replaying.len > 0 {
        let i = e.replaying.len-1;
        let frame = e.replaying[i];
        // Dot starts each iteration with the command that actually
        // entered insert mode, even when it came from a key sequence.
        if frame.enter {
            key.clear();
            e.replaying[i].enter = false;
            return true;
        }
        if frame.pos >= frame.end {
            if frame.remaining > 1 {
                e.replaying[i].pos = frame.first;
                e.replaying[i].enter = frame.name == -3;
                // The event list was cloned for this iteration. A mapping
                // which re-enters Insert can clear it for later iterations.
                if frame.name == -3 && e.last_insert.len == 0 { e.replaying[i].end = frame.first; }
                e.replaying[i].remaining -= 1;
            } else {
                e.queued.pop_n(e.queued.len-frame.first);
                let _ = e.replaying.pop();
            }
            continue;
        }
        let next = keys::parse_macro(e.queued[..frame.end],frame.pos,key);
        if next < 0 {
            e.replaying.clear();
            e.queued.clear();
            fail(e,"Invalid macro");
            return false;
        }
        e.replaying[i].pos = next;
        return true;
    }
    return false;
}
