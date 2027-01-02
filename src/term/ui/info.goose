// Port of helix-view/src/info.rs and helix-term/src/ui/info.rs.
namespace tui;
import std;
import core.command_line;
import stdx.debug;
import view.register;
import term.keymap;
import tui.widgets.borders;
import tui.widgets.paragraph;

// Automatic prefix help temporarily restores the ordinary cursor. Retain
// the observed position so the completed command can animate from it.
fn pause_cursor(f: Frame&) {
    if f.cursor_target.rgb < 0 || f.cursor_target.paused { return; }
    f.cursor_target.paused = true;
    let kind = f.cursor_target.context.kind;
    f.cursor.kind = if kind == CursorShape.Block { CursorShape.Hidden } else { kind };
    if !inside(f.bounds, f.cursor.x, f.cursor.y) { return; }
    let index = f.cursor.y*f.bounds.width+f.cursor.x;
    let past = min(f.cells.len, index+max(1, f.cells[index].width));
    for i in index..past { f.cells[i].style = f.cursor_target.ordinary; }
}

fn info(f: Frame&, title: const u8[:], body: const u8[:], fixed: i64 = 0) {
    pause_cursor(f);
    var rows: TextLine[>..] = [];
    item_lines(body, rows);
    var width = if rows.len == 0 { title.len } else { 0 };
    for row in rows { width = max(width, span_width(body[row.start..row.end])); }
    if fixed > 0 { width = fixed; }
    let w = min(f.bounds.width, width+4);
    let h = min(f.bounds.height, max(1, rows.len)+2);
    let a = rect(right(f.bounds)-w, max(0, bottom(f.bounds)-h-2), w, h);
    let base = patch(base_style(), get_style(f.theme, "ui.popup.info"));
    let content = bordered(f, a, "", base, base);
    let _ = set_string(f, a.x+1, a.y, title, a.width-2, base);
    let spans: Highlight[0] = [];
    let text_area = inner(content, Margin { horizontal: 1, .. });
    let text_style = patch(base, get_style(f.theme, "ui.text.info"));
    fill(f, text_area, text_style);
    paragraph(f, text_area, body, rows, 0, text_style, spans);
}

// KeyEvent orders by KeyCode, then modifiers. Display uses the
// canonical names even if the configured key came from an alias.
fn help_key(text: u8[>..]&, key: const u8[:]) -> i64 {
    let special = ["backspace", "ret", "left", "right", "up", "down", "home", "end",
                   "pageup", "pagedown", "tab", "del", "ins"];
    var bits = 0;
    var start = 0;
    while start < key.len {
        if starts_with(key[start..], "Meta-") { bits |= 8; start += 5; }
        else if starts_with(key[start..], "S-") { bits |= 1; start += 2; }
        else if starts_with(key[start..], "A-") { bits |= 4; start += 2; }
        else if starts_with(key[start..], "C-") { bits |= 2; start += 2; }
        else { break; }
    }
    if bits & 8 != 0 { text.append("Meta-"); }
    if bits & 1 != 0 { text.append("S-"); }
    if bits & 4 != 0 { text.append("A-"); }
    if bits & 2 != 0 { text.append("C-"); }
    let code = key[start..];
    if code == "-" { text.append("minus"); }
    else if code == "<" { text.append("lt"); }
    else if code == ">" { text.append("gt"); }
    else { text.append(code); }
    for name, i in special { if name == code { return 16*i+bits; } }
    if code == "null" { return 0x120000*16+bits; }
    if code == "esc" { return 0x120001*16+bits; }
    if code.len > 1 && (code[0] == 'F' || code[0] == 'f') && ascii::is_digit(code[1]) {
        var number = 0;
        for c in code[1..] {
            if !ascii::is_digit(c) || number > 255 { break; }
            number = number*10+c-'0';
        }
        return (16+number)*16+bits;
    }
    let ch = if code == "space" { 32 } else { hx::char_at(code, 0) };
    (4096+ch)*16+bits
}

struct HelpKey { group: i64, start: i64, end: i64, order: i64 }
struct HelpGroup { start: i64, end: i64, width: i64 = 0 }
root struct KeyHelp {
    events: HelpKey[>..] = [],
    groups: HelpGroup[>..] = [],
    text: u8[>..] = [],
    width: i64 = 0,
}

fn help_add(h: KeyHelp&, key: const u8[:], label: const u8[:]) {
    var group = 0;
    while group < h.groups.len {
        let item = h.groups[group];
        if h.text[item.start..item.end] == label { break; }
        group += 1;
    }
    if group == h.groups.len {
        h.groups.push(HelpGroup { start: h.text.len, end: h.text.len+label.len, .. });
        h.text.append(label);
    } else { h.groups[group].width += 2; }
    let start = h.text.len;
    let order = help_key(h.text, key);
    h.groups[group].width += text_width(h.text[start..]);
    h.width = max(h.width, h.groups[group].width);
    h.events.push(HelpKey { group: group, start: start, end: h.text.len, order: order });
}

