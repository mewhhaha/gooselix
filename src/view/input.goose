// Port of helix-view/src/input.rs and keyboard.rs. Decode one terminal event
// from a byte stream, leaving any subsequent events for the next iteration.
// Keys are kept in the same spelling used by the command trie.
namespace tui;
import std;
import core.chars;
import tui.backend.protocol;

let SHIFT = 1;
let ALT = 2;
let CONTROL = 4;
let SUPER = 8;
let PASTE_START: const u8[:] = "\x1b[200~";
let PASTE_END: const u8[:] = "\x1b[201~";

fn modifiers(key: u8[>..]&, bits: i64) {
    if (bits & SUPER) != 0 { key.append("Meta-"); }
    if (bits & ALT) != 0 { key.append("A-"); }
    if (bits & CONTROL) != 0 { key.append("C-"); }
    if (bits & SHIFT) != 0 { key.append("S-"); }
}

fn character(key: u8[>..]&, cp: i64, bits: i64) {
    if cp < 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) { return; }
    if cp == 0 { modifiers(key, bits | CONTROL); key.append("space"); return; }
    if cp == 9 { modifiers(key, bits); key.append("tab"); return; }
    if cp == 13 { modifiers(key, bits); key.append("ret"); return; }
    if cp == 27 { modifiers(key, bits); key.append("esc"); return; }
    if cp == 127 { modifiers(key, bits); key.append("backspace"); return; }
    if cp == 32 { modifiers(key, bits); key.append("space"); return; }
    if cp < 32 {
        modifiers(key, bits | CONTROL);
        // termina::parse_event maps the four trailing C0 controls to
        // Ctrl-4 through Ctrl-7, including when prefixed by Alt.
        push_utf8(key, if cp <= 26 { cp + 96 } else { cp - 28 + '4' });
        return;
    }
    modifiers(key, bits);
    push_utf8(key, cp);
}

// UTF-8 input can cross read boundaries. Incomplete scalars wait for more
// bytes. termina drops malformed input. Unlike it, keep the following key.
fn decode_char(bytes: const u8[:], final: bool, key: u8[>..]&, bits: i64, shifted: bool&) -> i64 {
    let c: i64 = bytes[0];
    if c < 128 { shifted = hx::char_is_uppercase(c); character(key, c, bits); return 1; }
    var n = 1;
    var cp = 0;
    var lo = 0x80;
    var hi = 0xbf;
    if c >= 0xc2 && c <= 0xdf { n = 2; cp = c & 31; }
    else if c >= 0xe0 && c <= 0xef {
        n = 3; cp = c & 15;
        if c == 0xe0 { lo = 0xa0; }
        if c == 0xed { hi = 0x9f; }
    } else if c >= 0xf0 && c <= 0xf4 {
        n = 4; cp = c & 7;
        if c == 0xf0 { lo = 0x90; }
        if c == 0xf4 { hi = 0x8f; }
    } else { return 1; }
    for i in 1..n {
        if i >= bytes.len && !final { return 0; }
        if i >= bytes.len || bytes[i] < lo || bytes[i] > hi { return i; }
        let b: i64 = bytes[i];
        cp = cp * 64 + (b & 63);
        lo = 0x80; hi = 0xbf;
    }
    shifted = hx::char_is_uppercase(cp);
    character(key, cp, bits);
    n
}

fn function_key(key: u8[>..]&, code: i64, bits: i64) {
    let name: const u8[:] = match code {
        1, 7 => "home",
        2 => "ins",
        3 => "del",
        4, 8 => "end",
        5 => "pageup",
        6 => "pagedown",
        11 => "F1",
        12 => "F2",
        13 => "F3",
        14 => "F4",
        15 => "F5",
        17 => "F6",
        18 => "F7",
        19 => "F8",
        20 => "F9",
        21 => "F10",
        23 => "F11",
        24 => "F12",
        // Keep the aliases from termina::parse_csi_special_key_code.
        25, 28 => "F13",
        26, 29, 31 => "F14",
        32 => "F15",
        33 => "F16",
        34 => "F17",
        _ => "",
    };
    if name.len != 0 { modifiers(key, bits); key.append(name); }
}

// EditorView::canonicalize_key drops Shift for character keys after
// termina has applied the optional alternate scalar. Guessing an ASCII
// capital here changes actions for terminals without alternate keys.
fn kitty_char(key: u8[>..]&, cp: i64, bits: i64) {
    if cp < 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) { return; }
    modifiers(key,bits & ~SHIFT);
    if cp == ' ' { key.append("space"); }
    else { push_utf8(key,cp); }
}

