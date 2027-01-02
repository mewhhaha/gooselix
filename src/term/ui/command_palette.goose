// Port of commands.rs::command_palette and keymap.rs::reverse_map.
// Traverse the merged key trie in display order, collecting bindings by
// canonical command name. Macro and sequence entries do not name a command.
namespace pick;
import std;
import core.graphemes;
import term.keymap;
import term.ui.info;

struct PaletteBinding { action: i64, start: i64, end: i64 }

root struct ReverseKeymap {
    labels: u8[>..] = [],
    bindings: PaletteBinding[>..] = [],
}

fn command_key(out: u8[>..]&, key: const u8[:]) {
    if key.len == 0 { return; }
    var name: u8[>..] = [];
    let _ = tui::help_key(name, key);
    if hx::next_grapheme(name, 0, true) == name.len { out.append(name); }
    else { format(out, "<", name, ">"); }
}

// Some typable commands share a name with a static command, such as
// hsplit. A reverse lookup by name shows the same keys on both rows.
fn typed_action(index: i64) -> i64 {
    let common = keys::static_id(keys::TYPABLE[index].name);
    if common >= 0 { return common; }
    keys::COMMANDS.len+index
}

fn palette_action(config: const editor::Config&, step: keys::Step) -> i64 {
    match step {
        Command s => if s.command == keys::Command.NoOp { -1 } else { keys::static_id(keys::command_name(s.command)) },
        Typed => {
            let name, _, _ = cmdline::split_command(keys::step_text(config, step));
            typed_action(keys::typed(name))
        },
        Macro => -1,
    }
}

fn palette_binding(map: ReverseKeymap&, prefix: const u8[:], key: const u8[:], action: i64) {
    let start = map.labels.len;
    for part in split(prefix, ' ') { command_key(map.labels, part); }
    command_key(map.labels, key);
    map.bindings.push(PaletteBinding { action: action, start: start, end: map.labels.len });
}

fn palette_keys(mode: editor::Mode, config: const editor::Config&, map: ReverseKeymap&) {
    var pending: tui::MergedBinding[>..] = [];
    var children: tui::MergedBinding[>..] = [];
    var path: u8[>..] = [];
    tui::merged_bindings(mode, "", config, children);
    for i in children.len { pending.push(children[children.len-1-i]); }
    while pending.len > 0 {
        let entry = pending.pop();
        let prefix = tui::binding_prefix(entry, config);
        let key = tui::binding_key(entry, config);
        let action, step = tui::binding_action(entry, config);
        if action != keys::Action.Prefix {
            let id = if action == keys::Action.Single { palette_action(config, step) } else { -1 };
            if id >= 0 { palette_binding(map, prefix, key, id); }
            continue;
        }
        path.clear();
        if prefix.len > 0 { format(path, prefix, " "); }
        path.append(key);
        tui::merged_bindings(mode, path, config, children);
        for i in children.len { pending.push(children[children.len-1-i]); }
    }
}

fn command_row(out: u8[>..]&, map: const ReverseKeymap&, id: i64, name: const u8[:],
               doc: const u8[:], typed: bool) {
    if out.len > 0 { out.push('\n'); }
    if typed { out.push(':'); }
    out.append(name);
    out.push('\t');
    var first = true;
    for binding in map.bindings {
        if binding.action != id { continue; }
        if !first { out.push(' '); }
        out.append(map.labels[binding.start..binding.end]);
        first = false;
    }
    out.push('\t');
    // Keep multi-line command docs searchable in the single-row model.
    // The painter, like Helix, only displays the first line of the cell.
    for ch in doc { out.push(if ch == '\n' { '\r' } else { ch }); }
}

fn command_rows(mode: editor::Mode, config: const editor::Config&, out: u8[>..]&) {
    var map = ReverseKeymap {};
    palette_keys(mode, config, map);
    out.clear();
    for item, i in keys::COMMANDS { command_row(out, map, i, item.name, item.doc, false); }
    for item, i in keys::TYPABLE { command_row(out, map, typed_action(i), item.name, item.doc, true); }
}