fn help_step(h: KeyHelp&, key: const u8[:], config: const editor::Config&, step: keys::Step) {
    match step {
        Command s => {
            if s.command != keys::Command.NoOp { help_add(h, key, keys::command_doc(s.command)); }
        },
        Typed => {
            let name, arguments, _ = cmdline::split_command(keys::step_text(config, step));
            let item .= keys::TYPABLE[keys::typed(name)];
            if arguments.len == 0 { help_add(h, key, item.doc); return; }
            var label: u8[>..] = [];
            format(label, ":", item.name, " ");
            debug::quoted(label, arguments);
            help_add(h, key, label);
        },
        Macro => {
            var label: u8[>..] = [];
            format(label, "@", keys::step_text(config, step));
            help_add(h, key, label);
        },
    }
}

// Both prefix help and the command palette traverse the same merged
// trie. A custom binding retains its original position, while additional
// keys follow the existing children in the order of the config, which the
// TOML reader has sorted by the names written there.
struct MergedBinding { base: i64, custom: i64 }

fn binding_key(entry: MergedBinding, config: const editor::Config&) -> const u8[:] {
    if entry.base >= 0 { return keys::BINDINGS[entry.base].key; }
    config.bindings[entry.custom].key[..]
}

fn binding_prefix(entry: MergedBinding, config: const editor::Config&) -> const u8[:] {
    if entry.base >= 0 { return keys::BINDINGS[entry.base].prefix; }
    config.bindings[entry.custom].prefix[..]
}

// The step matters only for a single command.
fn binding_action(entry: MergedBinding, config: const editor::Config&) -> keys::Action, keys::Step {
    if entry.custom < 0 {
        return keys::default_action(entry.base), keys::Step.Command { keys::BINDINGS[entry.base].command };
    }
    let item .= config.bindings[entry.custom];
    if item.action != keys::Action.Single { return item.action, keys::Step.Command { keys::Command.NoOp }; }
    return item.action, config.steps[item.first];
}

// Two names of a key or two files can bind it twice. The first one decides
// its row and the last one its action.
fn earlier_binding(config: const editor::Config&, index: i64) -> bool {
    let b .= config.bindings[index];
    for &other in config.bindings[..index] {
        if other.mode == b.mode && other.prefix == b.prefix && other.key == b.key { return true; }
    }
    false
}

fn merged_bindings(mode: editor::Mode, prefix: const u8[:], config: const editor::Config&,
                   out: MergedBinding[>..]&) {
    out.clear();
    let hidden = keys::replaced(config, mode, prefix);
    for &original, i in keys::BINDINGS {
        if hidden || original.prefix != prefix { continue; }
        var index = i;
        if mode == editor::Mode.Select {
            // The fork creates Select by merging the extended commands
            // into Normal. An overridden key retains its original row.
            if original.mode == editor::Mode.Normal { index = keys::lookup(mode, prefix, original.key); }
            else if original.mode != mode || keys::lookup(editor::Mode.Normal, prefix, original.key) >= 0 { continue; }
        } else if original.mode != mode { continue; }
        let custom = keys::override_index(config, mode, prefix, original.key);
        out.push(MergedBinding { base: index, custom: custom });
    }
    for &mapping, i in config.bindings {
        if mapping.mode != mode || mapping.prefix != prefix { continue; }
        if keys::lookup(config, mode, prefix, mapping.key) >= 0 || earlier_binding(config, i) { continue; }
        out.push(MergedBinding { base: -1, custom: keys::override_index(config, mode, prefix, mapping.key) });
    }
}

fn key_info(f: Frame&, mode: editor::Mode, prefix: const u8[:]) {
    var config = editor::Config {};
    key_info(f, mode, prefix, config);
}

