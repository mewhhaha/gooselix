// helix-loader/src/config.rs merges [[language]] tables by name. Keep the
// generated data read-only. Only values supplied by the user or a trusted
// project need storage, and offsets remain valid as the arena grows.
namespace syntax;

import std;
import core.chars;
import stdx.token_list;
import core.syntax.config;
import core.search.compiler;
import core.search.program;
import loader.glob;
import loader.language_config;
import loader.language_fields;
import loader.language_services;
import loader.language_debugger;
import loader.toml_tree;
import loader.toml_value;
import stdx.string_list;

struct Field { start: i64 = -1, end: i64 = 0 }
struct Profile {
    name: Field = Field {},
    scope: Field = Field {},
    extensions: Field = Field {},
    globs: Field = Field {},
    shebangs: Field = Field {},
    unit: Field = Field {},
    comment_tokens: Field = Field {},
    block_tokens: Field = Field {},
    formatter: Field = Field {},
    arguments: Field = Field {},
    pairs: Field = Field {},
    grammar: Field = Field {},
    injection: Field = Field {},
    tab_width: i64 = -1,
    text_width: i64 = -1,
    auto_format: i64 = -1,
    has_servers: i64 = -1,
    has_debugger: bool = false,
    rainbow_brackets: i64 = -1,
    soft_wrap: i64 = -1,
    wrap_at_text_width: i64 = -1,
    max_wrap: i64 = -1,
    max_indent_retain: i64 = -1,
    wrap_indicator: Field = Field {},
    rulers: Field = Field {},
}

root struct Profiles {
    bytes: u8[>..] = [],
    rows: Profile[>..] = [],
    indices: i64[>..] = [],
    order: i64[>..] = [],
}

var profiles = Profiles {};
var generation = 0;

fn language_count() -> i64 { return max(LANGUAGES.len,profiles.indices.len); }

// Document IDs stay stable when a profile is moved to the end of the
// merged languages.toml array. Lookups that resolve ties use array order.
fn configured_id(n: i64) -> i64 {
    return if profiles.order.len == 0 { n } else { profiles.order[n] };
}

fn property(f: Field, fallback: const u8[:]) -> const u8[:] {
    if f.start < 0 { return fallback; }
    return profiles.bytes[f.start..f.end];
}

fn language(id: i64) -> Language {
    var lang = Language {
        name:"",scope:"",extensions:"",globs:"",shebangs:"",tab_width:4,unit:"\t",
        comment:"",comment_tokens:"",has_comments:false,block_start:"",block_end:"",block_tokens:"",
        has_blocks:false,text_width:-1,
        formatter:"",arguments:"",auto_format:false,pairs:"inherit",grammar:"",injection_regex:"",
        soft_wrap:-1,wrap_at_text_width:-1,max_wrap:-1,max_indent_retain:-1,wrap_indicator:"\0",rulers:"",rainbow_brackets:-1,
    };
    if id < 0 { return lang; }
    if id < LANGUAGES.len { lang = LANGUAGES[id]; }
    if id >= profiles.indices.len || profiles.indices[id] < 0 { return lang; }
    let row .= profiles.rows[profiles.indices[id]];
    lang.name = property(row.name,lang.name);
    lang.scope = property(row.scope,lang.scope);
    lang.extensions = property(row.extensions,lang.extensions);
    lang.globs = property(row.globs,lang.globs);
    lang.shebangs = property(row.shebangs,lang.shebangs);
    lang.unit = property(row.unit,lang.unit);
    lang.has_comments = lang.has_comments || row.comment_tokens.start >= 0;
    lang.has_blocks = lang.has_blocks || row.block_tokens.start >= 0;
    lang.comment_tokens = property(row.comment_tokens,lang.comment_tokens);
    lang.block_tokens = property(row.block_tokens,lang.block_tokens);
    var at = 0;
    lang.comment = token_list::next(lang.comment_tokens,at);
    at = 0;
    lang.block_start = token_list::next(lang.block_tokens,at);
    lang.block_end = token_list::next(lang.block_tokens,at);
    lang.formatter = property(row.formatter,lang.formatter);
    lang.arguments = property(row.arguments,lang.arguments);
    lang.pairs = property(row.pairs,lang.pairs);
    lang.grammar = property(row.grammar,if lang.grammar.len == 0 { lang.name } else { lang.grammar });
    lang.injection_regex = property(row.injection,lang.injection_regex);
    if row.tab_width >= 0 { lang.tab_width = row.tab_width; }
    if row.text_width >= 0 { lang.text_width = row.text_width; }
    if row.auto_format >= 0 { lang.auto_format = row.auto_format == 1; }
    if row.rainbow_brackets >= 0 { lang.rainbow_brackets = row.rainbow_brackets; }
    if row.wrap_indicator.start >= 0 {
        lang.soft_wrap = row.soft_wrap;
        lang.wrap_at_text_width = row.wrap_at_text_width;
        lang.max_wrap = row.max_wrap;
        lang.max_indent_retain = row.max_indent_retain;
        lang.wrap_indicator = property(row.wrap_indicator,lang.wrap_indicator);
    }
    lang.rulers = property(row.rulers,lang.rulers);
    return lang;
}

