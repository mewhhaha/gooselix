// helix-term/src/keymap.rs and helix-view/src/input.rs. A prefix is a
// space-separated path through the original key trie; the space key is
// itself spelled "space". Select inherits normal, then replaces its leaves.
namespace keys;
import std;
import stdx.named;
import core.chars;
import term.keymap.default;
import term.keymap.codes;
import term.commands.static;
import term.commands.registry;
import term.settings;
import term.commands.command;

fn lookup(mode: editor::Mode, prefix: const u8[:], key: const u8[:]) -> i64 {
    var fallback = -1;
    for &b, i in BINDINGS {
        if b.key != key || b.prefix != prefix { continue; }
        if b.mode == mode { return i; }
        if mode == editor::Mode.Select && b.mode == editor::Mode.Normal { fallback = i; }
    }
    fallback
}

fn override_index(config: const editor::Config&, mode: editor::Mode, prefix: const u8[:], key: const u8[:]) -> i64 {
    for back in config.bindings.len {
        let i = config.bindings.len-1-back;
        let b .= config.bindings[i];
        if b.mode == mode && b.key == key && b.prefix == prefix { return i; }
    }
    -1
}

// A table in the workspace configuration takes the place of a command that
// the user bound to its key. The default table for that key is gone by then.
fn replaced(config: const editor::Config&, mode: editor::Mode, path: const u8[:]) -> bool {
    for &b in config.bindings {
        if !b.replaces || b.mode != mode { continue; }
        var rest = path;
        if b.prefix.len > 0 {
            if !starts_with(rest, b.prefix) || rest.len == b.prefix.len { continue; }
            rest = rest[b.prefix.len+1..];
        }
        if starts_with(rest, b.key) && (rest.len == b.key.len || rest[b.key.len] == ' ') { return true; }
    }
    false
}

fn lookup(config: const editor::Config&, mode: editor::Mode, prefix: const u8[:], key: const u8[:]) -> i64 {
    if replaced(config, mode, prefix) { return -1; }
    lookup(mode, prefix, key)
}

// True if the key does something after the prefix, or begins a longer one.
fn bound(config: const editor::Config&, mode: editor::Mode, prefix: const u8[:], key: const u8[:]) -> bool {
    override_index(config, mode, prefix, key) >= 0 || lookup(config, mode, prefix, key) >= 0
}

// The command that a default binding runs, unless the user bound the key.
fn default_command(config: const editor::Config&, mode: editor::Mode, key: const u8[:]) -> Command, bool {
    if override_index(config, mode, "", key) >= 0 { return Command.NoOp, false; }
    let index = lookup(mode, "", key);
    if index < 0 { return Command.NoOp, false; }
    return BINDINGS[index].command, true;
}

fn default_action(index: i64) -> Action {
    if BINDINGS[index].title.len > 0 { Action.Prefix } else { Action.Single }
}

// What a key does. This is a copy, as a command can load another keymap.
root struct Bound {
    action: Action = Action.Prefix,
    sticky: bool = false,
    steps: Step[>..] = [],
    text: u8[>..] = [],
}

fn find_binding(config: const editor::Config&, mode: editor::Mode, prefix: const u8[:], key: const u8[:],
                out: Bound&) -> bool {
    let custom = override_index(config, mode, prefix, key);
    if custom < 0 {
        let index = lookup(config, mode, prefix, key);
        if index < 0 { return false; }
        out.action = default_action(index);
        out.sticky = BINDINGS[index].sticky;
        if out.action == Action.Single { out.steps.push(Step.Command { BINDINGS[index].command }); }
        return true;
    }
    let item .= config.bindings[custom];
    out.action = item.action;
    for step in config.steps[item.first..item.end] {
        let text = step_text(config, step);
        let first = out.text.len;
        out.text.append(text);
        out.steps.push(match step {
            Command => step,
            Typed => Step.Typed { first, out.text.len },
            Macro => Step.Macro { first, out.text.len },
        });
    }
    // Merging two trie nodes preserves the default node's sticky flag.
    if item.action == Action.Prefix && !item.replaces {
        let parent = lookup(config, mode, prefix, key);
        out.sticky = parent >= 0 && BINDINGS[parent].sticky;
    }
    true
}

fn step_text(config: const editor::Config&, step: Step) -> const u8[:] {
    match step {
        Command => "",
        Typed s => config.commands[s.first..s.end],
        Macro s => config.commands[s.first..s.end],
    }
}

