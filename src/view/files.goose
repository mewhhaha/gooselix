// helix-view/src/document.rs and editor.rs -- the file-backed document
// lifecycle. Only the focused document owns the editable array.
namespace editor;
import os;
import core.chars;
import core.diff;
import core.editor_config;
import loader.editorconfig;
import core.history;
import core.line_ending;
import core.position;
import core.selection;
import core.syntax;
import core.syntax.config;
import core.transaction;
import platform.process;
import stdx.path;
import stdx.fs;
import view.document;
import view.editor;
import view.encoding;

fn document_id(e: const Editor&, name: const u8[:]) -> i64 {
    for doc,i in e.docs { if doc.active && doc.path == name { return i; } }
    return -1;
}

fn read_document(e: Editor&, name: const u8[:], meta: path::Metadata, preferred: const u8[:],
                 text: u8[>..]&, label: u8[>..]&, bom: bool&) -> bool {
    if !path::regular(meta) { fail(e,"Path must be a regular file"); return false; }
    var data: u8[>..] = [];
    if !read_file(name,data) { fail(e,"Failed to read file"); return false; }
    if !encoding::decode(data,preferred,text,label,bom) {
        fail(e,"Could not decode file with the requested encoding");
        return false;
    }
    return true;
}

fn load_document(e: Editor&, file: const u8[:]) -> i64 {
    var name: u8[>..] = [];
    if !path::canonicalize(file,name) { fail(e,"Invalid path"); return -1; }
    let existing = document_id(e,name);
    if existing >= 0 { return existing; }
    let meta = path::metadata(name);
    var text: u8[>..] = [];
    var label: u8[>..] = [];
    var bom = false;
    var props = ec::Properties {};
    if e.config.editor_config { props = ec::lookup(name); }
    let charset = props.values[ec::CHARSET];
    let preferred = if charset >= 0 { ec::ENCODINGS[charset] } else { "" };
    if meta.exists && !read_document(e,name,meta,preferred,text,label,bom) { return -1; }
    let id = new_buffer(e,name,text);
    let doc .= e.docs[id];
    doc.last_disk = meta;
    doc.readonly = disk::readonly(name,meta);
    doc.bom = bom;
    if label.len > 0 { doc.encoding.clear(); doc.encoding.append(label); }
    ec::apply_properties(doc,props);
    return id;
}

fn open_path(e: Editor&, file: const u8[:], pos: hx::Position, split: i64 = 0) -> bool {
    let id = load_document(e,file);
    if id < 0 { return false; }
    if e.doc >= 0 && e.doc != id { push_jump(e); }
    switch(e,id,split);
    if pos.row > 0 || pos.col > 0 {
        select(e,hx::point(hx::pos_at_coords(e.text,pos,true)));
    }
    return true;
}

fn replace_document(e: Editor&, text: const u8[:]) -> bool {
    if e.text == text { return true; }
    var changes: diff::Change[>..] = [];
    diff::compare_ropes(e.text,text,changes);
    var t = hx::Transaction {};
    for c in changes { hx::change(t,c.start,c.end,text[c.a..c.b]); }
    return apply(e,t);
}

fn reload(e: Editor&, preferred: const u8[:] = "") -> bool {
    let doc = e.docs[e.doc];
    if doc.path.len == 0 { fail(e,"Cannot reload a scratch buffer"); return false; }
    let meta = path::metadata(doc.path);
    var text: u8[>..] = [];
    var name: u8[>..] = [];
    var bom = false;
    if !read_document(e,doc.path,meta,preferred,text,name,bom) { return false; }
    checkpoint(e);
    if !replace_document(e,text) { return false; }
    checkpoint(e);
    let updated .= e.docs[e.doc];
    updated.last_disk = meta;
    updated.branch.saved = updated.branch.current;
    updated.readonly = disk::readonly(doc.path,meta);
    updated.encoding.clear();
    updated.encoding.append(name);
    updated.bom = bom;
    detect(updated,e.text);
    if e.config.editor_config { ec::apply(updated); }
    refresh_pairs(e);
    return true;
}

fn set_encoding(e: Editor&, label: const u8[:]) {
    if label.len == 0 { message(e,e.docs[e.doc].encoding); return; }
    var test: u8[>..] = [];
    if !encoding::convert("","utf-8",label,test) { fail(e,"unknown encoding"); return; }
    let doc .= e.docs[e.doc];
    doc.encoding.clear();
    doc.encoding.append(label);
}

// Use ordinary transactions so save-time normalization is undoable, and
// every selection (including those in other views) stays on a valid gap.
fn normalize_write(e: Editor&) {
    let doc = e.docs[e.doc];
    if doc.trim_trailing == 1 || (doc.trim_trailing < 0 && e.config.trim_trailing) {
        var t = hx::Transaction {};
        var p = 0;
        while p < e.text.len {
            let end = hx::line_end(e.text,p);
            var q = end;
            while q > p && hx::char_is_whitespace(hx::char_before(e.text,q)) { q = hx::prev_char(e.text,q); }
            hx::delete(t,q,end);
            p = hx::next_line(e.text,end);
        }
        let _ = apply(e,t);
    }
    if e.config.trim_final {
        var p = e.text.len;
        var end = p;
        while p > 0 {
            let prev = hx::end_without_line_ending(e.text[..p]);
            if prev == p { break; }
            end = p;
            p = prev;
        }
        if end < e.text.len {
            var t = hx::Transaction {};
            hx::delete(t,end,e.text.len);
            let _ = apply(e,t);
        }
    }
    if (doc.insert_final_newline == 1 || (doc.insert_final_newline < 0 && e.config.insert_final_newline)) &&
        e.text.len > 0 && hx::get_line_ending(e.text).len == 0 {
        var t = hx::Transaction {};
        hx::change(t,e.text.len,e.text.len,eol(doc));
        let _ = apply(e,t);
    }
}

