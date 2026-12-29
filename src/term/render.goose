// helix-term/src/application.rs -- compose all windows and transient layers
// against the same snapshot. Only end_frame emits terminal output.
namespace editor;
import os;
import core.chars;
import core.graphemes;
import core.history;
import core.line_ending;
import core.selection;
import core.syntax;
import lsp.connections;
import lsp.decorations;
import vcs.service;
import stdx.path;
import view.document;
import view.editor;
import view.graphics;
import view.register;
import view.theme;
import view.tree;
import tui.buffer;
import tui.backend.protocol;
import tui.text;
import tui.terminal;
import term.picker;
import term.ui.editor;
import term.ui.completion;
import term.ui.info;
import term.ui.picker;
import term.ui.popup;
import term.ui.overlay;
import term.ui.prompt;

fn render_pane(e: Editor&, f: tui::Frame&, view: i64) {
    let node = e.tree.nodes[view];
    let id = node.doc;
    let doc = e.docs[id];
    let focused = view == e.tree.focus;
    var opts = display_options(e.config,doc);
    opts.read_only = doc.readonly;
    opts.encoding = doc.encoding;
    opts.tabs = doc.indent == 0;
    opts.crlf = doc.crlf;
    opts.follow_cursor = focused && e.follow;
    opts.cursor_identity = (view << 32) | id;
    opts.cursor_identity = opts.cursor_identity ^ (node.vp.top << 16) ^ node.vp.left ^ (node.vp.wrap_offset << 48);
    if e.mode == Mode.Insert { opts.cursor_identity = opts.cursor_identity ^ (1 << 60); }
    if e.mode == Mode.Select { opts.cursor_identity = opts.cursor_identity ^ (1 << 61); }
    if !focused || e.ask_trust || e.picker.len > 0 || e.popup.len > 0 || e.prompt_kind.len > 0 {
        opts.cursor_smear = false;
    }
    if id == e.doc && svc::head().len <= opts.branch.cap { opts.branch.append(svc::head()); }
    opts.register = if e.register >= 0 { e.register } else { 0 };
    if doc.language >= 0 {
        let name = syntax::language_name(doc.language);
        if name.len <= opts.language.cap { opts.language.append(name); }
    }
    let file = path::relative(doc.path,e.cwd);
    let modified = hx::modified(doc.branch);
    svc::decorate(f,doc.path);
    if focused {
        tui::draw_view(f,node.area,e.tree.nodes[view].vp,e.text,e.ranges,e.primary,
                       file,mode_name(e.mode),modified,true,opts);
    } else {
        let index = state_index(e,view,id);
        var fallback: hx::Range[1] = [hx::point(0)];
        let ranges = if index < 0 { fallback[..] } else { stored_ranges(e.views[index]) };
        let primary = if index < 0 { 0 } else { e.views[index].primary };
        let text = if e.doc == id { e.text[..] } else { stored_text(doc) };
        tui::draw_view(f,node.area,e.tree.nodes[view].vp,text,ranges,primary,
                       file,"normal",modified,false,opts);
    }
}

struct JumpGlyph { pos: i64, ch: i64 }

fn render_labels(e: const Editor&, f: tui::Frame&) {
    if e.labels.len == 0 { return; }
    var labels: JumpGlyph[>..] = [];
    let n = e.alphabet.len;
    for r,i in e.labels {
        if e.label_first >= 0 && e.label_first != i/n { continue; }
        let start = hx::lo(r);
        labels.push(JumpGlyph { pos:start, ch:e.alphabet[i/n] });
        labels.push(JumpGlyph { pos:hx::next_grapheme(e.text,start), ch:e.alphabet[i%n] });
    }
    sort(labels) { a,b => a.pos < b.pos };
    let view = e.tree.nodes[e.tree.focus];
    let style = tui::themed(f,"ui.virtual.jump-label");
    var i = 0;
    var glyph: u8[>..] = [];
    for y in view.area.y..view.area.y+view.area.height-1 {
        for x in view.area.x+view.vp.gutter..view.area.x+view.area.width {
            let at = tui::source_byte(f,x,y);
            if at < 0 { continue; }
            while i < labels.len && labels[i].pos < at { i += 1; }
            if i >= labels.len { return; }
            if at == labels[i].pos {
                glyph.clear();
                push_utf8(glyph,labels[i].ch);
                let _ = tui::set_string(f,x,y,glyph,1,style);
                i += 1;
            }
        }
    }
}

