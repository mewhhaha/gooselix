// helix-term/src/application.rs -- initial documents and view placement.
namespace editor;
import os;
import core.position;
import core.selection;
import core.syntax;
import platform.linux;
import stdx.path;
import view.document;
import view.editor;
import view.encoding;
import view.files;
import term.args;
import term.commands.typed_files;
import term.picker;
import term.terminal;

fn place(e: Editor&, id: i64, pos: hx::Position, split: i64, first: bool) {
    if first || split != 0 { switch(e,id,split); }
    if id == e.doc {
        let r = hx::point(hx::pos_at_coords(e.text,pos,true));
        if first || split != 0 { select(e,r); }
        else { e.ranges.push(r); normalize(e); }
        return;
    }
    let view = e.tree.focus;
    var state = state_index(e,view,id);
    if state < 0 {
        state = e.views.len;
        e.views.push(ViewState { view:view, doc:id, .. });
    }
    let doc = e.docs[id];
    let text = stored_text(doc);
    var ranges: hx::Range[>..] = [];
    ranges.append(stored_ranges(e.views[state]));
    ranges.push(hx::point(hx::pos_at_coords(text,pos,true)));
    var primary = 0;
    hx::ensure_invariants(text,ranges,primary);
    store_selection(e.views[state],ranges,primary);
}

fn startup(e: Editor&, opts: const cli::Args&) -> bool {
    if opts.tutor { switch(e,new_buffer(e,"",TUTOR)); return true; }
    let directory = opts.files.len > 0 && is_dir(opts.files[0].path);
    var n = 0;
    for file,i in opts.files {
        if i == 0 && directory { continue; }
        if is_dir(file.path) { fail(e,"To open a directory pass it as the first argument"); return false; }
        let meta = path::metadata(file.path);
        if meta.exists && !path::regular(meta) { continue; }
        let size = e.docs.len;
        let id = load_document(e,file.path);
        if id < 0 { return false; }
        place(e,id,file.pos,if id == size { opts.split } else { 0 },n == 0);
        if id == size { n += 1; }
    }
    if e.doc < 0 || opts.stdin {
        var data: u8[>..] = [];
        if opts.stdin || (opts.files.len == 0 && !is_terminal(0)) { read_stdin(data); }
        var text: u8[>..] = [];
        var name: u8[>..] = [];
        var bom = false;
        if !encoding::decode(data,"",text,name,bom) { fail(e,"Could not decode stdin"); return false; }
        let id = new_buffer(e,"",text);
        switch(e,id);
        e.docs[id].bom = bom;
        e.docs[id].encoding.clear();
        e.docs[id].encoding.append(name);
    }
    if n > 0 && !e.error && !e.headless {
        format(e.status,"Loaded ",n,if n == 1 { " file." } else { " files." });
    }
    if directory { file_picker(e,opts.files[0].path,false); }
    return true;
}

fn log_message(e: const Editor&, text: const u8[:]) {
    if text.len == 0 || e.config.log_file.len == 0 { return; }
    if !path::mkdir_all(path::parent(e.config.log_file)) { return; }
    let fd = unix::hx_open(e.config.log_file,1089,384);
    if fd < 0 { return; }
    let _ = unix::write_all(fd,text);
    let _ = unix::write_all(fd,"\n");
    let _ = unix::hx_close(fd);
}
