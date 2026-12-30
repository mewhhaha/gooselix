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
    let _ = tui::help_key(name,key);
    if hx::next_grapheme(name,0,true) == name.len { out.append(name); }
    else { format(out,"<",name,">"); }
}

// Some typable commands share a name with a static command, such as
// hsplit. A reverse lookup by name shows the same keys on both rows.
fn typed_action(index: i64) -> i64 {
    let common = keys::static_id(keys::TYPABLE[index].name);
    if common >= 0 { return common; }
    keys::COMMANDS.len+index
}

fn palette_binding(map: ReverseKeymap&, prefix: const u8[:], key: const u8[:], command: const u8[:]) {
    if command.len == 0 || command == "no_op" || command[0] == '@' || find(command,"\0") >= 0 {
        return;
    }
    var action = -1;
    if command[0] == ':' {
        let line = trim(command[1..]);
        var end = 0;
        while end < line.len && line[end] > ' ' { end += 1; }
        let id = keys::typed(line[..end]);
        if id >= 0 { action = typed_action(id); }
    } else { action = keys::static_id(command); }
    if action < 0 { return; }
    let start = map.labels.len;
    if prefix.len > 0 {
        var p = 0;
        for i in prefix.len+1 {
            if i < prefix.len && prefix[i] != ' ' { continue; }
            let part = prefix[p..i];
            command_key(map.labels,part);
            p = i+1;
        }
    }
    command_key(map.labels,key);
    map.bindings.push(PaletteBinding { action: action, start: start, end: map.labels.len });
}

fn palette_keys(mode: const u8[:], config: const editor::Config&, map: ReverseKeymap&) {
    var pending: tui::MergedBinding[>..] = [];
    var children: tui::MergedBinding[>..] = [];
    var path: u8[>..] = [];
    tui::merged_bindings(mode,"",config,children);
    for i in children.len { pending.push(children[children.len-1-i]); }
    while pending.len > 0 {
        let entry = pending.pop();
        let prefix = tui::binding_prefix(entry,config);
        let key = tui::binding_key(entry,config);
        let action = tui::binding_action(entry,config);
        if action.len > 0 { palette_binding(map,prefix,key,action); continue; }
        path.clear();
        if prefix.len > 0 { format(path,prefix," "); }
        path.append(key);
        tui::merged_bindings(mode,path,config,children);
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

fn command_rows(mode: const u8[:], config: const editor::Config&, out: u8[>..]&) {
    var map = ReverseKeymap {};
    palette_keys(mode,config,map);
    out.clear();
    for item,i in keys::COMMANDS { command_row(out,map,i,item.name,item.doc,false); }
    for item,i in keys::TYPABLE { command_row(out,map,typed_action(i),item.name,item.doc,true); }
}