fn render_info(e: const Editor&, f: tui::Frame&) {
    if !e.config.auto_info { return; }
    if starts_with(e.pending,"select_textobject_") {
        tui::info(f,if ends_with(e.pending,"around") { "Match around" } else { "Match inside" },
            "w W   Word / WORD\np     Paragraph\nm     Closest pair\nf     Function\nt     Type\na     Argument\nc     Comment\nT     Test\ne     Entry\nx     XML element\ng     Change");
    } else if starts_with(e.pending,"surround_") {
        tui::info(f,"Surround","m     Nearest matching pair\n( )   Parentheses\n[ ]   Square brackets\n{ }   Braces\n< >   Angle brackets");
    } else if e.pending == "insert_register" || e.pending == "select_register" || e.pending == "copy_between_registers" {
        var body: u8[>..] = [];
        for entry in e.registers.list {
            if entry.items.start == entry.items.end { continue; }
            var values = reg::Values {};
            reg::saved(e.registers,entry.name,values);
            let first = reg::get(values,0);
            push_utf8(body,entry.name);
            let end = hx::floor_grapheme(first,min(48,hx::line_end(first,0)));
            format(body,"  ",first[..end],"\n");
        }
        if body.len > 0 { tui::info(f,"Registers",body); }
    } else if e.prefix.len != 0 { tui::key_info(f,mode_name(e.mode),e.prefix); }
}

fn render(e: Editor&, f: tui::Frame&, cols: i64, rows: i64, out: u8[>..]&) {
    tui::terminal_options(e.config.view);
    if e.redraw {
        tui::invalidate(f);
        e.redraw = false;
    }
    tui::begin_frame(f,cols,rows,e.config.theme);
    tui::resize(e.tree,tui::screen(f.bounds.width,f.bounds.height));
    for id in 1..e.tree.nodes.len {
        if tui::is_view(e.tree,id) && id != e.tree.focus { render_pane(e,f,id); }
    }
    render_pane(e,f,e.tree.focus);
    render_labels(e,f);
    if e.prompt_kind.len > 0 {
        tui::prompt(f,e.prompt_label,e.prompt,e.prompt_pos);
        if e.prompt_options.len > 0 { tui::completion(f,e.prompt_options,e.prompt_complete); }
    } else {
        var pending: u8[>..] = [];
        if e.recording >= 0 { pending.append("rec @"); push_utf8(pending,e.recording); pending.push(' '); }
        if e.count > 0 { format(pending,e.count); }
        if e.register >= 0 { pending.push('"'); push_utf8(pending,e.register); }
        pending.append(e.prefix);
        if e.pending.len > 0 { pending.append(e.pending); }
        if e.status.len > 0 { tui::message(f,e.status,e.error,pending); }
        else { tui::message(f,svc::diagnostic_at(cursor(e)),false,pending); }
        render_info(e,f);
    }
    if e.picker.len > 0 {
        if tui::overlaid(f.bounds).width > 72 { picker_preview(e); }
        tui::picker(f,e.title,e.query,e.filtered,e.choice,e.picker_total,e.picker_pos,
                    e.preview,e.preview_name,e.preview_line,e.config.view,e.candidates.len,
                    e.picker == "global_search",e.picker_busy,e.picker_path,e.preview_last_line,
                    e.picker_preview && e.picker != "service" && e.picker != "command_palette");
        e.picker_page = max(1,f.list_area.height);
    } else if e.completion {
        tui::completion(f,e.completion_items,e.completion_selected);
    } else if e.popup.len > 0 {
        tui::popup(f,e.title,e.popup,e.popup_offset);
    }
    if e.ask_trust {
        var body: u8[>..] = [];
        format(body,e.root,"\n\n");
        if e.trust_stale { body.append("Workspace settings have changed.\n"); }
        body.append("Local settings can run commands.\n\n[y] Trust workspace   [n] Skip   [x] Always exclude");
        tui::popup(f,"Trust this workspace?",body);
    }
    tui::end_frame(f,out);
}
