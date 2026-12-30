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
import core.syntax.transport;
import lsp.connections;
import lsp.action_hint;
import lsp.reports;
import lsp.progress;
import lsp.completion;
import lsp.result;
import term.ui.completion_preview;
import lsp.handlers;
import term.commands.signature;
import term.commands.complete;
import term.commands.movement;
import term.ui.bufferline;
import term.ui.lsp.hover;
import term.ui.lsp.completion;
import lsp.hover;
import term.ui.lsp.signature_help;
import lsp.decorations;
import lsp.inlay_hints;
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
import term.ui.preview;
import term.prompt;
import term.commands.search;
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
    ts::bind_document(id,doc.revision);
    let focused = view == e.tree.focus;
    var opts = display_options(e.config,doc);
    opts.diagnostic_view = (view << 32) | id;
    opts.diagnostic_pause = e.mode == Mode.Insert;
    opts.diagnostic_report = svc::report_revision;
    opts.spinner_ms = svc::spinner_ms(doc.path);
    opts.workspace_diagnostics = svc::workspace_diagnostics();
    if focused {
        let status = opts.status;
        let hint = tui::STATUS_CODE_ACTION_HINT;
        opts.code_action_hint = svc::action_hint(contains(opts.gutters, tui::GUTTER_CODE_ACTION_HINT) ||
            contains(status.left, hint) || contains(status.right, hint) || contains(status.center, hint));
    }
    opts.read_only = doc.readonly;
    opts.encoding = doc.encoding;
    opts.tabs = doc.indent == 0;
    opts.crlf = doc.crlf;
    opts.follow_cursor = focused && e.follow;
    opts.cursor_identity = (view << 32) | id;
    if e.mode == Mode.Insert { opts.cursor_identity = opts.cursor_identity ^ (1 << 60); }
    if e.mode == Mode.Select { opts.cursor_identity = opts.cursor_identity ^ (1 << 61); }
    if !focused || e.ask_trust || e.completion || e.picker.len > 0 || e.popup.len > 0 || e.prompt_kind.len > 0 {
        opts.cursor_smear = false;
    }
    let branch = svc::head(doc.path);
    if branch.len <= opts.branch.cap { opts.branch.append(branch); }
    opts.register = if e.register >= 0 { e.register } else { 0 };
    if doc.language >= 0 {
        let name = syntax::language_name(doc.language);
        if name.len <= opts.language.cap { opts.language.append(name); }
    }
    var short: u8[>..] = [];
    let file = path::display(doc.path,e.cwd,short);
    let modified = hx::modified(doc.branch);
    let clip = opts.diagnostics.other_lines == 0 && svc::large_diagnostics();
    let height = max(1,node.area.height-1);
    if focused {
        let row = if clip { hx::line_number(e.text,cursor(e),doc.revision) } else { -1 };
        svc::decorate(f,doc.path,view,node.vp.top,height,row);
        if e.completion && e.completion_selected >= 0 && e.config.preview_completion {
            var edits: svc::Edit[>..] = [];
            var replacement: u8[>..] = [];
            var ranges: hx::Range[>..] = [];
            let selected = svc::completion_preview(e.completion_selected,replacement,edits,ranges);
            if edits.len > 0 {
                tui::draw_completion_view(f,node.area,e.tree.nodes[view].vp,e.text,e.ranges,e.primary,
                                           file,mode_name(e.mode),modified,true,opts,edits,replacement,ranges,selected,doc.path);
                return;
            }
        }
        tui::draw_view(f,node.area,e.tree.nodes[view].vp,e.text,e.ranges,e.primary,
                       file,mode_name(e.mode),modified,true,opts,doc.path);
    } else {
        let index = state_index(e,view,id);
        var fallback: hx::Range[1] = [hx::point(0)];
        let ranges = if index < 0 { fallback[..] } else { stored_ranges(e.views[index]) };
        let primary = if index < 0 { 0 } else { e.views[index].primary };
        let text = if e.doc == id { e.text[..] } else { stored_text(doc) };
        let row = if clip && primary >= 0 && primary < ranges.len {
            hx::line_number(text,hx::cursor(text,ranges[primary]),doc.revision)
        } else { -1 };
        svc::decorate(f,doc.path,view,node.vp.top,height,row);
        tui::draw_view(f,node.area,e.tree.nodes[view].vp,text,ranges,primary,
                       file,mode_name(e.mode),modified,false,opts,doc.path);
        // A geometry change can move an inactive viewport. Preserve that
        // actual offset when the user next focuses this view.
        if index >= 0 { e.views[index].vp = e.tree.nodes[view].vp; }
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
    if e.pending.len > 0 { tui::pending_info(f,e.pending,e.pending_ch,e.registers); }
    else if e.prefix.len != 0 { tui::key_info(f,mode_name(e.mode),e.prefix,e.config); }
}

