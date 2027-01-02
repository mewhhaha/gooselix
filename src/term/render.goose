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
import lsp.requests;
import term.ui.lsp.signature_help;
import lsp.decorations;
import lsp.inlay_hints;
import vcs.service;
import stdx.path;
import view.document;
import view.editor;
import view.workspace;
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
import term.ui.text_decorations;
import term.ui.completion;
import term.ui.info;
import term.ui.picker;
import term.ui.popup;
import term.layers;
import term.ui.overlay;
import term.ui.prompt;
import term.ui.select;

// The options of a view with what its statusline and gutter show.
fn pane_options(e: Editor&, f: const tui::Frame&, view: i64) -> tui::Options {
    let id = e.tree.nodes[view].doc;
    let doc = e.docs[id];
    let focused = view == e.tree.focus;
    var opts = display_options(e.config, doc);
    opts.diagnostic_view = (view << 32) | id;
    opts.diagnostic_pause = e.mode == Mode.Insert;
    opts.diagnostic_report = svc::report_counts.revision;
    opts.spinner_ms = svc::spinner_ms(doc.path);
    opts.workspace_diagnostics = svc::workspace_diagnostics();
    if focused {
        let status = opts.status;
        let data = f.layout_bytes[..];
        opts.code_action_hint = svc::action_hint(
            tui::lists_hint(tui::layout_value(opts.layout, data, tui::LAYOUT_GUTTERS, opts.gutters), tui::GUTTERS) ||
            tui::lists_hint(tui::layout_value(opts.layout, data, tui::LAYOUT_LEFT, status.left), tui::STATUS_ELEMENTS) ||
            tui::lists_hint(tui::layout_value(opts.layout, data, tui::LAYOUT_RIGHT, status.right), tui::STATUS_ELEMENTS) ||
            tui::lists_hint(tui::layout_value(opts.layout, data, tui::LAYOUT_CENTER, status.center), tui::STATUS_ELEMENTS));
    }
    opts.read_only = doc.readonly;
    opts.encoding = doc.encoding;
    opts.tabs = doc.indent == 0;
    opts.crlf = doc.crlf;
    opts.follow_cursor = focused && e.follow;
    opts.cursor_identity = (view << 32) | id;
    if e.mode == Mode.Insert { opts.cursor_identity = opts.cursor_identity ^ (1 << 60); }
    if e.mode == Mode.Select { opts.cursor_identity = opts.cursor_identity ^ (1 << 61); }
    if !focused || e.ask_trust || e.completion || picking(e) || e.popup.len > 0 || prompting(e) {
        opts.cursor_smear = false;
    }
    let branch = svc::head(doc.path);
    if branch.len <= opts.branch.cap { opts.branch.append(branch); }
    // An open prompt keeps the register that its command took.
    opts.register = if e.register >= 0 && !prompting(e) { e.register } else { 0 };
    opts
}

fn render_pane(e: Editor&, f: tui::Frame&, view: i64) {
    let node = e.tree.nodes[view];
    let id = node.doc;
    let doc = e.docs[id];
    ts::bind_document(id, doc.revision);
    let focused = view == e.tree.focus;
    var opts = pane_options(e, f, view);
    var short: u8[>..] = [];
    let file = path::display(doc.path, e.cwd, short);
    let modified = hx::modified(doc.branch);
    let clip = opts.diagnostics.other_lines == 0 && svc::large_diagnostics();
    let height = max(1, node.area.height-1);
    // The fork edits the document for a preview.
    var edits: svc::Edit[>..] = [];
    var replacement: u8[>..] = [];
    var ranges: hx::Range[>..] = [];
    var selected = -1;
    if id == e.doc && e.completion && e.completion_selected >= 0 && e.config.preview_completion {
        selected = svc::completion_preview(e.completion_selected, replacement, edits, ranges);
    }
    if focused {
        let row = if clip { hx::line_number(hx::live, cursor(e), doc.revision) } else { -1 };
        svc::decorate(f, doc.path, view, node.vp.top, height, row);
        if e.labels.len > 0 { tui::jump_labels(f, active_text(e), e.labels, e.alphabet); }
        if edits.len > 0 {
            let moved = e.menu_ranges.len > 0;
            let from = if moved { e.menu_ranges[..] } else { e.ranges[..] };
            tui::draw_completion_view(f, node.area, e.tree.nodes[view].vp, active_text(e), from,
                                       if moved { e.menu_primary } else { e.primary },
                                       file, e.mode, true, true, opts, edits, replacement, ranges, selected, doc.path);
            return;
        }
        let text = if opts.cursorcolumn { near_text(e) } else { text_through(e, hx::hi(e.ranges[e.primary])) };
        note_unseen(opts, text);
        tui::draw_view(f, node.area, e.tree.nodes[view].vp, text, e.ranges, e.primary,
                       file, e.mode, modified, true, opts, doc.path);
    } else {
        let state .= view_state(e, view, id);
        var fallback: hx::Range[1] = [hx::point(0)];
        let own = if state { stored_ranges(state) } else { fallback[..] };
        let primary = if state { state.primary } else { 0 };
        let here = e.doc == id;
        let text = if here && edits.len == 0 { view_text(e, node.vp, if own.len > 0 { hx::hi(own[clamp(primary, 0, own.len-1)]) } else { 0 }) }
                   else if here { active_text(e) } else { stored_text(doc) };
        if here { note_unseen(opts, text); }
        let row = if clip && primary >= 0 && primary < own.len {
            hx::line_number(text, hx::cursor(text, own[primary]), doc.revision)
        } else { -1 };
        svc::decorate(f, doc.path, view, node.vp.top, height, row);
        if edits.len > 0 {
            tui::draw_completion_view(f, node.area, e.tree.nodes[view].vp, text, own, primary, file,
                                       e.mode, true, false, opts, edits, replacement, [], -1, doc.path);
        } else {
            tui::draw_view(f, node.area, e.tree.nodes[view].vp, text, own, primary,
                           file, e.mode, modified, false, opts, doc.path);
        }
        // A geometry change can move an inactive viewport. Preserve that
        // actual offset when the user next focuses this view.
        if state { state.vp = e.tree.nodes[view].vp; }
    }
}

