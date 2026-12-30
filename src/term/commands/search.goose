// helix-term/src/commands.rs -- search, select, split and filter.
namespace editor;
import std;
import core.search;
import core.selection;
import view.document;
import view.editor;
import view.register;
import term.commands.typed;

// Prompt history is pushed before validating the pattern. Only a
// successful search changes which register n and N use by default.
fn push_pattern(e: Editor&, name: i64, pattern: const u8[:]) -> bool {
    if reg::prepend(e.registers,name,pattern) { return true; }
    var msg: u8[>..] = [];
    if name == '+' || name == '*' { msg.append("No working clipboard provider"); }
    else {
        msg.append("Register ");
        push_utf8(msg,name);
        msg.append(" does not support pushing");
    }
    fail(e,msg);
    return false;
}

fn set_pattern(e: Editor&, name: i64, pattern: const u8[:]) {
    if !push_pattern(e,name,pattern) { return; }
    e.registers.last_search = name;
    var msg: u8[>..] = [];
    msg.append("register '");
    push_utf8(msg,name);
    format(msg,"' set to '",pattern,"'");
    message(e,msg);
}

fn is_regex_prompt(kind: const u8[:]) -> bool {
    return kind == "search" || kind == "rsearch" || kind == "select_regex" ||
        kind == "split_selection" || kind == "keep_selections" || kind == "remove_selections";
}

fn restore_prompt_ranges(e: Editor&) {
    if e.prompt_ranges.len == 0 { return; }
    e.ranges.clear();
    e.ranges.append(e.prompt_ranges);
    e.primary = e.prompt_primary;
}

fn restore_prompt_view(e: Editor&) {
    let vp .= e.tree.nodes[e.tree.focus].vp;
    vp.top = e.prompt_top;
    vp.left = e.prompt_left;
    vp.wrap_offset = e.prompt_wrap;
    e.follow = false;
}

// A prompt update always begins at the saved selection. Validate the
// expression before recording a jump so invalid input never adds one.
fn query_regex(e: Editor&, kind: const u8[:], pattern: const u8[:], commit: bool) {
    if pattern.len == 0 { return; }
    var err: u8[>..] = [];
    let doc .= e.docs[e.doc];
    if !hx::prepare_query(e.text,pattern,e.config.smart_case,err,eol(doc),doc.revision) {
        restore_prompt_ranges(e);
        restore_prompt_view(e);
        if commit && !e.headless { show_popup(e,"Invalid regex",err); }
        return;
    }
    let searching = kind == "search" || kind == "rsearch";
    if searching || commit { restore_prompt_ranges(e); }
    e.follow = true;
    if commit { push_jump(e); }
    if searching {
        // Count applies to n and N. The interactive prompt moves once.
        if commit { e.registers.last_search = selected_register(e,'/'); }
        let _ = hx::search_prepared(e.text,e.ranges,e.primary,if kind == "search" { 1 } else { -1 },
                                    e.mode == Mode.Select,e.config.wrap_search);
        return;
    }
    let action = if kind == "select_regex" { hx::RegexAction.Select }
                 else if kind == "split_selection" { hx::RegexAction.Split }
                 else if kind == "remove_selections" { hx::RegexAction.Remove }
                 else { hx::RegexAction.Keep };
    e.primary = e.prompt_primary;
    if !hx::regex_prepared(e.text,e.prompt_ranges,e.ranges,e.primary,action) && commit {
        fail(e,if kind == "select_regex" { "nothing selected" } else { "no selections remaining" });
    }
}

fn search_command(e: Editor&, cmd: const u8[:]) -> bool {
    if cmd == "search_selection" || cmd == "search_selection_detect_word_boundaries" {
        var pattern: u8[>..] = [];
        hx::search_selection_pattern(e.text,e.ranges,ends_with(cmd,"boundaries"),pattern);
        set_pattern(e,selected_register(e,'/'),pattern);
        return true;
    }
    if cmd != "search_next" && cmd != "search_prev" && cmd != "extend_search_next" &&
        cmd != "extend_search_prev" && cmd != "make_search_word_bounded" { return false; }
    let name = selected_register(e,e.registers.last_search);
    var values = reg::Values {};
    read_register(e,name,values,1);
    if values.items.len == 0 { return true; }
    let query = reg::get(values,0);
    if cmd == "make_search_word_bounded" {
        var pattern: u8[>..] = [];
        if !starts_with(query,"\\b") { pattern.append("\\b"); }
        pattern.append(query);
        if !ends_with(query,"\\b") { pattern.append("\\b"); }
        if pattern != query { set_pattern(e,name,pattern); }
    } else {
        var err: u8[>..] = [];
        let delta = if ends_with(cmd,"next") { count(e) } else { -count(e) };
        let _ = hx::search(e.text,e.ranges,e.primary,query,delta,starts_with(cmd,"extend"),
                       e.config.wrap_search,e.config.smart_case,err,eol(e.docs[e.doc]),e.docs[e.doc].revision);
        if err.len > 0 {
            var msg: u8[>..] = [];
            format(msg,"Invalid regex: ",query);
            fail(e,msg);
        } else if hx::search_exhausted { fail(e,"No more matches"); }
        else if hx::search_wrapped { message(e,"Wrapped around document"); }
        normalize(e);
    }
    return true;
}