fn render(e: Editor&, f: tui::Frame&, cols: i64, rows: i64, out: u8[>..]&) {
    tui::terminal_options(e.config.view);
    if e.redraw {
        tui::invalidate(f);
        e.redraw = false;
    }
    tui::begin_frame(f,cols,rows,if e.prompt_theme.len > 0 { e.prompt_theme[..] } else { e.config.theme[..] });
    // Application::new aligns the focused view with the real terminal
    // dimensions before the first render reserves a bufferline row.
    if e.center_startup {
        e.center_startup = false;
        tui::resize(e.tree,tui::screen(cols,rows));
        let _ = scroll(e,"align_view_center");
    }
    let viewport = tui::bufferline(f,e.docs,e.doc,e.config.view.bufferline);
    tui::resize(e.tree,viewport);
    svc::begin_views();
    for id in 1..e.tree.nodes.len {
        if tui::is_view(e.tree,id) && id != e.tree.focus { render_pane(e,f,id); }
    }
    render_pane(e,f,e.tree.focus);
    svc::end_views();
    render_labels(e,f);
    if e.prompt_kind.len > 0 {
        option_labels(e);
        var history = reg::Values {};
        if e.prompt.len == 0 {
            let name = prompt_register_id(e);
            if name >= 0 { read_register(e,name,history,1); }
        }
        tui::prompt(f,e.prompt_label,e.prompt,e.prompt_pos,reg::get(history,0),
                    is_regex_prompt(e.prompt_kind),e.config.view.cursor_insert);
        var docs: u8[>..] = [];
        if e.prompt_kind == "command_mode" { command_documentation(e.prompt,docs); }
        tui::prompt_suggestions(f,e.prompt_options,e.prompt_complete,docs);
    } else {
        var pending: u8[>..] = [];
        if e.count > 0 { format(pending,e.count); }
        tui::pending_keys(pending,if e.pending.len > 0 { e.pending_keys[..] } else { e.prefix[..] },e.sticky);
        render_info(e,f);
        if e.status.len > 0 { tui::message(f,e.status,e.error,pending,e.restricted,e.recording); }
        else { tui::message(f,"",false,pending,e.restricted,e.recording); }
    }
    if e.service_dialog {
        tui::select_dialog(f,e.title,e.choices,e.choice);
        e.picker_page = max(1,f.list_area.height);
    } else if e.picker.len > 0 {
        if tui::overlaid(f.bounds).width > 72 { picker_preview(e); }
        else { pick::cancel_preview(); e.preview_index = -1; }
        var history = reg::Values {};
        if e.query.len == 0 && has_picker_history(e) { read_register(e,e.picker_reg,history,1); }
        let options = picker_preview_options(e);
        let id = picker_preview_doc(e);
        if id >= 0 { svc::decorate_diagnostics(f,e.docs[id].path); }
        tui::picker(f,e.title,e.query,e.filtered,e.choice,e.picker_total,e.picker_pos,
                    picker_preview_text(e),e.preview_name,e.preview_line,options,e.candidates.len,
                    e.picker == "global_search",e.picker_busy,e.picker_path,e.preview_last_line,
                    e.picker_preview && (e.picker != "service" || e.service_preview) && e.picker != "command_palette",
                    reg::get(history,0));
        e.picker_page = max(1,f.list_area.height);
    } else if e.completion {
        var docs: u8[>..] = [];
        let _ = svc::completion_documentation(e.completion_selected,docs);
        tui::completion(f,e.completion_items,e.completion_selected,docs,svc::completion_styles(),
                        tui::completion_columns(),svc::menu.revision);
        e.completion_height = max(1,f.list_area.height);
    }
    if e.picker.len == 0 && !e.service_dialog && e.popup.len > 0 &&
       (!e.completion || e.popup_title == "Signature help") {
        if e.popup_title == "Signature help" {
            let a,b = svc::signature_parameter();
            let index,count = svc::signature_index();
            tui::signature_help(f,e.popup,syntax::language_name(e.docs[e.doc].language),
                                a,b,index,count,e.popup_offset);
            if e.completion && !f.popup_attached { e.popup.clear(); }
        } else if e.popup_title == "Hover" {
            let index,count = svc::hover_index();
            tui::hover(f,e.popup,e.popup_offset,svc::hover_server(),index,count);
        } else { tui::popup(f,e.popup_title,e.popup,e.popup_offset); }
        if f.popup_pages >= 0 { e.popup_offset = f.popup_pages; }
    }
    if e.ask_trust { tui::workspace_trust(f,e.trust_selection); }
    tui::end_frame(f,out);
}