fn kitty_key(key: u8[>..]&, cp: i64, shifted: i64, mask: i64) {
    if cp < 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) { return; }
    let bits = mask | (match cp {
        57441, 57447 => SHIFT, 57442, 57448 => CONTROL,
        57443, 57449 => ALT, 57444, 57450 => SUPER, _ => 0,
    });
    if (bits & SHIFT) != 0 && shifted >= 0 && shifted <= 0x10ffff &&
       !(shifted >= 0xd800 && shifted <= 0xdfff) {
        kitty_char(key,shifted,bits);
        return;
    }
    if cp == 9 || cp == 13 || cp == 27 || cp == 127 { character(key,cp,bits); return; }
    if cp >= 57376 && cp <= 57398 {
        modifiers(key, bits);
        format(key, "F", cp - 57363);
        return;
    }
    if cp >= 57399 && cp <= 57408 { kitty_char(key, cp - 57399 + 48, bits); return; }
    let name: const u8[:] = match cp {
        57358 => "capslock", 57359 => "scrolllock", 57360 => "numlock",
        57361 => "printscreen", 57362 => "pause", 57363 => "menu",
        57409 => ".", 57410 => "/", 57411 => "*", 57412 => "-",
        57413 => "+", 57414 => "ret", 57415 => "=", 57416 => ",",
        57417 => "left", 57418 => "right", 57419 => "up", 57420 => "down",
        57421 => "pageup", 57422 => "pagedown", 57423 => "home", 57424 => "end",
        57425 => "ins", 57426 => "del", 57427 => "keypadbegin",
        57428 => "play", 57429 => "pausemedia", 57430 => "playpause",
        57431 => "reverse", 57432 => "stop", 57433 => "fastforward",
        57434 => "rewind", 57435 => "tracknext", 57436 => "trackprevious",
        57437 => "record", 57438 => "lowervolume", 57439 => "raisevolume",
        57440 => "mutevolume", 57441 => "leftshift", 57442 => "leftcontrol",
        57443 => "leftalt", 57444 => "leftsuper", 57445 => "lefthyper",
        57446 => "leftmeta", 57447 => "rightshift", 57448 => "rightcontrol",
        57449 => "rightalt", 57450 => "rightsuper", 57451 => "righthyper",
        57452 => "rightmeta", 57453 => "isolevel3shift", 57454 => "isolevel5shift",
        _ => "",
    };
    if name.len == 0 { kitty_char(key,cp,bits); }
    else if name.len == 1 { kitty_char(key,name[0],bits); }
    else { modifiers(key,bits); key.append(name); }
}

fn mouse_event(key: u8[>..]&, code: i64, x: i64, y: i64, released: bool) {
    if x < 1 || y < 1 { return; }
    if code < 0 || code > 127 || code & 98 == 98 { return; }
    let button = code & 3;
    key.append("mouse-");
    if (code & 96) == 96 { key.append("move"); }
    else if (code & 64) != 0 {
        key.append(match button {
            0 => "scroll-up", 1 => "scroll-down", 2 => "scroll-left", _ => "scroll-right",
        });
    } else if (code & 32) != 0 {
        key.append(match button {
            0 => "drag", 1 => "drag-middle", 2 => "drag-right", _ => "move",
        });
    } else {
        // SGR identifies which button was released. The legacy protocol
        // sends a generic button 3 release and cannot distinguish them.
        if (code & 28) == 8 { key.append("alt-"); }
        if released || button == 3 {
            key.append(match button { 1 => "release-middle", 2 => "release-right", _ => "release", });
        } else {
            key.append(match button { 0 => "left", 1 => "middle", _ => "right", });
        }
    }
    format(key, ":", x - 1, ":", y - 1);
}

enum Button { Left, Middle, Right }

enum Mouse {
    Down { button: Button },
    Up { button: Button },
    Drag { button: Button },
    Scroll { toward: Direction },
    Move,
}

struct MouseEvent { mouse: Mouse = Mouse.Move, alt: bool = false, x: i64 = 0, y: i64 = 0 }

struct MouseName { name: const u8[:], mouse: Mouse }

let MOUSE_NAMES: MouseName[14] = [
    MouseName { "left", Mouse.Down { Button.Left } },
    MouseName { "middle", Mouse.Down { Button.Middle } },
    MouseName { "right", Mouse.Down { Button.Right } },
    MouseName { "release", Mouse.Up { Button.Left } },
    MouseName { "release-middle", Mouse.Up { Button.Middle } },
    MouseName { "release-right", Mouse.Up { Button.Right } },
    MouseName { "drag", Mouse.Drag { Button.Left } },
    MouseName { "drag-middle", Mouse.Drag { Button.Middle } },
    MouseName { "drag-right", Mouse.Drag { Button.Right } },
    MouseName { "scroll-up", Mouse.Scroll { Direction.Up } },
    MouseName { "scroll-down", Mouse.Scroll { Direction.Down } },
    MouseName { "scroll-left", Mouse.Scroll { Direction.Left } },
    MouseName { "scroll-right", Mouse.Scroll { Direction.Right } },
    MouseName { "move", Mouse.Move },
];