// A view can outlive a language reload, so re-check the presence byte.
fn ruler_columns(id: i64) -> const u8[:] {
    let list = language(id).rulers;
    if list.len > 0 { list[1..] } else { "" }
}

// Preserve the distinction between an explicit empty provider list
// and one inherited from the built-in language configuration.
fn configured_services(id: i64) -> i64,bool {
    if id < 0 || id >= profiles.indices.len || profiles.indices[id] < 0 { return -1,false; }
    let row .= profiles.rows[profiles.indices[id]];
    return row.has_servers,row.has_debugger;
}

fn install_profiles(p: const Profiles&) {
    profiles.bytes.clear();
    profiles.rows.clear();
    profiles.indices.clear();
    profiles.order.clear();
    profiles.bytes.append(p.bytes);
    profiles.rows.append(p.rows);
    profiles.indices.append(p.indices);
    profiles.order.append(p.order);
    generation += 1;
}

fn store_field(data: u8[>..]&, value: const u8[:]) -> Field {
    let at = data.len;
    data.append(value);
    return Field { start:at,end:data.len };
}

fn read_field(data: u8[>..]&, field: Field&, t: const toml::Tree&, id: i64) -> bool {
    if !toml::is_string(t,id) { return false; }
    field = store_field(data,toml::text(t,id));
    true
}

fn read_list(data: u8[>..]&, field: Field&, t: const toml::Tree&, id: i64) -> bool {
    if !toml::is_array(t,id) { return false; }
    let at = data.len;
    var i = toml::first(t,id);
    while i >= 0 {
        if !toml::is_string(t,i) { return false; }
        token_list::add(data,toml::text(t,i));
        i = t.entries[i].next;
    }
    field = Field { start:at,end:data.len };
    true
}

fn read_file_types(row: Profile&, data: u8[>..]&, t: const toml::Tree&, id: i64) -> bool {
    if !toml::is_array(t,id) { return false; }
    var globs: u8[>..] = [];
    var extensions: u8[>..] = [];
    var i = toml::first(t,id);
    while i >= 0 {
        if toml::is_table(t,i) {
            let item = toml::member(t,i,"glob");
            if t.entries[i].count != 1 || !toml::is_string(t,item) { return false; }
            let pattern = toml::text(t,item);
            var full: u8[>..] = [];
            if !starts_with(pattern,"/") && !starts_with(pattern,"*/") { full.append("*/"); }
            full.append(pattern);
            var set = glob::Set {};
            let _,ok = glob::compile_set(set,full,glob::Mode.Language);
            if !ok { return false; }
            token_list::add(globs,pattern);
        } else {
            if !toml::is_string(t,i) { return false; }
            token_list::add(extensions,toml::text(t,i));
        }
        i = t.entries[i].next;
    }
    row.extensions = store_field(data,extensions);
    row.globs = store_field(data,globs);
    true
}

fn read_comments(row: Profile&, data: u8[>..]&, t: const toml::Tree&, id: i64) -> bool {
    if toml::is_array(t,id) { return read_list(data,row.comment_tokens,t,id); }
    if !toml::is_string(t,id) { return false; }
    let at = data.len;
    token_list::add(data,toml::text(t,id));
    row.comment_tokens = Field { start:at,end:data.len };
    true
}

fn block_pair(t: const toml::Tree&, id: i64, out: u8[>..]&) -> bool {
    if !toml::record(t,id,2) { return false; }
    let left = toml::field(t,id,"start",0);
    let right = toml::field(t,id,"end",1);
    if !toml::is_string(t,left) || !toml::is_string(t,right) { return false; }
    token_list::add(out,toml::text(t,left));
    token_list::add(out,toml::text(t,right));
    true
}

