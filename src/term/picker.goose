// helix-term/src/ui/picker.rs -- model and interaction. Keep original
// indices across filtering so duplicate labels open the intended object.
namespace editor;
import os;
import core.history;
import core.line_ending;
import core.position;
import core.selection;
import view.document;
import view.editor;
import view.encoding;
import view.files;
import view.register;
import loader.walk;
import stdx.path;
import stdx.fs;
import term.keymap;
import term.keymap.default;
import term.commands.static;
import term.commands.registry;
import term.commands.global_search;
import term.commands.search;
import term.commands.typed;
import term.ui.line;
import term.ui.picker_match;

fn picker_begin(e: Editor&, kind: const u8[:], title: const u8[:]) {
    e.picker.clear();
    e.picker.append(kind);
    e.title.clear();
    e.title.append(title);
    e.picker_reg = e.register;
    e.picker_count = e.count;
    e.picker_pos = 0;
    e.picker_total = 0;
    e.picker_split = 0;
    e.picker_root.clear();
    e.choices.clear();
    e.query.clear();
    e.filtered.clear();
    e.candidates.clear();
    e.choice_data.clear();
    e.targets.clear();
    e.choice = 0;
    e.preview_index = -1;
    e.preview_name.clear();
    e.preview.clear();
    e.preview_line = -1;
    e.completion = false;
}

fn refilter(e: Editor&) {
    e.choice = 0;
    e.preview_index = -1;
    e.filtered.clear();
    e.candidates.clear();
    e.picker_total = line::count(e.choices);
    pick::filter(e.choices,e.query,e.candidates,e.filtered);
}

fn picker_index(e: const Editor&) -> i64 {
    if e.choice < 0 || e.choice >= e.candidates.len { return -1; }
    return e.candidates[e.choice];
}

fn picker_file(e: const Editor&, index: i64, out: u8[>..]&) {
    if index < 0 { return; }
    if index < e.targets.len {
        let c = e.targets[index];
        if c.doc >= 0 { out.append(e.docs[c.doc].path); }
        else { out.append(e.choice_data[c.a..c.b]); }
    } else if e.picker == "file_picker" || e.picker == "file_explorer" {
        path::join(e.picker_root,line::nth(e.choices,index),out);
    }
}

fn picker_preview(e: Editor&) {
    let index = picker_index(e);
    if index == e.preview_index && e.picker_preview { return; }
    e.preview.clear();
    e.preview_name.clear();
    e.preview_line = -1;
    e.preview_index = -1;
    if index < 0 || !e.picker_preview { return; }
    e.preview_index = index;
    if e.picker == "command_palette" {
        if index < keys::COMMANDS.len {
            let item = keys::COMMANDS[index];
            e.preview_name.append(item.name);
            e.preview.append(item.doc);
            e.preview.append("\n\nKey bindings");
            for binding in keys::BINDINGS {
                if binding.command != item.name { continue; }
                format(e.preview,"\n",binding.mode,"  ");
                if binding.prefix.len > 0 { format(e.preview,binding.prefix," "); }
                e.preview.append(binding.key);
            }
        } else {
            let item = keys::TYPABLE[index-keys::COMMANDS.len];
            format(e.preview_name,":",item.name);
            e.preview.append(item.doc);
            if item.aliases.len > 0 { format(e.preview,"\n\nAliases\n",item.aliases); }
        }
        return;
    }
    var file: u8[>..] = [];
    picker_file(e,index,file);
    var id = -1;
    if index < e.targets.len {
        let c = e.targets[index];
        e.preview_line = c.row;
        id = c.doc;
    }
    if id < 0 && file.len > 0 { id = document_id(e,file); }
    if id < 0 && file.len == 0 { return; }
    if id >= 0 {
        if id == e.doc { e.preview.append(e.text); }
        else { e.preview.append(stored_text(e.docs[id])); }
    } else if is_dir(file) {
        let _ = list_dir(file,e.preview);
    } else if path::regular(path::metadata(file)) {
        let _ = disk::prefix(file,1048576,e.preview);
        if find(e.preview,"\0") >= 0 { e.preview.clear(); e.preview.append("[binary file]"); }
    }
    if file.len == 0 { e.preview_name.append("[scratch]"); }
    else { e.preview_name.append(path::relative(file,e.cwd)); }
}

fn file_picker(e: Editor&, directory: const u8[:], explorer: bool) {
    var root: u8[>..] = [];
    if !path::canonicalize(directory,root) { fail(e,"Invalid directory"); return; }
    var names: u8[>..] = [];
    var err: u8[>..] = [];
    let ok = if explorer { walk::entries(root,e.config,names,err) } else { walk::files(root,e.config,names,err) };
    if !ok { fail(e,err); return; }
    picker_begin(e,if explorer { "file_explorer" } else { "file_picker" },if explorer { "Explorer" } else { "Files" });
    format(e.title,"  ",root);
    e.picker_root.append(root);
    e.choices.append(names);
    refilter(e);
}

fn pick_global(e: Editor&, pattern: const u8[:]) {
    picker_begin(e,"global_search","Search");
    if !global_search(e,pattern) { e.picker.clear(); return; }
    save_pattern(e,pattern);
    format(e.title,"  ",pattern);
    refilter(e);
}