fn parse_mouse(key: const u8[:]) -> MouseEvent, bool {
    if !starts_with(key, "mouse-") { return MouseEvent {}, false; }
    let text, xy, _ = split_once(key[6..], ':');
    let xs, ys, _ = split_once(xy, ':');
    let x, valid_x = parse_int(xs);
    let y, valid_y = parse_int(ys);
    let alt = starts_with(text, "alt-");
    let name = if alt { text[4..] } else { text };
    for known in MOUSE_NAMES {
        if known.name != name { continue; }
        return MouseEvent { mouse: known.mouse, alt: alt, x: x, y: y }, valid_x && valid_y && x >= 0 && y >= 0;
    }
    return MouseEvent {}, false;
}

// The keys that SS3 and CSI share. SS3 R is F3, and CSI R the cursor position.
fn cursor_key(last: u8) -> const u8[:] {
    match last {
        'A' => "up", 'B' => "down", 'C' => "right", 'D' => "left",
        'F' => "end", 'H' => "home",
        'P' => "F1", 'Q' => "F2", 'S' => "F4", _ => "",
    }
}

// Parse the CSI sequences that termina knows, including Kitty's. Unknown
// terminal responses are consumed as a unit.
fn control_sequence(body: const u8[:], last: u8, key: u8[>..]&, shift: bool&) {
    if body.len != 0 && body[0] == '?' { private_report(body[1..],last); return; }
    let mouse = body.len != 0 && body[0] == '<';
    var fields: i64[3] = [0, 0, 0];
    var field = 0;
    var extra = 0;
    var shifted = -1;
    var event = 0;
    for i in (if mouse { 1 } else { 0 })..body.len {
        let c = body[i];
        if c == ';' { field += 1; extra = 0; }
        else if c == ':' { extra += 1; }
        else if c >= '0' && c <= '9' {
            let digit: i64 = c - '0';
            if field < 3 && extra == 0 {
                fields[field] = min(9999999, fields[field] * 10 + digit);
            } else if field == 0 && extra == 1 { shifted = min(9999999, max(0,shifted) * 10 + digit); }
            else if field == 1 && extra == 1 { event = min(9999999, event * 10 + digit); }
        } else { return; }
    }
    if event == 3 { return; } // Key release
    if mouse {
        if last == 'M' || last == 'm' {
            mouse_event(key, fields[0], fields[1], fields[2], last == 'm');
        }
        return;
    }
    if last == 'M' && field == 2 && fields[0] >= 32 {
        mouse_event(key, fields[0] - 32, fields[1], fields[2], false);
        return;
    }
    let bits = max(0, fields[1] - 1);
    if last == 'u' && body.len > 0 && body[0] >= '0' && body[0] <= '9' {
        kitty_key(key, fields[0], shifted, bits);
        // Kitty's alternate scalar absorbs Shift. Without one the
        // original event retains it, even for an unmodified base letter.
        shift = (bits & SHIFT) != 0 && (shifted < 0 || shifted > 0x10ffff ||
                                      (shifted >= 0xd800 && shifted <= 0xdfff));
        return;
    }
    if last == '~' { function_key(key, fields[0], bits); return; }
    if body.len == 0 && (last == 'Z' || last == 'I' || last == 'O') {
        key.append(match last { 'Z' => "S-tab", 'I' => "focus", _ => "blur", });
        return;
    }
    let name = cursor_key(last);
    if name.len == 0 { return; }
    // Older terminals omit the initial "1;" when reporting a modified
    // arrow or function key. termina uses the final parameter digit.
    let tail = if body.len > 0 { body[body.len-1] } else { 0 };
    if field == 0 && tail >= '1' && tail <= '9' {
        modifiers(key,bits | (tail-'1'));
    } else { modifiers(key,bits); }
    key.append(name);
}

// Only an isolated or a doubled Escape can be either a key or the start of another
// event. Keep Alt-_ usable too, as it shares its prefix with Kitty graphics.
// Other control sequences and UTF-8 scalars can span arbitrarily slow reads.
fn escape_timeout(bytes: const u8[:]) -> bool {
    bytes == "\x1b" || bytes == "\x1b_" || bytes == "\x1b\x1b"
}