fn add_step(config: editor::Config&, text: const u8[:]) -> bool {
    if starts_with(text, ":") || starts_with(text, "@") {
        let first = config.commands.len;
        config.commands.append(text[1..]);
        let end = config.commands.len;
        config.steps.push(if text[0] == ':' { Step.Typed { first, end } } else { Step.Macro { first, end } });
        return true;
    }
    let id = static_id(text);
    if id >= 0 { config.steps.push(Step.Command { COMMANDS[id].command }); }
    id >= 0
}

// Every command of a sequence ends in a null byte. An empty action opens a
// prefix.
fn bind(config: editor::Config&, mode: editor::Mode, prefix: const u8[:], key: const u8[:],
        action: const u8[:]) -> bool {
    if prefix.len > 192 || key.len > 64 || key.len == 0 { return false; }
    let previous = override_index(config, mode, prefix, key);
    let replaces = action.len == 0 && previous >= 0 &&
                   (config.bindings[previous].replaces || config.bindings[previous].action != Action.Prefix);
    let first = config.steps.len;
    for text in split(action, 0) { if text.len > 0 && !add_step(config, text) { return false; } }
    let kind = if action.len == 0 { Action.Prefix } else if contains(action, 0) { Action.Sequence } else { Action.Single };
    let b .= config.bindings.push(editor::Mapping {
        mode: mode, action: kind, first: first, end: config.steps.len, replaces: replaces, ..
    });
    b.prefix.append(prefix);
    b.key.append(key);
    true
}

fn typed(name: const u8[:]) -> i64 {
    for c, i in TYPABLE {
        if name == c.name { return i; }
        if c.aliases.len != 0 {
            var start = 0;
            for j in c.aliases.len+1 {
                if j == c.aliases.len || c.aliases[j] == ' ' {
                    if c.aliases[start..j] == name { return i; }
                    start = j+1;
                }
            }
        }
    }
    return -1;
}

fn static_id(name: const u8[:]) -> i64 {
    for c, i in COMMANDS { if c.name == name { return i; } }
    return -1;
}

// Other names of keys, and the names that the editor uses.
let KEY_ALIASES: Named<const u8[:]>[16] = [
    Named { " ", "space" }, Named { "\n", "ret" }, Named { "\r", "ret" },
    Named { "enter", "ret" }, Named { "return", "ret" }, Named { "\t", "tab" },
    Named { "lt", "<" }, Named { "gt", ">" }, Named { "minus", "-" }, Named { "A-minus", "A--" },
    Named { "semicolon", ";" }, Named { "percent", "%" }, Named { "plus", "+" }, Named { "bar", "|" },
    Named { "bslash", "\\" }, Named { "delete", "del" },
];

fn alias(key: const u8[:]) -> const u8[:] {
    let name, known = KEY_ALIASES.named(key);
    if known { name } else { key }
}

let KEY_CHARACTERS: Named<i64>[3] = [Named { "space", ' ' }, Named { "ret", '\n' }, Named { "tab", '\t' }];

fn character(key: const u8[:]) -> i64 {
    let ch, known = KEY_CHARACTERS.named(key);
    if known { return ch; }
    if key.len > 0 && hx::next_char(key, 0) == key.len { hx::char_at(key, 0) } else { -1 }
}

// KeyEvent::char returns the printable code independently of modifiers.
// Only use this as a fallback after the keymap has had a chance to match.
fn code(k: const u8[:]) -> const u8[:] {
    var p = if starts_with(k, "Meta-") { 5 } else { 0 };
    while p+2 < k.len && k[p+1] == '-' {
        let prefix = k[p];
        if prefix != 'C' && prefix != 'S' && prefix != 'A' && prefix != 'D' { break; }
        p += 2;
    }
    return k[p..];
}

fn printable(k: const u8[:]) -> i64 {
    let base = code(k);
    if base == "tab" || base == "ret" { return -1; }
    return character(base);
}