fn picker_buffers(e: Editor&) {
    picker_begin(e,"buffer_picker","Buffers");
    for d,i in e.docs {
        if !d.active { continue; }
        if e.choices.len > 0 { e.choices.push('\n'); }
        format(e.choices,i+1,if i == e.doc { " % " } else { "   " });
        if d.path.len == 0 { e.choices.append("[scratch]"); }
        else { e.choices.append(path::relative(d.path,e.cwd)); }
        if hx::modified(d.branch) { e.choices.append(" [+]"); }
        e.targets.push(Choice { doc:i, .. });
    }
    refilter(e);
}

fn picker_jumps(e: Editor&) {
    picker_begin(e,"jumplist_picker","Jumps");
    for back in e.jumps.len {
        let i = e.jumps.len-1-back;
        let j = e.jumps[i];
        if j.view != e.tree.focus || !e.docs[j.doc].active { continue; }
        let doc = e.docs[j.doc];
        let r = e.history.ranges[j.selection.start+j.selection.primary];
        let data = if j.doc == e.doc { e.text[..] } else { stored_text(doc) };
        let row = hx::line_number(data,hx::lo(r));
        if e.choices.len > 0 { e.choices.push('\n'); }
        let path = if doc.path.len == 0 { "[scratch]" } else { path::relative(doc.path,e.cwd) };
        format(e.choices,path,":",row+1,"  ",trim(hx::line_without_line_ending(data,row)));
        e.targets.push(Choice { doc:j.doc, jump:i, row:row, .. });
    }
    refilter(e);
}

fn picker_command(e: Editor&, cmd: const u8[:]) -> bool {
    if cmd == "command_palette" {
        picker_begin(e,cmd,"Commands");
        for item in keys::COMMANDS { line::add(e.choices,item.name); }
        for item in keys::TYPABLE { format(e.choices,"\n:",item.name); }
        refilter(e);
    } else if starts_with(cmd,"file_picker") || starts_with(cmd,"file_explorer") {
        var root: u8[>..] = [];
        if ends_with(cmd,"_buffer_directory") {
            if e.docs[e.doc].path.len > 0 { root.append(path::parent(e.docs[e.doc].path)); }
            else { root.append(e.cwd); }
        } else if ends_with(cmd,"current_directory") { root.append(e.cwd); }
        else { root.append(e.root); }
        file_picker(e,root,starts_with(cmd,"file_explorer"));
    } else if cmd == "buffer_picker" { picker_buffers(e); }
    else if cmd == "jumplist_picker" { picker_jumps(e); }
    else if cmd == "last_picker" {
        if e.last_picker.len == 0 { message(e,"No previous picker"); return true; }
        e.picker.clear();
        e.picker.append(e.last_picker);
        e.preview_index = -1;
    } else { return false; }
    return true;
}

fn hide_picker(e: Editor&) {
    e.last_picker.clear();
    if e.picker != "service" { e.last_picker.append(e.picker); }
    e.picker.clear();
    e.preview.clear();
    e.preview_name.clear();
}

fn accept_choice(e: Editor&, split: i64, action: u8[>..]&) {
    let index = picker_index(e);
    if index < 0 { return; }
    var file: u8[>..] = [];
    picker_file(e,index,file);
    if e.picker == "file_explorer" && is_dir(file) { file_picker(e,file,true); return; }
    if e.picker == "command_palette" {
        e.count = e.picker_count;
        e.register = e.picker_reg;
        action.append(line::nth(e.choices,index));
    } else if e.picker == "service" {
        var value: u8[>..] = [];
        format(value,index);
        e.picker_split = split;
        request(e,"accept",value);
    } else if index < e.targets.len {
        let row = e.targets[index];
        if row.doc >= 0 {
            if !e.docs[row.doc].active { fail(e,"Buffer was closed"); return; }
            switch(e,row.doc,split);
            if row.jump >= 0 && row.jump < e.jumps.len {
                hx::restore(e.history,e.jumps[row.jump].selection,e.ranges,e.primary);
                normalize(e);
                e.jump_pos = row.jump;
            }
        } else if open_path(e,file,hx::Position {},split) {
            select(e,hx::range(row.start,row.end));
        }
    } else if file.len > 0 { let _ = open_path(e,file,hx::Position {},split); }
    hide_picker(e);
}

fn picker_key(e: Editor&, key: const u8[:], action: u8[>..]&) {
    if key == "esc" || key == "C-c" {
        if e.picker == "service" { request(e,"dismiss",""); }
        hide_picker(e);
        return;
    }
    let count = e.candidates.len;
    if key == "ret" || key == "C-j" || key == "C-s" || key == "C-v" {
        accept_choice(e,if key == "C-v" { 1 } else if key == "C-s" { 2 } else { 0 },action);
    } else if key == "C-t" { e.picker_preview = !e.picker_preview; e.preview_index = -1; }
    else if key == "down" || key == "C-n" || key == "tab" {
        if count > 0 { e.choice = (e.choice+1)%count; }
    } else if key == "up" || key == "C-p" || key == "S-tab" {
        if count > 0 { e.choice = (e.choice+count-1)%count; }
    } else if key == "pageup" || key == "C-u" { e.choice = max(0,e.choice-10); }
    else if key == "pagedown" || key == "C-d" { e.choice = min(max(0,count-1),e.choice+10); }
    else if key == "backspace" && e.picker == "file_explorer" && e.query.len == 0 {
        var parent: u8[>..] = [];
        parent.append(path::parent(e.picker_root));
        file_picker(e,parent,true);
    } else if line::edit(e.query,e.picker_pos,key) { refilter(e); }
}
