import os;
import loader.walk;
import loader.editorconfig;
import term.settings;
import view.document;
import stdx.path;

fn main() {
    let av = args();
    if av.len < 2 { print("Run tests/core_walk.py to prepare the temporary workspace"); return; }
    let root = av[1];
    let mode = if av.len > 2 { av[2] } else { "files" };
    var cfg = editor::Config {};
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if mode == "config" {
        var doc = editor::Document {};
        doc.path.append(root);
        ec::apply(doc);
        format(out,doc.indent,"|",doc.tab_width,"|",doc.text_width,"|",doc.trim_trailing,"|",doc.insert_final_newline,"|",doc.encoding);
    } else if mode == "entries" {
        assert(walk::entries(root,cfg,out,err));
    } else {
        if mode == "noignore" { cfg.git_ignore = false; cfg.ignore = false; cfg.hidden = false; }
        if mode == "depth" { cfg.max_depth = 1; }
        if mode == "links" { cfg.deduplicate_links = false; }
        if mode == "parents" { cfg.parents = false; }
        if mode == "nofollow" { cfg.follow_symlinks = false; }
        assert(walk::files(root,cfg,out,err));
    }
    write_stdout(out);
}