fn render_info(e: const Editor&, f: tui::Frame&) {
    if !e.config.auto_info { return; }
    if !e.callback_help_hidden && tui::has_callback_info(e.pending) {
        tui::pending_info(f, e.pending, e.pending_ch, e.registers);
    } else if e.prefix.len != 0 && !e.sticky_help_hidden {
        let mode = if e.sticky.len > 0 { e.sticky_mode } else { e.mode };
        tui::key_info(f, mode, e.prefix, e.config);
    }
}

// Draw the questions of one level: below the picker, below the popup or
// above both.
fn render_questions(e: Editor&, f: tui::Frame&, level: i64) {
    for question in svc::questions {
        let place = if !question.above_menu && picking(e) { 0 }
                    else if !question.above_popup && e.popup.len > 0 { 1 } else { 2 };
        if place != level { continue; }
        var message: u8[>..] = [];
        var options: u8[>..] = [];
        var answer: u8[>..] = [];
        svc::read_question(question, message, options, answer);
        tui::select_dialog(f, message, options, question.choice);
        e.question_page = max(1, f.list_area.height);
    }
}

// Popups refer to the cursor of the focused view, also while a prompt or a
// picker has the terminal cursor.
fn render_popup(e: Editor&, f: tui::Frame&, anchor: tui::Cursor) {
    let actual = f.cursor;
    f.cursor = anchor;
    // A new popup takes the place of an open one at its own position.
    if e.popup_fresh { f.popup_anchor = tui::Cursor {}; e.popup_fresh = false; }
    match e.popup_kind {
        Signature => {
            let a, b = svc::signature_parameter();
            let index, count = svc::signature_index();
            tui::signature_help(f, e.popup, syntax::language_name(e.docs[e.doc].language),
                                a, b, index, count, e.popup_offset, svc::signature_list.label);
            if e.completion && !f.popup_attached { e.popup.clear(); }
        },
        Hover => {
            let index, count = svc::hover_index();
            tui::hover(f, e.popup, e.popup_offset, svc::hover_server(), index, count);
        },
        Shell => { tui::shell_popup(f, e.popup, e.popup_offset); },
        Variables, InvalidRegex => { tui::text_popup(f, e.popup, e.popup_kind); },
    }
    f.cursor = actual;
    if f.popup_pages >= 0 { e.popup_offset = f.popup_pages; }
}

fn render_picker(e: Editor&, f: tui::Frame&, covered: bool) {
    locate_choice(e);
    if tui::overlaid(f.bounds).width > 72 { picker_preview(e); }
    else { pick::cancel_preview(); e.preview_index = -1; }
    var history = reg::Values {};
    if e.query.len == 0 && has_picker_history(e) { read_register(e, e.picker_reg, history, 1); }
    let options = picker_preview_options(e);
    var shown: u8[>..] = [];
    preview_path(e, shown);
    if shown.len > 0 {
        if picker_preview_doc(e) >= 0 { svc::decorate_diagnostics(f, shown); }
        else { svc::decorate_preview(f, shown, e.preview, e.cwd, e.local_trust); }
    }
    // Column widths only grow, and a reopened picker keeps them.
    if f.picker_opened != e.picker_opened { tui::switch_table(f, e.table, e.picker_opened, covered); }
    tui::picker(f, e.table, e.query, e.filtered, e.choice, e.picker_total, e.picker_pos,
                picker_preview_text(e), e.preview_name, e.preview_line, options, e.candidates.len,
                e.picker_busy && e.picker_due < 0, e.picker_path, e.preview_last_line,
                e.picker_preview && (e.picker != Picker.Service || e.service_preview) && e.picker != Picker.Commands,
                reg::get(history, 0), e.picker_anchor_byte);
}

