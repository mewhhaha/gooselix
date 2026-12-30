import os;
import loader.walk;
import loader.ignore;
import loader.editorconfig;
import core.editor_config;
import term.settings;
import view.document;
import stdx.path;

fn settings(out: u8[>..]&) {
    var input: u8[>..] = [];
    read_stdin(input);
    for filename in split(input,0) {
        if filename.len == 0 { continue; }
        let props = ec::lookup(filename);
        let indent,tabs = ec::indent_settings(props);
        let charset = props.values[ec::CHARSET];
        let name = if charset < 0 { "-" } else { ec::ENCODINGS[charset] };
        format(out,indent," ",tabs," ",props.values[ec::LINE_ENDING]," ",name," ",
               props.values[ec::TRIM]," ",props.values[ec::FINAL_NEWLINE]," ",
               props.values[ec::LINE_LENGTH],"\n");
    }
}

fn main() {
    let av = args();
    if av.len < 2 { print("Run tests/core_walk.py to prepare the temporary workspace"); return; }
    let root = av[1];
    let mode = if av.len > 2 { av[2] } else { "files" };
    var cfg = editor::Config {};
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if mode == "settings" { settings(out); }
    else if mode == "config" {
        var doc = editor::Document {};
        doc.path.append(root);
        ec::apply(doc);
        format(out,doc.indent,"|",doc.tab_width,"|",max(doc.text_width,0),"|",doc.trim_trailing,"|",doc.insert_final_newline,"|",doc.encoding);
    } else if mode == "entries" {
        assert(walk::entries(root,cfg,out,err));
        var stream: u8[>..] = [];
        assert(walk::begin_files(root,cfg,err,false,true));
        assert(walk::next_files(stream,1) && stream.len == 0);
        walk::cancel_files();
        assert(!walk::next_files(stream,-1) && stream.len == 0);
        assert(walk::begin_files(root,cfg,err,false,true));
        cfg.explorer_flatten_dirs = !cfg.explorer_flatten_dirs;
        cfg.explorer_hidden = !cfg.explorer_hidden;
        var attempts = 0;
        while walk::next_files(stream,clock_ns()+2500) {
            attempts += 1;
            assert(attempts < 100000);
            assert(stream.len == 0 || stream[stream.len-1] != '\n');
        }
        assert(stream == out);
        assert(!walk::next_files(stream,-1) && stream == out);
    } else if mode == "search" {
        assert(walk::begin_files(root,cfg,err,true));
        assert(!walk::next_files(out,-1));
    } else if mode == "complete" {
        let opts = walk::Options { explorer:true, depth:1, all_files:true, .. };
        assert(walk::enumerate(root,opts,out,err));
    } else if mode == "incremental" {
        assert(walk::begin_files(root,cfg,err));
        assert(walk::next_files(out,clock_ns()));
        assert(out.len == 0);
        walk::cancel_files();
        assert(!walk::next_files(out,clock_ns()+1000000));
        assert(out.len == 0);
        assert(walk::begin_files(root,cfg,err));
        assert(!walk::begin_files("",cfg,err));
        assert(err.len > 0);
        assert(!walk::next_files(out,clock_ns()+1000000));
        err.clear();
        assert(walk::begin_files(root,cfg,err));
        cfg.hidden = false;
        cfg.ignore = false;
        cfg.git_ignore = false;
        cfg.max_depth = 1;
        var explorer: u8[>..] = [];
        assert(walk::entries(root,cfg,explorer,err));
        var complete: u8[>..] = [];
        assert(walk::files(root,cfg,complete,err));
        var attempts = 0;
        while walk::next_files(out,clock_ns()+2500) {
            attempts += 1;
            assert(attempts < 100000);
            assert(out.len == 0 || out[out.len-1] != '\n');
        }
        assert(attempts > 0);
        assert(!walk::next_files(out,clock_ns()+1000000));
        cfg.max_depth = 0;
        assert(walk::begin_files(root,cfg,err));
        assert(!walk::next_files(out,clock_ns()+1000000));
    } else {
        if mode == "noignore" { cfg.git_ignore = false; cfg.ignore = false; cfg.hidden = false; }
        if mode == "show" { cfg.hidden = false; }
        if mode == "globalonly" { cfg.git_ignore = false; cfg.git_exclude = false; }
        if mode == "gitonly" { cfg.ignore = false; cfg.git_global = false; cfg.git_exclude = false; }
        if mode == "depth" { cfg.max_depth = 1; }
        if mode == "links" { cfg.deduplicate_links = false; }
        if mode == "parents" { cfg.parents = false; }
        if mode == "nofollow" { cfg.follow_symlinks = false; }
        assert(walk::files(root,cfg,out,err));
    }
    write_stdout(out);
}
