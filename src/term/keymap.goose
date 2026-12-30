// helix-term/src/keymap.rs and helix-view/src/input.rs. A prefix is a
// space-separated path through the original key trie; the space key is
// itself spelled "space". Select inherits normal, then replaces its leaves.
namespace keys;
import std;
import core.chars;
import term.keymap.default;
import term.commands.static;
import term.commands.registry;
import term.settings;

fn lookup(mode: const u8[:], prefix: const u8[:], key: const u8[:]) -> i64 {
    var fallback = -1;
    for b,i in BINDINGS {
        if b.key != key || b.prefix != prefix { continue; }
        if b.mode == mode { return i; }
        if mode == "select" && b.mode == "normal" { fallback = i; }
    }
    return fallback;
}

fn override_index(config: const editor::Config&, mode: const u8[:],
                  prefix: const u8[:], key: const u8[:]) -> i64 {
    for back in config.bindings.len {
        let i = config.bindings.len-1-back;
        let b .= config.bindings[i];
        if b.mode == mode && b.key == key && b.prefix == prefix { return i; }
    }
    return -1;
}

fn bind(config: editor::Config&, mode: const u8[:], prefix: const u8[:], key: const u8[:],
        action: const u8[:]) -> bool {
    if mode.len > 16 || prefix.len > 192 || key.len > 64 || key.len == 0 { return false; }
    let a = config.commands.len;
    config.commands.append(action);
    let b .= config.bindings.push(editor::Mapping { first:a,end:config.commands.len, .. });
    b.mode.append(mode);
    b.prefix.append(prefix);
    b.key.append(key);
    return true;
}

fn typed(name: const u8[:]) -> i64 {
    for c,i in TYPABLE {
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
    for c,i in COMMANDS { if c.name == name { return i; } }
    return -1;
}

fn alias(k: const u8[:]) -> const u8[:] {
    if k == " " { return "space"; }
    if k == "\n" || k == "\r" || k == "enter" || k == "return" { return "ret"; }
    if k == "\t" { return "tab"; }
    if k == "lt" { return "<"; }
    if k == "gt" { return ">"; }
    if k == "minus" { return "-"; }
    if k == "A-minus" { return "A--"; }
    if k == "semicolon" { return ";"; }
    if k == "percent" { return "%"; }
    if k == "plus" { return "+"; }
    if k == "bar" { return "|"; }
    if k == "bslash" { return "\\"; }
    if k == "delete" { return "del"; }
    return k;
}

fn character(k: const u8[:]) -> i64 {
    if k == "space" { return ' '; }
    if k == "ret" { return '\n'; }
    if k == "tab" { return '\t'; }
    if k.len > 0 && hx::next_char(k,0) == k.len { return hx::char_at(k,0); }
    return -1;
}

// KeyEvent::char returns the printable code independently of modifiers.
// Only use this as a fallback after the keymap has had a chance to match.
fn code(k: const u8[:]) -> const u8[:] {
    var p = if starts_with(k,"Meta-") { 5 } else { 0 };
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

// Read one macro key. The return value is the first unread byte or -1
// for a malformed bracketed key. Literal '<' and '>' use <lt> and <gt>.
fn parse_macro(s: const u8[:], at: i64, key: u8[>..]&) -> i64 {
    key.clear();
    if at < 0 || at >= s.len { return -1; }
    if s[at] == '<' {
        var p = at+1;
        while p < s.len && s[p] != '>' { p += 1; }
        if p == s.len || p == at+1 { return -1; }
        key.append(alias(s[at+1..p]));
        return p+1;
    }
    if s[at] == '>' { return -1; }
    let end = hx::next_char(s,at);
    key.append(alias(s[at..end]));
    return end;
}

fn encode(key: const u8[:], out: u8[>..]&) {
    if key == "<" { out.append("<lt>"); }
    else if key == ">" { out.append("<gt>"); }
    else if key == "space" { out.push(' '); }
    else if key.len > 0 && hx::next_char(key,0) == key.len { out.append(key); }
    else { format(out,"<",key,">"); }
}