fn read_blocks(row: Profile&, data: u8[>..]&, t: const toml::Tree&, id: i64) -> bool {
    let at = data.len;
    var i = toml::first(t,id);
    if !toml::is_array(t,id) || toml::is_string(t,i) {
        if !block_pair(t,id,data) { return false; }
    } else {
        while i >= 0 {
            if !block_pair(t,i,data) { return false; }
            i = t.entries[i].next;
        }
    }
    row.block_tokens = Field { start:at,end:data.len };
    true
}

fn read_pairs(row: Profile&, data: u8[>..]&, t: const toml::Tree&, id: i64) -> bool {
    let at = data.len;
    if toml::flag(t,id) == 1 { data.append("default"); }
    else if toml::is_table(t,id) {
        var i = toml::first(t,id);
        while i >= 0 {
            let left = toml::name(t,i);
            let right = toml::text(t,i);
            if left.len == 0 || right.len == 0 ||
               hx::next_char(left,0) != left.len || hx::next_char(right,0) != right.len { return false; }
            data.append(left);
            data.append(right);
            i = t.entries[i].next;
        }
    } else if toml::flag(t,id) == 0 { data.append("inherit"); }
    else { return false; }
    row.pairs = Field { start:at,end:data.len };
    true
}

fn read_wrap(row: Profile&, data: u8[>..]&, t: const toml::Tree&, id: i64) -> bool {
    if !toml::record(t,id,5,langconfig::WRAP_FIELDS) { return false; }
    let enable = toml::field(t,id,"enable",0);
    let limit = toml::field(t,id,"max-wrap",1);
    let retain = toml::field(t,id,"max-indent-retain",2);
    let indicator = toml::field(t,id,"wrap-indicator",3);
    let at_text = toml::field(t,id,"wrap-at-text-width",4);
    row.soft_wrap = toml::flag(t,enable);
    row.max_wrap = toml::unsigned(t,limit,65535);
    row.max_indent_retain = toml::unsigned(t,retain,65535);
    row.wrap_at_text_width = toml::flag(t,at_text);
    if indicator < 0 { row.wrap_indicator = store_field(data,"\0"); }
    else if !read_field(data,row.wrap_indicator,t,indicator) { return false; }
    (enable < 0 || row.soft_wrap >= 0) && (limit < 0 || row.max_wrap >= 0) &&
    (retain < 0 || row.max_indent_retain >= 0) && (at_text < 0 || row.wrap_at_text_width >= 0)
}

// Unlike interactive searches, injection-regex uses Regex::new.
// A line anchor matches inside the label only with an explicit (?m).
fn compile_injection(p: hxre::Program&, pattern: const u8[:], err: u8[>..]&) -> bool {
    return hxre::compile(p,pattern,false,false,err,false,false);
}

fn read_property(row: Profile&, data: u8[>..]&, t: const toml::Tree&, id: i64, builtin: i64) -> bool {
    let key = toml::name(t,id);
    if key == "scope" { return read_field(data,row.scope,t,id); }
    if key == "grammar" { return read_field(data,row.grammar,t,id); }
    if key == "injection-regex" {
        if !read_field(data,row.injection,t,id) { return false; }
        let pattern = toml::text(t,id);
        if builtin >= 0 && LANGUAGES[builtin].injection_regex == pattern { return true; }
        var regex = hxre::Program {};
        var error: u8[>..] = [];
        return compile_injection(regex,pattern,error);
    }
    if key == "file-types" { return read_file_types(row,data,t,id); }
    if key == "shebangs" { return read_list(data,row.shebangs,t,id); }
    if key == "comment-token" || key == "comment-tokens" {
        if row.comment_tokens.start >= 0 { return false; }
        if builtin >= 0 {
            let alias = langconfig::COMMENT_KEYS[builtin];
            if (alias == 's' && key == "comment-tokens") || (alias == 'p' && key == "comment-token") { return false; }
        }
        return read_comments(row,data,t,id);
    }
    if key == "block-comment-tokens" { return read_blocks(row,data,t,id); }
    if key == "auto-pairs" { return read_pairs(row,data,t,id); }
    if key == "soft-wrap" { return read_wrap(row,data,t,id); }
    if key == "rulers" {
        if !toml::is_array(t,id) { return false; }
        // One presence byte distinguishes [] from an inherited setting.
        // Store u16 columns once in the same byte order as the frame.
        let at = data.len;
        data.push(0);
        var i = toml::first(t,id);
        while i >= 0 {
            let width = toml::unsigned(t,i,65535);
            if width < 0 { return false; }
            data.push((width & 255) as u8);
            data.push((width >> 8) as u8);
            i = t.entries[i].next;
        }
        row.rulers = Field { start:at,end:data.len };
        return true;
    }
    if key == "rainbow-brackets" { row.rainbow_brackets = toml::flag(t,id); return row.rainbow_brackets >= 0; }
    if key == "auto-format" { row.auto_format = toml::flag(t,id); return row.auto_format >= 0; }
    if key == "text-width" { row.text_width = toml::unsigned(t,id); return row.text_width >= 0; }
    if key == "indent" {
        if !toml::record(t,id,2) { return false; }
        row.tab_width = toml::unsigned(t,toml::field(t,id,"tab-width",0),16);
        return row.tab_width > 0 && read_field(data,row.unit,t,toml::field(t,id,"unit",1));
    }
    if key == "formatter" {
        if !toml::record(t,id,2) || !read_field(data,row.formatter,t,toml::field(t,id,"command",0)) { return false; }
        let args = toml::field(t,id,"args",1);
        let at = data.len;
        if args >= 0 && !string_list::read(t,args,data) { return false; }
        row.arguments = Field { start:at,end:data.len };
        return true;
    }
    if key == "debugger" {
        row.has_debugger = true;
        return langconfig::valid_debugger(t,id);
    }
    if key == "language-servers" { row.has_servers = if toml::first(t,id) < 0 { 0 } else { 1 }; }
    langconfig::valid_service_option(t,id)
}

