// helix-core/src/syntax/config.rs deserializes server definitions and
// feature filters at startup, even if a particular server never launches.
namespace langconfig;

import loader.language_fields;
import loader.toml_tree;
import loader.toml_value;
import loader.glob;
import lsp.registry;

fn string_array(t: const toml::Tree&, id: i64, patterns: bool = false) -> bool {
    if !toml::is_array(t,id) { return false; }
    var i = toml::first(t,id);
    while i >= 0 {
        if !toml::is_string(t,i) { return false; }
        if patterns {
            var set = glob::Set {};
            let _,ok = glob::compile_set(set,toml::text(t,i),glob::Mode.Language);
            if !ok { return false; }
        }
        i = t.entries[i].next;
    }
    true
}

fn valid_features(t: const toml::Tree&, id: i64) -> bool {
    if id < 0 { return true; }
    if !toml::is_array(t,id) { return false; }
    var i = toml::first(t,id);
    while i >= 0 {
        if !toml::known_field(SERVER_FEATURES,toml::text(t,i)) { return false; }
        i = t.entries[i].next;
    }
    true
}

fn valid_providers(t: const toml::Tree&, id: i64) -> bool {
    if !toml::is_array(t,id) { return false; }
    var i = toml::first(t,id);
    while i >= 0 {
        if !toml::is_string(t,i) {
            if !toml::is_table(t,i) || !toml::record(t,i,3,"name only-features except-features") ||
               !toml::is_string(t,toml::member(t,i,"name")) ||
               !valid_features(t,toml::member(t,i,"only-features")) ||
               !valid_features(t,toml::member(t,i,"except-features")) { return false; }
        }
        i = t.entries[i].next;
    }
    true
}

// Deserializing a TOML unit variant accepts both "hint" and {hint={}}.
fn severity(t: const toml::Tree&, id: i64) -> const u8[:] {
    if toml::is_table(t,id) && t.entries[id].count == 1 {
        let field = toml::first(t,id);
        if toml::record(t,field,0) && t.entries[field].count == 0 { return toml::name(t,field); }
    }
    toml::text(t,id)
}

fn valid_service_option(t: const toml::Tree&, id: i64) -> bool {
    let key = toml::name(t,id);
    if key == "language-id" { return toml::is_string(t,id); }
    if key == "path-completion" { return toml::flag(t,id) >= 0; }
    if key == "word-completion" {
        if !toml::record(t,id,2,COMPLETION_FIELDS) { return false; }
        let enable = toml::field(t,id,"enable",0);
        let trigger = toml::field(t,id,"trigger-length",1);
        return (enable < 0 || toml::flag(t,enable) >= 0) && (trigger < 0 || toml::unsigned(t,trigger,255) > 0);
    }
    if key == "language-servers" { return valid_providers(t,id); }
    if key == "diagnostic-severity" { return toml::known_field("hint info warning error",severity(t,id)); }
    if key == "roots" || key == "workspace-lsp-roots" || key == "code-actions-on-save" ||
       key == "persistent-diagnostic-sources" { return string_array(t,id,key == "roots"); }
    toml::known_field(LANGUAGE_FIELDS,key)
}

fn valid_server(t: const toml::Tree&, id: i64) -> bool {
    if !toml::record(t,id,6) { return false; }
    let command = toml::field(t,id,"command",0);
    if command >= 0 {
        if !toml::is_string(t,command) { return false; }
    } else if !toml::is_table(t,id) || lsp::server(toml::name(t,id)).program.len == 0 { return false; }
    let args = toml::field(t,id,"args",1);
    if args >= 0 && !string_array(t,args) { return false; }
    let env = toml::field(t,id,"environment",2);
    if env >= 0 {
        if !toml::is_table(t,env) { return false; }
        var i = toml::first(t,env);
        while i >= 0 {
            if !toml::is_string(t,i) { return false; }
            i = t.entries[i].next;
        }
    }
    // config (position 3) is an arbitrary value sent to the server.
    let timeout = toml::field(t,id,"timeout",4);
    if timeout >= 0 && toml::unsigned(t,timeout) < 0 { return false; }
    let roots = toml::field(t,id,"required-root-patterns",5);
    roots < 0 || string_array(t,roots,true)
}

fn validate_servers(t: const toml::Tree&, err: u8[>..]&) -> bool {
    let section = toml::member(t,0,"language-server");
    if section < 0 { return true; }
    if !toml::is_table(t,section) { err.append("Expected a language-server table"); return false; }
    var i = toml::first(t,section);
    while i >= 0 {
        if !valid_server(t,i) {
            format(err,"Invalid configuration for language-server.",toml::name(t,i));
            return false;
        }
        i = t.entries[i].next;
    }
    true
}