// helix-view/src/input.rs, FromStr for KeyEvent. Translate modifier
// aliases in both mappings and macros to the terminal decoder's spelling.
fn parse_name(raw: const u8[:], out: u8[>..]&, err: u8[>..]&, extended: bool = false) -> bool {
    out.clear();
    if raw == "-" { out.push('-'); return true; }
    let start = rfind(raw, "-")+1;
    let token = raw[start..];
    let name = if extended { alias(token) } else { token };
    var func = 0;
    if ends_with(raw, "--") {
        var end = raw.len;
        while end > 0 && raw[end-1] == '-' { end -= 1; }
        format(err, "Key '-' cannot be used with modifiers, use '", raw[..end], "-minus' instead");
        return false;
    }
    if name.len > 1 && name[0] == 'F' {
        // The fork parses function keys as u8 values before checking
        // their range. Keep overflow separate from non-numeric input.
        let skip = if name.len > 2 && name[1] == '+' { 2 } else { 1 };
        var n = 0;
        for b in name[skip..] {
            if b < '0' || b > '9' { err.append("invalid digit found in string"); return false; }
            n = n*10+b-'0';
            if n > 255 { err.append("number too large to fit in target type"); return false; }
        }
        if n <= 0 || n > 24 { format(err, "Invalid function key '", n, "'"); return false; }
        func = n;
    } else if name.len == 0 || (hx::next_char(name, 0) != name.len && !contains(NAMED_CODES, name)) {
        format(err, "Invalid key code '", token, "'");
        return false;
    }
    var flags = 0;
    var at = 0;
    while at < start {
        let last = at+find(raw[at..], "-");
        let mod = raw[at..last];
        let bit = if mod == "S" { 1 } else if mod == "A" { 2 } else if mod == "C" { 4 }
                  else if mod == "Meta" || mod == "Cmd" || mod == "Win" { 8 } else { 0 };
        if bit == 0 || (flags & bit) != 0 {
            format(err, if bit == 0 { "Invalid" } else { "Repeated" }, " key modifier '", mod, "-'");
            return false;
        }
        flags |= bit;
        at = last+1;
    }
    let upper = (flags & 1) != 0 && name.len == 1 && name[0] >= 'a' && name[0] <= 'z';
    if (flags & 8) != 0 { out.append("Meta-"); }
    if (flags & 2) != 0 { out.append("A-"); }
    if (flags & 4) != 0 { out.append("C-"); }
    if (flags & 1) != 0 && !upper { out.append("S-"); }
    if upper { out.push(name[0]-32); }
    else if func > 0 { format(out, "F", func); }
    else { out.append(alias(name)); }
    true
}

// Read one key and return the first unread byte. Keep literal input fast
// while giving invalid stored bracketed keys the fork's parse errors.
fn parse_key(s: const u8[:], at: i64, key: u8[>..]&, err: u8[>..]&, extended: bool) -> i64 {
    key.clear();
    if at < 0 || at >= s.len { return -1; }
    if s[at] == '<' {
        let stop = find(s[at+1..], ">");
        if stop < 0 { err.append("'>' expected"); return -1; }
        if !parse_name(s[at+1..at+1+stop], key, err, extended) {
            // Helix checks all delimiters before decoding key names. Scan
            // the rest only on error to preserve that diagnostic order.
            var bracket = false;
            for ch in s[at+stop+2..] {
                if ch == '<' { bracket = true; }
                if ch == '>' {
                    if !bracket { err.clear(); err.append("Unmatched '>'"); return -1; }
                    bracket = false;
                }
            }
            if bracket { err.clear(); err.append("'>' expected"); }
            return -1;
        }
        return at+stop+2;
    }
    if s[at] == '>' { err.append("Unmatched '>'"); return -1; }
    let end = hx::next_char(s, at);
    key.append(alias(s[at..end]));
    return end;
}

fn parse_macro(s: const u8[:], at: i64, key: u8[>..]&) -> i64 {
    var err: u8[>..] = [];
    return parse_key(s, at, key, err, true);
}

// Shift, when present, ends the modifier prefix produced by parse_name.
// Leave Shift-tab and other named keys untouched.
fn shift_index(key: const u8[:]) -> i64 {
    let i = find(key, "S-");
    if i < 0 || printable(key) < 0 { return -1; }
    i
}

fn encode(key: const u8[:], out: u8[>..]&, shifted: bool = false) {
    if key.len == 0 { return; }
    let base = code(key);
    let name = if base == "<" { "lt" } else if base == ">" { "gt" }
               else if base == "-" { "minus" } else { base };
    if !shifted && base.len == key.len && hx::next_char(name, 0) == name.len { out.append(name); return; }
    out.push('<');
    let prefix = key[..key.len-base.len];
    if starts_with(prefix, "Meta-") { out.append("Meta-"); }
    if shifted || find(prefix, "S-") >= 0 { out.append("S-"); }
    if find(prefix, "A-") >= 0 { out.append("A-"); }
    if find(prefix, "C-") >= 0 { out.append("C-"); }
    out.append(name);
    out.push('>');
}