// Code actions are a Popup<Menu> at the cursor of the document with no
// message box, over whatever was open when they arrived. The menu itself
// manages overflow, as it does for completions.
fn render_menu(e: Editor&, f: tui::Frame&, anchor: tui::Cursor) {
    if lower_layer(e) {
        render_picker(e, f, true);
        raise_layer(e);
    }
    let actual = f.cursor;
    f.cursor = anchor;
    let _ = tui::menu(f, e.choices, e.choice);
    f.cursor = actual;
    e.picker_page = max(1, f.list_area.height);
}

fn render_prompt(e: Editor&, f: tui::Frame&) {
    option_labels(e);
    var history = reg::Values {};
    if e.prompt.len == 0 {
        let name = prompt_register_id(e);
        if name >= 0 { read_register(e, name, history, 1); }
    }
    var docs: u8[>..] = [];
    if e.prompt_kind == Prompt.Command { command_documentation(e.prompt, docs); }
    tui::prompt_suggestions(f, e.prompt_options, e.prompt_complete, docs, e.prompt_styles, e.prompt_ends, e.prompt_width);
    tui::prompt(f, e.prompt_label, e.prompt, e.prompt_pos, reg::get(history, 0),
                is_regex_prompt(e.prompt_kind), e.config.view.cursor_insert);
}

fn render_message(e: Editor&, f: tui::Frame&) {
    var pending: u8[>..] = [];
    let callback = e.pending != keys::Waiting.None || e.labels.len > 0;
    if e.count > 0 && !callback { format(pending, e.count); }
    tui::pending_keys(pending, if callback { e.pending_keys[..] } else { e.prefix[..] }, e.sticky);
    let restricted = restricted_for_doc(e, e.doc);
    if e.status.len > 0 { tui::message(f, e.status, e.error, pending, restricted, e.recording); }
    else { tui::message(f, "", false, pending, restricted, e.recording); }
}

fn render_completion(e: Editor&, f: tui::Frame&) {
    var docs: u8[>..] = [];
    let documented = svc::completion_documentation(e.completion_selected, docs);
    let columns = tui::completion_columns();
    if svc::menu.paged {
        let count = svc::menu_count();
        let first, end = tui::menu_page(f, count, e.completion_selected);
        var page: u8[>..] = [];
        var styles: i64[>..] = [];
        svc::completion_page(first, end, page, styles);
        tui::completion(f, page, e.completion_selected, docs, styles, columns, svc::menu.revision, first, count, documented);
    } else {
        tui::completion(f, e.completion_items, e.completion_selected, docs, svc::completion_styles(),
                        columns, svc::menu.revision, 0, -1, documented);
    }
    e.completion_height = max(1, f.list_area.height);
}

fn render(e: Editor&, f: tui::Frame&, cols: i64, rows: i64, out: u8[>..]&) {
    tui::terminal_options(e.config.view);
    tui::frame_layout(f, e.config.view.layout, e.config.layout_bytes);
    if e.redraw {
        tui::invalidate(f);
        e.redraw = false;
    }
    // Choosing or loading a theme ends the preview of another one.
    if tui::protocol.reread { e.prompt_theme.clear(); }
    let preview = e.prompt_theme.len > 0;
    tui::begin_frame(f, cols, rows, if preview { e.prompt_theme[..] } else { e.config.theme[..] }, preview);
    // Application::new aligns the focused view with the real terminal
    // dimensions before the first render reserves a bufferline row.
    if e.center_startup {
        e.center_startup = false;
        tui::resize(e.tree, tui::screen(cols, rows));
        center_jump(e);
        e.tree.nodes[e.tree.focus].vp.refresh = tui::ViewRefresh.Preserve;
    }
    let previewing = e.completion && e.completion_selected >= 0 && e.config.preview_completion;
    let viewport = tui::bufferline(f, e.docs, e.doc, e.config.view.bufferline, previewing);
    tui::resize(e.tree, viewport);
    svc::begin_views();
    // Panes without any height share a row, and the last one drawn wins.
    for id in 1..e.tree.nodes.len { if tui::is_view(e.tree, id) { render_pane(e, f, id); } }
    let anchor = f.cursor;
    svc::end_views();
    render_info(e, f);
    if prompting(e) { render_prompt(e, f); } else { render_message(e, f); }
    let under = !e.popup_over && picking(e);
    if e.popup.len > 0 && under { render_popup(e, f, anchor); }
    render_questions(e, f, 0);
    if e.service_dialog {
        render_menu(e, f, anchor);
    } else if picking(e) {
        render_picker(e, f, beneath.items.len > 0);
    } else if prompting(e) && lower_layer(e) {
        let prompt = f.cursor;
        render_picker(e, f, true);
        f.cursor = prompt;
        raise_layer(e);
    } else if e.completion { render_completion(e, f); }
    render_questions(e, f, 1);
    if e.popup.len > 0 && !under && (!e.completion || e.popup_kind == tui::PopupKind.Signature) {
        render_popup(e, f, anchor);
    }
    render_questions(e, f, 2);
    if e.ask_trust { tui::workspace_trust(f, e.trust_selection); }
    tui::end_frame(f, out);
}