struct InputDecoder {
    // The command trie uses canonical key names, but a macro stores the
    // raw Shift bit which termina infers for legacy uppercase characters.
    shifted_char: bool = false,
    paste_at: i64 = 0,
    report_at: i64 = 0,
    discard_report: bool = false,
    escape: bool = false,
}

// OSC and DCS include responses to queries made by another application
// before the editor started. Read the entire reply, including unfamiliar
// payloads. Above 8 KiB release the buffered prefix and keep discarding
// through the terminator so the rest cannot be interpreted as keystrokes.
fn read_report(d: InputDecoder&, bytes: const u8[:]) -> i64 {
    let first = if d.discard_report { 0 } else { max(2,d.report_at) };
    for i in first..bytes.len {
        let st = d.escape && bytes[i] == '\\';
        d.escape = bytes[i] == 27;
        if !st && bytes[i] != 7 { continue; }
        if !d.discard_report && i < 8192 {
            string_report(bytes[..(if st { i-1 } else { i })]);
        }
        d = InputDecoder {};
        return i+1;
    }
    if d.discard_report || bytes.len >= 8192 {
        d.discard_report = true;
        return bytes.len;
    }
    d.report_at = bytes.len;
    0
}

// Returns the byte count consumed, or zero when another read is required.
// final resolves an isolated ESC on timeout. A bracketed paste always waits
// for its closing delimiter so a stalled paste can never execute commands.
fn decode(bytes: const u8[:], final: bool, key: u8[>..]&) -> i64 {
    var decoder = InputDecoder {};
    decode(decoder,bytes,final,key)
}

fn decode(d: InputDecoder&, bytes: const u8[:], final: bool, key: u8[>..]&) -> i64 {
    key.clear();
    d.shifted_char = false;
    if bytes.len == 0 { return 0; }
    if d.discard_report { return read_report(d,bytes); }
    if bytes[0] != 27 { return decode_char(bytes, final, key, 0, d.shifted_char); }
    if bytes.len == 1 {
        if !final { return 0; }
        key.append("esc"); return 1;
    }
    if starts_with(bytes, PASTE_START) {
        // Search each new chunk once, retaining enough trailing bytes
        // to recognize an end marker split across two tty reads.
        let scan = max(PASTE_START.len,d.paste_at);
        let end = find(bytes[scan..], PASTE_END);
        if end < 0 {
            d.paste_at = bytes.len-PASTE_END.len+1;
            return 0;
        }
        d.paste_at = 0;
        key.append("paste");
        return scan + end + PASTE_END.len;
    }
    if bytes[1] == ']' || bytes[1] == 'P' || bytes[1] == '_' {
        if bytes.len == 2 {
            if !final { return 0; }
        } else if bytes[1] != '_' || bytes[2] == 'G' { return read_report(d,bytes); }
    }
    // ESC ESC is Alt-Escape, which termina reads as one Escape at once. An
    // old Alt-prefixed arrow thus ends in the keys that follow its ESC [.
    if bytes[1] == 27 { key.append("esc"); return 2; }
    if bytes[1] != '[' && bytes[1] != 'O' {
        let n = decode_char(bytes[1..], final, key, ALT, d.shifted_char);
        return if n == 0 { 0 } else { 1 + n };
    }
    if bytes.len == 2 {
        if !final { return 0; }
        character(key, bytes[1], ALT);
        return 2;
    }
    if bytes[1] == '[' && bytes[2] == 'M' {
        if bytes.len < 6 { return if final { bytes.len } else { 0 }; }
        let code: i64 = bytes[3];
        let x: i64 = bytes[4];
        let y: i64 = bytes[5];
        if code >= 32 { mouse_event(key, code - 32, x - 32, y - 32, false); }
        return 6;
    }
    // Linux virtual consoles use ESC [[ A through E for F1 through F5.
    if bytes[1] == '[' && bytes[2] == '[' {
        if bytes.len < 4 { return if final { bytes.len } else { 0 }; }
        let last = bytes[3];
        if last >= 'A' && last <= 'E' { format(key,"F",(last as i64)-'A'+1); }
        return 4;
    }
    if bytes[1] == 'O' {
        key.append(if bytes[2] == 'R' { "F3" } else { cursor_key(bytes[2]) });
        return 3;
    }
    for i in 2..min(128, bytes.len) {
        let c = bytes[i];
        if c >= 0x40 && c <= 0x7e {
            control_sequence(bytes[2..i], c, key, d.shifted_char);
            return i + 1;
        }
        if c < 0x20 || c > 0x3f { return i; }
    }
    if bytes.len >= 128 { return 128; }
    if final { return bytes.len; }
    0
}
