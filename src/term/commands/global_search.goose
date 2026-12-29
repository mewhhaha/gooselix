// helix-term/src/commands.rs -- workspace search. Open buffers win over
// the on-disk contents, and matching spans retain absolute document gaps.
namespace editor;
import os;
import core.chars;
import core.line_ending;
import core.search.compiler;
import core.search.matcher;
import core.search.program;
import loader.walk;
import stdx.path;
import view.document;
import view.editor;
import view.encoding;
import view.files;
import term.ui.line;

fn search_file(e: Editor&, p: const hxre::Program&, m: hxre::Machine&, name: const u8[:],
               file: const u8[:], text: const u8[:]) {
    var it = hxre::Iter {};
    var row = 0;
    var start = 0;
    var a = -1;
    while it.at <= text.len {
        let hit = hxre::next_match(p,m,text,it,text.len,false);
        if hit.start < 0 { break; }
        while start < hit.start {
            let next = hx::next_line(text,start);
            if next > hit.start || next == start { break; }
            start = next;
            row += 1;
        }
        if a < 0 {
            a = e.choice_data.len;
            e.choice_data.append(file);
        }
        let end = hx::line_end(text,start);
        let last = min(end,start+400);
        var q = last;
        while q > start && q < text.len && (text[q]&192) == 128 { q -= 1; }
        if e.choices.len > 0 { e.choices.push('\n'); }
        format(e.choices,name,":",row+1,":",hit.start-start+1,"  ",trim(text[start..q]));
        e.targets.push(Choice { a:a, b:e.choice_data.len, row:row, start:hit.start, end:hit.end, .. });
        if end >= text.len { break; }
        // Display one result per matching line, like grep's line sink.
        it.at = max(it.at,hx::next_line(text,end));
    }
}

fn global_search(e: Editor&, pattern: const u8[:]) -> bool {
    if pattern.len == 0 { return false; }
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    if !hxre::compile(p,pattern,e.config.smart_case,false,err) { fail(e,err); return false; }
    var files: u8[>..] = [];
    if !walk::files(e.root,e.config,files,err) { fail(e,err); return false; }
    var file: u8[>..] = [];
    var text: u8[>..] = [];
    for name in split(files,'\n') {
        if name.len == 0 { continue; }
        file.clear();
        path::join(e.root,name,file);
        let id = document_id(e,file);
        if id == e.doc {
            search_file(e,p,m,name,file,e.text);
        } else if id >= 0 {
            let doc = e.docs[id];
            search_file(e,p,m,name,file,stored_text(doc));
        } else {
            text.clear();
            if !read_file(file,text) || find(text,"\0") >= 0 || !encoding::valid_utf8(text) { continue; }
            search_file(e,p,m,name,file,text);
        }
    }
    return true;
}