fn profile_index(p: Profiles&, name: const u8[:]) -> i64 {
    if p.indices.len == 0 {
        p.indices.resize(LANGUAGES.len,-1);
        for id in LANGUAGES.len { p.order.push(id); }
    }
    // Helix removes the old definition and appends the merged one.
    // Keep document IDs stable while recording that lookup order.
    for id,n in p.order {
        let i = p.indices[id];
        let matches = if i < 0 { LANGUAGES[id].name == name }
                      else { p.bytes[p.rows[i].name.start..p.rows[i].name.end] == name };
        if !matches { continue; }
        for j in n+1..p.order.len { p.order[j-1] = p.order[j]; }
        p.order[p.order.len-1] = id;
        if i >= 0 { return i; }
        p.indices[id] = p.rows.len;
        let key = store_field(p.bytes,name);
        p.rows.push(Profile { name:key, .. });
        return p.rows.len-1;
    }
    p.order.push(p.indices.len);
    p.indices.push(p.rows.len);
    let key = store_field(p.bytes,name);
    p.rows.push(Profile { name:key, .. });
    p.rows.len-1
}

fn load_table(p: Profiles&, t: const toml::Tree&, table: i64, err: u8[>..]&) -> bool {
    let name_id = toml::member(t,table,"name");
    if !toml::is_table(t,table) || !toml::is_string(t,name_id) {
        err.append("Missing language name");
        return false;
    }
    let name = toml::text(t,name_id);
    let id = profile_index(p,name);
    let index = p.order[p.order.len-1];
    let builtin = if index < LANGUAGES.len { index } else { -1 };
    let row .= p.rows[id];
    var i = toml::first(t,table);
    while i >= 0 {
        if i != name_id && !read_property(row,p.bytes,t,i,builtin) {
            let key = toml::name(t,i);
            let path = if key == "indent" {
                if row.tab_width <= 0 { "indent.tab-width" } else { "indent.unit" }
            } else { key };
            format(err,"Invalid ",path," for ",name);
            return false;
        }
        i = t.entries[i].next;
    }
    // A built-in definition can supply required fields. A new language
    // must supply them itself, even if its file type list is empty.
    if builtin < 0 && (row.scope.start < 0 || row.extensions.start < 0) {
        format(err,"Missing ",if row.scope.start < 0 { "scope" } else { "file-types" }," for ",name);
        return false;
    }
    true
}

fn load_profiles(p: Profiles&, t: const toml::Tree&, err: u8[>..]&) -> bool {
    if !langconfig::validate_servers(t,err) { return false; }
    let list = toml::member(t,0,"language");
    if list < 0 { return true; }
    if !toml::is_array(t,list) { err.append("Expected an array of language tables"); return false; }
    var i = toml::first(t,list);
    while i >= 0 {
        if !load_table(p,t,i,err) { return false; }
        i = t.entries[i].next;
    }
    true
}

fn load_profiles(p: Profiles&, source: const u8[:], err: u8[>..]&) -> bool {
    var t = toml::Tree {};
    langconfig::add(t,source,err) && load_profiles(p,t,err)
}