fn key_info(f: Frame&, mode: editor::Mode, prefix: const u8[:], config: const editor::Config&) {
    if prefix.len == 0 { return; }
    let split_at = rfind(prefix, " ");
    let parent: const u8[:] = if split_at < 0 { "" } else { prefix[..split_at] };
    let name = prefix[split_at+1..];
    var title: u8[>..] = [];
    var h = KeyHelp {};
    let parent_index = if keys::replaced(config, mode, prefix) { -1 } else { keys::lookup(mode, parent, name) };
    if parent_index >= 0 { title.append(keys::BINDINGS[parent_index].title); }
    var bindings: MergedBinding[>..] = [];
    merged_bindings(mode, prefix, config, bindings);
    for entry in bindings {
        let group = if entry.base < 0 { "" } else { keys::BINDINGS[entry.base].title };
        let key = binding_key(entry, config);
        let action, step = binding_action(entry, config);
        match action {
            Prefix => { help_add(h, key, group); },
            Sequence => { help_add(h, key, "[Multiple commands]"); },
            Single => { help_step(h, key, config, step); },
        }
    }
    if h.events.len == 0 { info(f, title, ""); return; }
    sort(h.events) { a, b => a.group < b.group || (a.group == b.group && a.order < b.order) };
    var body: u8[>..] = [];
    var at = 0;
    for row, i in h.groups {
        let start = at;
        let keys = body.len;
        while at < h.events.len && h.events[at].group == i {
            if at != start { body.append(", "); }
            let event = h.events[at];
            body.append(h.text[event.start..event.end]);
            at += 1;
        }
        // Info::new measures columns for the widest key list. Its
        // formatting padding counts scalar values in the current list.
        var chars = 0;
        for ch in body[keys..] { if (ch & 192) != 128 { chars += 1; } }
        for _ in max(0, h.width-chars)+2 { body.push(' '); }
        body.append(h.text[row.start..row.end]);
        body.push('\n');
    }
    info(f, title, body);
}

let OBJECT_HELP: const u8[:] = "w  Word\nW  WORD\np  Paragraph\nt  Type definition (tree-sitter)\nf  Function (tree-sitter)\na  Argument/parameter (tree-sitter)\nc  Comment (tree-sitter)\nT  Test (tree-sitter)\ne  Data structure entry (tree-sitter)\nm  Closest surrounding pair (tree-sitter)\ng  Change\nx  (X)HTML element (tree-sitter)\n   ... or any character acting as a pair";
let PAIR_HELP: const u8[:] = "( or )  Parentheses\n{ or }  Curly braces\n< or >  Angled brackets\n[ or ]  Square brackets\n        ... or any character";
let REGISTER_HELP: const u8[:] = "_  <empty>\n#  <selection indices>\n.  <selection contents>\n%  <document path>\n+  <system clipboard>\n*  <primary clipboard>";

fn has_callback_info(waiting: keys::Waiting) -> bool {
    match waiting { None, Find, Replace, InsertChar => false, _ => true }
}

fn pending_info(f: Frame&, waiting: keys::Waiting, first: i64, registers: const reg::Registers&) {
    match waiting {
        Textobject w => { info(f, if w.around { "Match around" } else { "Match inside" }, OBJECT_HELP); },
        Surround => { info(f, "Surround selections with", PAIR_HELP); },
        ReplaceSurround => {
            if first >= 0 { info(f, "Replace with a pair of", PAIR_HELP); }
            else { found_pair_info(f, "Replace surrounding pair of"); }
        },
        DeleteSurround => { found_pair_info(f, "Delete surrounding pair of"); },
        InsertRegister => { register_info(f, "Insert register", registers); },
        SelectRegister => { register_info(f, "Select register", registers); },
        CopyRegister => {
            register_info(f, if first < 0 { "Copy from register" } else { "Copy into register" }, registers);
        },
        None, Find, Replace, InsertChar => {},
    }
}

fn found_pair_info(f: Frame&, title: const u8[:]) {
    var pairs: u8[>..] = [];
    format(pairs, "m       Nearest matching pair\n", PAIR_HELP);
    info(f, title, pairs);
}

fn register_info(f: Frame&, title: const u8[:], registers: const reg::Registers&) {
    var body: u8[>..] = [];
    var wide = false;
    for entry in registers.list {
        if entry.name < 128 || entry.items.start == entry.items.end { continue; }
        push_utf8(body, entry.name);
        wide = text_width(body) > 1;
        body.clear();
        if wide { break; }
    }
    for entry in registers.list {
        if entry.items.start == entry.items.end || entry.name == '*' || entry.name == '+' { continue; }
        // Rust reverses values on write and previews the last entry.
        // Goose keeps them in selection order, so preview the first.
        let span = reg::spans.items[entry.items.start];
        let data = reg::bytes.items[entry.data.start+span.start..entry.data.start+span.end];
        let limit = min(data.len, 128);
        let stop = hx::floor_grapheme(data, hx::line_end(data[..limit], 0));
        push_utf8(body, entry.name);
        format(body, if wide { "   " } else { "  " }, if data.len == 0 { "<empty>" } else { data[..stop] }, "\n");
    }
    if wide {
        for ch, i in REGISTER_HELP {
            body.push(ch);
            if i == 0 || REGISTER_HELP[i-1] == '\n' { body.push(' '); }
        }
    } else { body.append(REGISTER_HELP); }
    info(f, title, body, 30);
}
