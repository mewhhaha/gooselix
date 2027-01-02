// helix-term/src/commands/typed.rs -- Tree-sitter inspection commands.
namespace editor;
import std;
import core.syntax;
import core.syntax.highlight_events;
import core.syntax.inspect;
import core.syntax.tree_sitter;
import core.line_ending;
import core.selection;
import view.editor;
import view.theme;
import term.commands.typed;
import term.commands.options;
import tui.backend.protocol;

fn highlight_names(e: const Editor&, language: const u8[:], pos: i64, revision: i64,
                   out: u8[>..]&) -> bool {
    let node .= e.tree.nodes[e.tree.focus];
    let row = node.vp.top;
    let height = if node.vp.height > 0 { node.vp.height } else { max(1, node.area.height-1) };
    let first = hx::line_pos(active_text(e), row, revision);
    let past = hx::line_pos(active_text(e), row+height, revision);
    var query = ts::HighlightQuery {};
    if !ts::highlight_query(query, language, active_text(e), first, past, revision) { return false; }
    var theme = tui::Theme {};
    if !tui::load_theme(theme, tui::active_theme(e.config.theme)) {
        let _ = tui::load_theme(theme, "default");
    }
    for &m in query.marks { query.scopes.push(tui::scope_index(theme, m.name)); }
    ts::highlights_at(query, pos);
    for id in query.active {
        if out.len > 0 { out.append(", "); }
        out.append(theme.entries[query.scopes[id]].name);
    }
    true
}

fn inspect_syntax(e: Editor&, what: keys::Inspection) {
    let pos = cursor(e);
    let r = e.ranges[e.primary];
    let language = syntax::language_name(e.docs[e.doc].language);
    let revision = e.docs[e.doc].revision;
    var out: u8[>..] = [];
    match what {
        Layers => {
            if !hx::syntax_languages(language, active_text(e), pos, revision, out) {
                command_error(e, "tree-sitter-layers", "Syntax information is not available");
                return;
            }
        },
        HighlightName => {
            if !highlight_names(e, language, pos, revision, out) { return; }
            // The popup opens without text if nothing is highlighted here.
            if out.len == 0 { out.push('\n'); }
        },
        Subtree => {
            out.append("```tsq\n");
            if !hx::syntax_subtree(language, active_text(e), hx::lo(r), hx::hi(r), revision, out) { return; }
            out.append("\n```");
        },
        Scopes => {
            out.append("```json\n");
            hx::get_scopes(language, active_text(e), pos, revision, out);
            out.append("\n````");
        },
    }
    show_popup(e, tui::PopupKind.Hover, out);
}
