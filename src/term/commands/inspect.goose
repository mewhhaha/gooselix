// helix-term/src/commands/typed.rs -- Tree-sitter inspection commands.
namespace editor;
import std;
import core.syntax;
import core.syntax.highlighter;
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
                   out: u8[>..]&) {
    let node .= e.tree.nodes[e.tree.focus];
    let row = node.vp.top;
    let height = if node.vp.height > 0 { node.vp.height } else { max(1,node.area.height-1) };
    let first = hx::line_pos(active_text(e),row,revision);
    let past = hx::line_pos(active_text(e),row+height,revision);
    var marks: ts::Mark[>..] = [];
    if !ts::highlights(language,active_text(e),first,past,revision,0,marks) { return; }
    var theme = tui::Theme {};
    if !tui::load_theme(theme,tui::active_theme(e.config.theme)) {
        let _ = tui::load_theme(theme,"default");
    }
    for &m in marks {
        if m.start <= pos && pos < m.end {
            let idx = tui::scope_index(theme,m.name);
            if idx >= 0 {
                if out.len > 0 { out.append(", "); }
                out.append(theme.entries[idx].name);
            }
        }
    }
}

fn inspect_syntax(e: Editor&, command: const u8[:]) {
    let pos = cursor(e);
    let r = e.ranges[e.primary];
    let language = syntax::language_name(e.docs[e.doc].language);
    let revision = e.docs[e.doc].revision;
    var out: u8[>..] = [];
    if command == "tree-sitter-layers" {
        if !hx::syntax_languages(language,active_text(e),pos,revision,out) {
            command_error(e,command,"Syntax information is not available");
            return;
        }
    } else if command == "tree-sitter-highlight-name" {
        highlight_names(e,language,pos,revision,out);
    } else if command == "tree-sitter-subtree" {
        out.append("```tsq\n");
        if !hx::syntax_subtree(language,active_text(e),hx::lo(r),hx::hi(r),revision,out) { return; }
        out.append("\n```");
    } else if command == "tree-sitter-scopes" {
        out.append("```json\n");
        hx::get_scopes(language,active_text(e),pos,revision,out);
        out.append("\n````");
    }
    if out.len > 0 { show_popup(e,"Hover",out); }
}
