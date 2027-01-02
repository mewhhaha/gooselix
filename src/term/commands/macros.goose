// helix-term/src/commands.rs and application.rs. Replays use an explicit
// stack: a macro invoked by a macro runs before its caller resumes.
namespace editor;
import std;
import platform.linux;
import view.editor;
import view.document;
import term.keymap.default;
import view.register;
import term.keymap;

fn record_key(e: Editor&, key: const u8[:], shifted: bool) -> bool {
    e.record_start = e.macro_keys.len;
    if key.len+8 > unix::document_limit()-e.record_start {
        var encoded: u8[>..] = [];
        keys::encode(key, encoded, shifted);
        if encoded.len > unix::document_limit()-e.record_start {
            e.recording = -1;
            e.macro_keys.clear();
            fail(e, "Macro recording exceeds the size limit for this build");
            return false;
        }
        e.macro_keys.append(encoded);
    } else { keys::encode(key, e.macro_keys, shifted); }
    true
}

fn record_macro(e: Editor&) {
    var msg: u8[>..] = [];
    if e.recording >= 0 {
        let name = e.recording;
        e.recording = -1;
        if e.record_start < e.macro_keys.len { e.macro_keys.pop_n(e.macro_keys.len-e.record_start); }
        if !reg::set(e.registers, name, e.macro_keys) { fail(e, e.registers.error); return; }
        msg.append("Recorded to register [");
        push_utf8(msg, name);
    } else {
        // record_macro takes the command register. A later command
        // in the same binding therefore sees its default register.
        e.recording = selected_register(e, '@');
        e.register = -1;
        e.macro_keys.clear();
        msg.append("Recording to register [");
        push_utf8(msg, e.recording);
    }
    msg.push(']');
    message(e, msg);
}

// MappableCommand::Macro shares the @ guard with replay_macro. It
// always schedules its keys once, independently of a command count.
fn macro_active(e: Editor&, source: ReplaySource) -> bool {
    fn guarded(source: ReplaySource) -> ReplaySource {
        match source { Mapping => ReplaySource.Register { '@' }, _ => source, }
    }
    var active = false;
    for frame in e.replaying { if guarded(frame.source) == guarded(source) { active = true; } }
    if !active { return false; }
    var msg: u8[>..] = [];
    match source {
        Mapping => msg.append("Cannot execute macro because the [@] register is already playing a macro"),
        Register of => {
            msg.append("Cannot replay from register [");
            push_utf8(msg, of.name);
            msg.append("] because already replaying from same register");
        },
        Dot => msg.append("Cannot replay a recursive key mapping"),
    }
    fail(e, msg);
    true
}

fn queue_macro(e: Editor&, source: ReplaySource, macro: const u8[:], n: i64) {
    let dot = source == ReplaySource.Dot;
    if macro_active(e, source) || (macro.len == 0 && !dot) { return; }
    // A nested macro may read the entire selection through the virtual
    // dot register even when the caller already owns that many bytes.
    if macro.len > unix::document_limit()-e.queued.len || e.replaying.len >= unix::document_limit()/48 {
        fail(e, "Macro replay exceeds the size limit for this build");
        return;
    }
    var key: u8[>..] = [];
    var pos = 0;
    var error: u8[>..] = [];
    while pos < macro.len {
        pos = keys::parse_key(macro, pos, key, error, source == ReplaySource.Mapping || dot);
        if pos < 0 {
            var msg: u8[>..] = [];
            format(msg, "Invalid macro: ", error);
            fail(e, msg);
            return;
        }
    }
    let a = e.queued.len;
    e.queued.append(macro);
    let index = e.replaying.len;
    let frame = Replay { source: source, first: a, pos: a, end: e.queued.len, remaining: n, enter: dot };
    e.replaying.push(frame);
    // Mapped macros are compositor callbacks. Dot, including its whole
    // count, is one editor event. Defer its callbacks in registration
    // order while leaving their registers marked as active.
    if index > 0 && e.replaying[index-1].source == ReplaySource.Dot {
        let start = e.replaying[index-1].first;
        var pos = index-1;
        while pos > 0 && e.replaying[pos-1].first > start { pos -= 1; }
        for j in index-pos { e.replaying[index-j] = e.replaying[index-j-1]; }
        e.replaying[pos] = frame;
    }
}

fn replay_macro(e: Editor&) {
    let name = selected_register(e, '@');
    let source = ReplaySource.Register { name };
    if macro_active(e, source) { return; }
    var values = reg::Values {};
    read_register(e, name, values);
    if values.items.len != 1 {
        var msg: u8[>..] = [];
        msg.append("Register [");
        push_utf8(msg, name);
        msg.append("] empty");
        fail(e, msg);
        return;
    }
    queue_macro(e, source, reg::get(values, 0), count(e));
}

// A recorded single movement key can run as one counted motion when
// normalization cannot change an intermediate target. Word motions and
// vertical movements, for example, can merge cursors along the way and
// must see the selection produced by every preceding step.
enum MotionReplay { Other, Counted, UntilStable }

fn motion_replay(e: const Editor&, key: const u8[:]) -> MotionReplay {
    if e.mode != Mode.Normal || e.prefix.len != 0 || e.pending != keys::Waiting.None ||
       picking(e) || prompting(e) || e.count > 0 { return MotionReplay.Other; }
    let command, found = keys::default_command(e.config, Mode.Normal, key);
    if !found { return MotionReplay.Other; }
    match command {
        Insert c => if c.insert == keys::Insert.NormalMode { MotionReplay.Counted } else { MotionReplay.Other },
        // The default keys of Normal mode do not extend.
        Move c => match c.motion {
            Char, LineStart, LineEnd => MotionReplay.Counted,
            VisualLine => MotionReplay.UntilStable,
            Word m => if m.words == keys::Words.Sub || (m.end && !m.forward) { MotionReplay.Other }
                      else { MotionReplay.UntilStable },
            _ => MotionReplay.Other,
        },
        Select c => match c.selection {
            LineBounds => MotionReplay.Counted,
            ExtendLines => MotionReplay.UntilStable,
            _ => MotionReplay.Other,
        },
        _ => MotionReplay.Other,
    }
}

fn next_replay(e: Editor&, key: u8[>..]&, check_stable: bool&) -> bool {
    check_stable = false;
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
                e.replaying[i].enter = frame.source == ReplaySource.Dot;
                // The event list was cloned for this iteration. A mapping
                // which re-enters Insert can clear it for later iterations.
                if frame.source == ReplaySource.Dot && e.last_insert.len == 0 { e.replaying[i].end = frame.first; }
                e.replaying[i].remaining -= 1;
            } else {
                let _ = e.replaying.pop();
                // Deferred callbacks own later slices in the same arena.
                var end = 0;
                for active in e.replaying { end = max(end, active.end); }
                e.queued.pop_n(e.queued.len-end);
            }
            continue;
        }
        let next = keys::parse_macro(e.queued[..frame.end], frame.pos, key);
        if next < 0 {
            e.replaying.clear();
            e.queued.clear();
            fail(e, "Invalid macro");
            return false;
        }
        let recorded = match frame.source { Register => true, _ => false };
        if recorded && frame.remaining > 1 && frame.pos == frame.first && next == frame.end {
            let strategy = motion_replay(e, key);
            if strategy == MotionReplay.Counted {
                e.count = frame.remaining;
                e.replaying[i].remaining = 1;
            } else if strategy == MotionReplay.UntilStable { check_stable = true; }
        }
        e.replaying[i].pos = next;
        return true;
    }
    false
}
