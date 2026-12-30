// helix-loader/src/config.rs merges [[language]] tables by name. Keep the
// generated data read-only. Only values supplied by the user or a trusted
// project need storage, and offsets remain valid as the arena grows.
namespace syntax;

import std;
import core.chars;
import core.syntax.config;
import loader.toml;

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

fn property(f: Field, fallback: const u8[:]) -> const u8[:] {
    if f.start < 0 { return fallback; }
    return profiles.bytes[f.start..f.end];
}

fn language(id: i64) -> Language {
    var lang = Language {
        name:"",scope:"",extensions:"",globs:"",shebangs:"",tab_width:4,unit:"\t",
        comment:"",comment_tokens:"",block_start:"",block_end:"",block_tokens:"",text_width:0,
        formatter:"",arguments:"",auto_format:false,pairs:"default",grammar:"",injection_regex:"",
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
    lang.comment_tokens = property(row.comment_tokens,lang.comment_tokens);
    lang.block_tokens = property(row.block_tokens,lang.block_tokens);
    let line,_,_ = split_once(lang.comment_tokens,'\n');
    let left,rest,_ = split_once(lang.block_tokens,'\n');
    let right,_,_ = split_once(rest,'\n');
    lang.comment = line;
    lang.block_start = left;
    lang.block_end = right;
    lang.formatter = property(row.formatter,lang.formatter);
    lang.arguments = property(row.arguments,lang.arguments);
    lang.pairs = property(row.pairs,lang.pairs);
    lang.grammar = property(row.grammar,if lang.grammar.len == 0 { lang.name } else { lang.grammar });
    lang.injection_regex = property(row.injection,lang.injection_regex);
    if row.tab_width >= 0 { lang.tab_width = row.tab_width; }
    if row.text_width >= 0 { lang.text_width = row.text_width; }
    if row.auto_format >= 0 { lang.auto_format = row.auto_format == 1; }
    if row.rainbow_brackets >= 0 { lang.rainbow_brackets = row.rainbow_brackets; }
    if row.soft_wrap >= 0 { lang.soft_wrap = row.soft_wrap; }
    if row.wrap_at_text_width >= 0 { lang.wrap_at_text_width = row.wrap_at_text_width; }
    if row.max_wrap >= 0 { lang.max_wrap = row.max_wrap; }
    if row.max_indent_retain >= 0 { lang.max_indent_retain = row.max_indent_retain; }
    lang.wrap_indicator = property(row.wrap_indicator,lang.wrap_indicator);
    lang.rulers = property(row.rulers,lang.rulers);
    return lang;
}

// A view can outlive a language reload, so re-check the presence byte.
fn ruler_columns(id: i64) -> const u8[:] {
    let list = language(id).rulers;
    if list.len > 0 { list[1..] } else { "" }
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

fn read_field(data: u8[>..]&, field: Field&, raw: const u8[:], sep: i64 = -1) -> bool {
    let at = data.len;
    if sep >= 0 {
        if !toml::array(raw,data,sep as u8) { return false; }
    } else if !toml::decode(raw,data) { return false; }
    field = Field { start:at,end:data.len };
    true
}

fn read_file_types(row: Profile&, data: u8[>..]&, raw: const u8[:]) -> bool {
    if !starts_with(raw,"[") { return false; }
    var globs: u8[>..] = [];
    var extensions: u8[>..] = [];
    for item in toml::elements(raw) {
        if starts_with(item,"{") {
            if globs.len > 0 { globs.push('\n'); }
            if !toml::decode(toml::field(item,"glob"),globs) { return false; }
        } else {
            if extensions.len > 0 { extensions.push('\n'); }
            if !toml::decode(item,extensions) { return false; }
        }
    }
    row.extensions = store_field(data,extensions);
    row.globs = store_field(data,globs);
    true
}

fn block_pair(raw: const u8[:], out: u8[>..]&) -> bool {
    for name in ["start","end"] {
        if out.len > 0 { out.push('\n'); }
        let at = out.len;
        if !toml::decode(toml::field(raw,name),out) || out.len == at { return false; }
    }
    true
}

fn read_blocks(row: Profile&, data: u8[>..]&, raw: const u8[:]) -> bool {
    var tokens: u8[>..] = [];
    if starts_with(raw,"[") {
        let items = toml::elements(raw);
        if items.len == 2 && !starts_with(items[0],"{") {
            // Serde also accepts a two-element tuple as BlockCommentToken.
            if !toml::array(raw,tokens,'\n') { return false; }
        } else {
            for item in items { if !block_pair(item,tokens) { return false; } }
        }
    } else if !block_pair(raw,tokens) { return false; }
    row.block_tokens = store_field(data,tokens);
    true
}

fn add_pair(data: u8[>..]&, left: const u8[:], raw: const u8[:]) -> bool {
    var right: u8[>..] = [];
    if !toml::decode(raw,right) || left.len == 0 || right.len == 0 ||
       hx::next_char(left,0) != left.len || hx::next_char(right,0) != right.len { return false; }
    data.append(left);
    data.append(right);
    true
}

fn read_pairs(row: Profile&, data: u8[>..]&, raw: const u8[:]) -> bool {
    var pairs: u8[>..] = [];
    if raw == "true" { pairs.append("default"); }
    else if starts_with(raw,"{") {
        for item in toml::elements(raw) {
            let at = toml::key_end(item,0,'=');
            var left: u8[>..] = [];
            if at < 0 || !toml::decode(item[..at],left) || !add_pair(pairs,left,item[at+1..]) { return false; }
        }
    } else if raw != "false" { return false; }
    row.pairs = store_field(data,pairs);
    true
}

fn read_option(row: Profile&, data: u8[>..]&, key: const u8[:], raw: const u8[:]) -> bool {
    if key == "indent" || key == "formatter" || key == "soft-wrap" {
        if !starts_with(raw,"{") { return false; }
        for item in toml::elements(raw) {
            let at = toml::key_end(item,0,'=');
            var nested: u8[>..] = [];
            format(nested,key,".");
            if at < 0 || !toml::decode(item[..at],nested) { return false; }
            if !read_property(row,data,nested,trim(item[at+1..])) { return false; }
        }
        return true;
    }
    read_property(row,data,key,raw)
}

fn read_property(row: Profile&, data: u8[>..]&, key: const u8[:], raw: const u8[:]) -> bool {
    if key == "scope" { return read_field(data,row.scope,raw); }
    if key == "grammar" { return read_field(data,row.grammar,raw); }
    if key == "injection-regex" { return read_field(data,row.injection,raw); }
    if key == "file-types" { return read_file_types(row,data,raw); }
    if key == "shebangs" { return read_field(data,row.shebangs,raw,'\n'); }
    if key == "comment-token" || key == "comment-tokens" {
        return read_field(data,row.comment_tokens,raw,if starts_with(raw,"[") { '\n' } else { -1 });
    }
    if key == "block-comment-tokens" { return read_blocks(row,data,raw); }
    if key == "auto-pairs" { return read_pairs(row,data,raw); }
    if key == "rulers" {
        if !starts_with(raw,"[") { return false; }
        // One presence byte distinguishes [] from an inherited setting.
        // Store u16 columns once in the same byte order as the frame.
        let at = data.len;
        data.push(0);
        for part in toml::elements(raw) {
            let width,ok = toml::integer(part);
            if !ok || width < 0 || width > 65535 { return false; }
            data.push((width & 255) as u8);
            data.push((width >> 8) as u8);
        }
        row.rulers = Field { start: at, end: data.len };
        return true;
    }
    if key == "rainbow-brackets" || key == "soft-wrap.enable" || key == "soft-wrap.wrap-at-text-width" {
        if raw != "true" && raw != "false" { return false; }
        let enabled = if raw == "true" { 1 } else { 0 };
        if key == "rainbow-brackets" { row.rainbow_brackets = enabled; }
        else if key == "soft-wrap.enable" { row.soft_wrap = enabled; }
        else { row.wrap_at_text_width = enabled; }
    }
    if key == "soft-wrap.max-wrap" || key == "soft-wrap.max-indent-retain" {
        let n,ok = toml::integer(raw);
        if !ok || n < 0 || n > 65535 { return false; }
        if key == "soft-wrap.max-wrap" { row.max_wrap = n; }
        else { row.max_indent_retain = n; }
    }
    if key == "soft-wrap.wrap-indicator" {
        return read_field(data,row.wrap_indicator,raw);
    }
    if key == "auto-format" {
        if raw != "true" && raw != "false" { return false; }
        row.auto_format = if raw == "true" { 1 } else { 0 };
    }
    if key == "indent.unit" {
        return read_field(data,row.unit,raw) && row.unit.end > row.unit.start && row.unit.end-row.unit.start <= 16;
    }
    if key == "indent.tab-width" || key == "text-width" {
        let width,ok = toml::integer(raw);
        if !ok || width <= 0 || width > 65535 { return false; }
        if key == "indent.tab-width" {
            if width > 16 { return false; }
            row.tab_width = width;
        } else { row.text_width = width; }
    }
    if key == "formatter.command" { return read_field(data,row.formatter,raw); }
    if key == "formatter.args" { return read_field(data,row.arguments,raw,0); }
    true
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

fn load_table(p: Profiles&, source: const u8[:], name: const u8[:], err: u8[>..]&) -> bool {
    if name.len == 0 { err.append("Missing language name"); return false; }
    let id = profile_index(p,name);
    let row .= p.rows[id];
    var r = toml::Reader {};
    var key: u8[>..] = [];
    while toml::next(source,r) {
        if r.header {
            if r.section == "language.auto-pairs" { row.pairs = store_field(p.bytes,""); }
            continue;
        }
        let raw = source[r.start..r.end];
        if r.section == "language.auto-pairs" {
            if !add_pair(p.bytes,r.key,raw) { err.append("Invalid language auto-pair"); return false; }
            row.pairs.end = p.bytes.len;
            continue;
        }
        key.clear();
        if starts_with(r.section,"language.") { format(key,r.section[9..],"."); }
        key.append(r.key);
        if !read_option(row,p.bytes,key,raw) {
            format(err,"Invalid ",key," for ",name);
            return false;
        }
    }
    return !r.error;
}

fn load_profiles(p: Profiles&, source: const u8[:], err: u8[>..]&) -> bool {
    // Defer reading each table until the name is known. TOML doesn't
    // require the name to precede file-types, comments or formatter.
    var r = toml::Reader {};
    var name: u8[>..] = [];
    var start = -1;
    while true {
        let pos = r.pos;
        let more = toml::next(source,r);
        if r.error { format(err,"Malformed languages.toml near byte ",r.pos); return false; }
        if !more || (r.header && !starts_with(r.section,"language.")) {
            if start >= 0 && !load_table(p,source[start..pos],name,err) { return false; }
            if !more { break; }
            start = if r.section == "language" { pos } else { -1 };
            name.clear();
        }
        if start >= 0 && r.section == "language" && r.key == "name" {
            name.clear();
            if !toml::decode(source[r.start..r.end],name) { err.append("Invalid language name"); return false; }
        }
    }
    true
}