fn format_document(e: Editor&, auto: bool) -> bool {
    let id = e.docs[e.doc].language;
    if id < 0 { return false; }
    let lang = syntax::language(id);
    if lang.formatter.len == 0 || (auto && !lang.auto_format) { return false; }
    var out: u8[>..] = [];
    var errors: u8[>..] = [];
    let code = proc::run(lang.formatter,lang.arguments,e.cwd,e.text,out,errors);
    if code != 0 || !encoding::valid_utf8(out) {
        if !auto { fail(e,if errors.len > 0 { trim(errors) } else { "Formatter failed or not installed" }); }
        return true;
    }
    let _ = replace_document(e,out);
    return true;
}

fn save(e: Editor&, file: const u8[:], force: bool, format_on_save: bool = true) -> bool {
    var name: u8[>..] = [];
    if file.len == 0 {
        name.append(e.docs[e.doc].path);
        if name.len == 0 { fail(e,"Can't save with no path set!"); return false; }
    } else if !path::canonicalize(file,name) { fail(e,"Invalid path"); return false; }
    let id = document_id(e,name);
    if id >= 0 && id != e.doc { fail(e,"A buffer for this file is already open"); return false; }
    normalize_write(e);
    if format_on_save && e.config.auto_format { let _ = format_document(e,true); }
    checkpoint(e);
    let doc = e.docs[e.doc];
    var data: u8[>..] = [];
    if !encoding::encode(e.text,doc.encoding,doc.bom,data) {
        fail(e,"Cannot represent text in the selected encoding");
        return false;
    }
    var err: u8[>..] = [];
    let expected = if doc.path == name { doc.last_disk } else { path::Metadata {} };
    let created = e.service_active && !path::metadata(name).exists;
    if !disk::save(name,data,expected,force,e.config.atomic_save,err) { fail(e,err); return false; }
    if created { queue_file_event(e,"",name); }
    if doc.path != name { unregister_file(e,e.doc); }
    let saved .= e.docs[e.doc];
    saved.last_disk = path::metadata(name);
    saved.branch.saved = saved.branch.current;
    saved.readonly = false;
    if saved.path != name {
        saved.path.clear();
        saved.path.append(name);
        set_language(saved,syntax::detect(name,e.text));
        refresh_pairs(e);
    }
    e.saved_docs.push(e.doc);
    clear_status(e);
    let lines = hx::line_count(e.text,e.docs[e.doc].revision)-(if ends_with(e.text,"\n") { 1 } else { 0 });
    format(e.status,"'",path::relative(name,e.cwd),"' written, ",lines,"L ",data.len,"B");
    return true;
}

fn save_all(e: Editor&, force: bool, format_on_save: bool = true, scratch: bool = true) -> bool {
    let mode = e.mode;
    let restore = e.restore_cursor;
    let follow = e.follow;
    let current = e.doc;
    var ok = true;
    var errors: u8[>..] = [];
    var access: i64[>..] = [];
    for d in e.docs { access.push(d.last_access); }
    for i in e.docs.len {
        if !e.docs[i].active || !hx::modified(e.docs[i].branch) { continue; }
        if !scratch && e.docs[i].path.len == 0 { continue; }
        if e.doc != i { switch(e,i); }
        if !save(e,"",force,format_on_save) {
            if errors.len > 0 { errors.append(", "); }
            errors.append(e.status);
            ok = false;
        }
    }
    if e.doc != current { switch(e,current); }
    for n,i in access { e.docs[i].last_access = n; }
    e.mode = mode;
    e.restore_cursor = restore;
    e.follow = follow;
    if !ok { fail(e,errors); }
    return ok;
}

fn move_file(e: Editor&, dest: const u8[:], force: bool) -> bool {
    let doc = e.docs[e.doc];
    if doc.path.len == 0 { fail(e,"Cannot move a scratch buffer"); return false; }
    var target: u8[>..] = [];
    if !path::canonicalize(dest,target) { fail(e,"Invalid path"); return false; }
    if is_dir(target) {
        if !ends_with(target,"/") { target.push('/'); }
        target.append(path::basename(doc.path));
    }
    if target == doc.path { return true; }
    if document_id(e,target) >= 0 || target.len >= 4096 { fail(e,"Destination invalid or already open"); return false; }
    if !force && path::metadata(target,false).exists { fail(e,"Destination exists, use :move! to overwrite"); return false; }
    if force { let _ = path::mkdir_all(path::parent(target)); }
    if !rename_file(doc.path,target) { fail(e,"Could not move file"); return false; }
    unregister_file(e,e.doc,target);
    let updated .= e.docs[e.doc];
    updated.path.clear();
    updated.path.append(target);
    updated.last_disk = path::metadata(target);
    set_language(updated,syntax::detect(target,e.text));
    refresh_pairs(e);
    return true;
}
