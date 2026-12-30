// The debugger field is one DebugAdapterConfig, replaced as a unit by
// language file merging. Parameter values inside template args are JSON.
namespace langconfig;

import loader.toml_tree;
import loader.toml_value;
import loader.language_services;

fn valid_completions(t: const toml::Tree&, id: i64) -> bool {
    if id < 0 { return true; }
    if !toml::is_array(t,id) { return false; }
    var i = toml::first(t,id);
    while i >= 0 {
        if !toml::is_string(t,i) {
            if !toml::record(t,i,3) || (toml::is_array(t,i) && t.entries[i].count != 3) { return false; }
            for key,position in ["name","completion","default"] {
                let field = toml::field(t,i,key,position);
                if field >= 0 && !toml::is_string(t,field) { return false; }
            }
        }
        i = t.entries[i].next;
    }
    true
}

fn valid_debugger(t: const toml::Tree&, id: i64) -> bool {
    if !toml::record(t,id,7) || !toml::is_string(t,toml::field(t,id,"name",0)) ||
       !toml::is_string(t,toml::field(t,id,"transport",1)) { return false; }
    let command = toml::field(t,id,"command",2);
    let args = toml::field(t,id,"args",3);
    let port = toml::field(t,id,"port-arg",4);
    let templates = toml::field(t,id,"templates",5);
    let quirks = toml::field(t,id,"quirks",6);
    if command >= 0 && !toml::is_string(t,command) { return false; }
    if args >= 0 && !string_array(t,args) { return false; }
    if port >= 0 && !toml::is_string(t,port) { return false; }
    if quirks >= 0 {
        if !toml::record(t,quirks,1) { return false; }
        let paths = toml::field(t,quirks,"absolute_paths",0);
        if paths >= 0 && toml::flag(t,paths) < 0 { return false; }
    }
    if !toml::is_array(t,templates) { return false; }
    var i = toml::first(t,templates);
    while i >= 0 {
        if !toml::record(t,i,4) || !toml::is_string(t,toml::field(t,i,"name",0)) ||
           !toml::is_string(t,toml::field(t,i,"request",1)) ||
           !valid_completions(t,toml::field(t,i,"completion",2)) ||
           !toml::is_table(t,toml::field(t,i,"args",3)) { return false; }
        i = t.entries[i].next;
    }
    true
}
