// helix-term/src/commands.rs -- search, select, split and filter.
namespace editor;
import std;
import core.search;
import core.selection;
import view.document;
import view.editor;
import view.register;

fn save_pattern(e: Editor&, pattern: const u8[:]) {
    let name = selected_register(e,'/');
    if reg::prepend(e.registers,name,pattern) { e.registers.last_search = name; }
    else { fail(e,"Register does not support writing"); }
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

fn query_regex(e: Editor&, kind: const u8[:], pattern: const u8[:], commit: bool) {
    var err: u8[>..] = [];
    let smart = e.config.smart_case;
    let searching = kind == "search" || kind == "rsearch";
    if pattern.len == 0 { return; }
    if commit && searching { push_jump(e); }
    var matched = false;
    if searching {
        matched = hx::search(e.text,e.ranges,e.primary,pattern,
                       if kind == "search" { count(e) } else { -count(e) },
                       e.mode == Mode.Select,e.config.wrap_search,smart,err,eol(e.docs[e.doc]),e.docs[e.doc].revision);
    } else if kind == "select_regex" {
        matched = hx::select_on_matches(e.text,e.ranges,e.primary,pattern,smart,err,eol(e.docs[e.doc]));
    } else if kind == "split_selection" {
        matched = hx::split_on_matches(e.text,e.ranges,e.primary,pattern,smart,err,eol(e.docs[e.doc]));
    } else {
        matched = hx::keep_or_remove_matches(e.text,e.ranges,e.primary,pattern,
                                            kind == "remove_selections",smart,err,eol(e.docs[e.doc]));
    }
    if commit {
        if err.len == 0 { save_pattern(e,pattern); }
        if !matched {
            if err.len > 0 { fail(e,err); }
            else { message(e,"No matches found"); }
        }
        if !searching && e.mode == Mode.Select { e.mode = Mode.Normal; }
    }
    normalize(e);
}

fn search_command(e: Editor&, cmd: const u8[:]) -> bool {
    if cmd == "search_selection" || cmd == "search_selection_detect_word_boundaries" {
        var pattern: u8[>..] = [];
        hx::search_selection_pattern(e.text,e.ranges,ends_with(cmd,"boundaries"),pattern);
        save_pattern(e,pattern);
        if !e.error {
            var msg: u8[>..] = [];
            msg.append("register '");
            push_utf8(msg,selected_register(e,'/'));
            format(msg,"' set to '",pattern,"'");
            message(e,msg);
        }
        return true;
    }
    if cmd != "search_next" && cmd != "search_prev" && cmd != "extend_search_next" &&
        cmd != "extend_search_prev" && cmd != "make_search_word_bounded" { return false; }
    let name = selected_register(e,e.registers.last_search);
    var values = reg::Values {};
    read_register(e,name,values);
    if values.items.len == 0 { return true; }
    let query = reg::get(values,0);
    if cmd == "make_search_word_bounded" {
        var pattern: u8[>..] = [];
        if !starts_with(query,"\\b") { pattern.append("\\b"); }
        pattern.append(query);
        if !ends_with(query,"\\b") { pattern.append("\\b"); }
        let _ = reg::prepend(e.registers,name,pattern);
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
