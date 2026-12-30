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
import lsp.completion;
import lsp.result;
import term.ui.completion_preview;
import lsp.handlers;
import term.commands.signature;
import term.commands.complete;
import term.ui.bufferline;
import term.ui.lsp.hover;
import term.ui.lsp.signature_help;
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
import term.ui.select;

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
        if e.completion && e.completion_selected >= 0 && e.config.preview_completion {
            var edits: svc::Edit[>..] = [];
            var replacement: u8[>..] = [];
            var ranges: hx::Range[>..] = [];
            let selected = svc::completion_preview(e.completion_selected,replacement,edits,ranges);
            if edits.len > 0 {
                tui::draw_completion_view(f,node.area,e.tree.nodes[view].vp,e.text,e.ranges,e.primary,
                                           file,mode_name(e.mode),modified,true,opts,edits,replacement,ranges,selected);
                return;
            }
        }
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
    tui::begin_frame(f,cols,rows,if e.prompt_theme.len > 0 { e.prompt_theme[..] } else { e.config.theme[..] });
    let viewport = tui::bufferline(f,e.docs,e.doc,e.config.view.bufferline);
    tui::resize(e.tree,viewport);
    for id in 1..e.tree.nodes.len {
        if tui::is_view(e.tree,id) && id != e.tree.focus { render_pane(e,f,id); }
    }
    render_pane(e,f,e.tree.focus);
    render_labels(e,f);
    if e.prompt_kind.len > 0 {
        option_labels(e);
        tui::prompt(f,e.prompt_label,e.prompt,e.prompt_pos);
        var docs: u8[>..] = [];
        if e.prompt_kind == "command_mode" { command_documentation(e.prompt,docs); }
        tui::prompt_suggestions(f,e.prompt_options,e.prompt_complete,docs);
    } else {
        var pending: u8[>..] = [];
        if e.count > 0 { format(pending,e.count); }
        if e.register >= 0 { pending.push('"'); push_utf8(pending,e.register); }
        tui::pending_keys(pending,if e.pending.len > 0 { e.pending_keys[..] } else { e.prefix[..] });
        if e.status.len > 0 { tui::message(f,e.status,e.error,pending,e.restricted,e.recording); }
        else { tui::message(f,svc::diagnostic_at(cursor(e)),false,pending,e.restricted,e.recording); }
        render_info(e,f);
    }
    if e.service_dialog {
        tui::select_dialog(f,e.title,e.choices,e.choice);
        e.picker_page = max(1,f.list_area.height);
    } else if e.picker.len > 0 {
        if tui::overlaid(f.bounds).width > 72 { picker_preview(e); }
        tui::picker(f,e.title,e.query,e.filtered,e.choice,e.picker_total,e.picker_pos,
                    e.preview,e.preview_name,e.preview_line,e.config.view,e.candidates.len,
                    e.picker == "global_search",e.picker_busy,e.picker_path,e.preview_last_line,
                    e.picker_preview && e.picker != "service" && e.picker != "command_palette");
        e.picker_page = max(1,f.list_area.height);
    } else if e.completion {
        var docs: u8[>..] = [];
        let _ = svc::completion_documentation(e.completion_selected,docs);
        tui::completion(f,e.completion_items,e.completion_selected,docs);
        e.completion_height = max(1,f.list_area.height);
    } else if e.popup.len > 0 {
        if e.title == "Signature help" {
            let a,b = svc::signature_parameter();
            let index,count = svc::signature_index();
            tui::signature_help(f,e.popup,syntax::language_name(e.docs[e.doc].language),
                                a,b,index,count,e.popup_offset);
        } else if e.title == "Hover" { tui::hover(f,e.popup,e.popup_offset); }
        else { tui::popup(f,e.title,e.popup,e.popup_offset); }
    }
    if e.ask_trust { tui::workspace_trust(f,e.trust_selection); }
    tui::end_frame(f,out);
}
