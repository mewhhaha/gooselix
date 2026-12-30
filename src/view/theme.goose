// Port of helix-view/src/theme.rs. Resolve an inheritance chain first, merge
// the palettes, and only then resolve the styles. This lets a child change
// the color of a parent's scope without redefining the scope itself.
namespace tui;
import std;
import os;
import stdx.path;
import view.graphics;
import loader.toml;
import view.theme_data;

struct ThemeEntry {
    name: u8[..128] = "",
    style: Style = Style {},
    next: i64 = 0,
}

struct Theme {
    name: u8[..256] = "",
    rainbow_length: i64 = 0,
    buckets: i64[256] = [0; 256],
    entries: ThemeEntry[>..] = [],
}

fn theme_index(name: const u8[:]) -> i64 {
    for source, i in THEME_SOURCES { if source.name == name { return i; } }
    -1
}

struct ThemeDirectory { path: u8[..4096] = "" }
struct ThemeLayer { name: u8[..256] = "", dir: i64, first: i64, past: i64 }

fn theme_directory(out: ThemeDirectory[>..]&, root: const u8[:], subdir: const u8[:]) {
    if root.len == 0 || root.len+subdir.len > 4096 { return; }
    var dir = ThemeDirectory {};
    dir.path.append(root);
    dir.path.append(subdir);
    for &seen in out { if seen.path == dir.path { return; } }
    if is_dir(dir.path) { out.push(dir); }
}

fn theme_directories(out: ThemeDirectory[>..]&) {
    var config: u8[>..] = [];
    if !env("XDG_CONFIG_HOME",config) || config.len == 0 || config[0] != '/' {
        config.clear();
        if env("HOME",config) && config.len > 0 { config.append("/.config"); }
    }
    theme_directory(out,config,"/helix/themes");
    theme_directory(out,config,"/gooselix/themes");
    for key in ["GOOSELIX_RUNTIME","HELIX_RUNTIME"] {
        var runtime: u8[>..] = [];
        if env(key,runtime) { theme_directory(out,runtime,"/themes"); }
    }
    theme_directory(out,config,"/gooselix/runtime/themes");
    theme_directory(out,config,"/helix/runtime/themes");
}

fn valid_theme(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 256 || name == "." || name == ".." { return false; }
    for c in name { if c < 32 || c == '/' || c == 127 { return false; } }
    true
}

fn has_theme(name: const u8[:]) -> bool {
    if theme_index(name) >= 0 { return true; }
    var theme = Theme {};
    load_theme(theme,name)
}

fn theme_names(out: u8[>..]&) {
    for source, i in THEME_SOURCES {
        if i != 0 { out.push('\n'); }
        out.append(source.name);
    }
    var dirs: ThemeDirectory[>..] = [];
    theme_directories(dirs);
    var seen: u8[..256][>..] = [];
    for &dir in dirs {
        var entries: u8[>..] = [];
        if !list_dir(dir.path,entries) { continue; }
        var begin = 0;
        for i in entries.len+1 {
            if i < entries.len && entries[i] != '\n' { continue; }
            let file = entries[begin..i];
            begin = i+1;
            if !ends_with(file,".toml") { continue; }
            let name = file[..file.len-5];
            if !valid_theme(name) || theme_index(name) >= 0 { continue; }
            var known = false;
            for &item in seen { if item == name { known = true; break; } }
            if !known {
                var value: u8[..256] = "";
                value.append(name);
                seen.push(value);
            }
        }
    }
    sort(seen) { a,b => compare(a,b) < 0 };
    for &item in seen { out.push('\n'); out.append(item); }
}

fn theme_bucket(key: const u8[:]) -> i64 {
    var b = 0;
    for c in key { b = (33 * b + c) & 255; }
    b
}

fn scope_exact(theme: const Theme&, key: const u8[:]) -> i64 {
    var entry = theme.buckets[theme_bucket(key)];
    while entry > 0 {
        if theme.entries[entry - 1].name == key { return entry - 1; }
        entry = theme.entries[entry - 1].next;
    }
    -1
}

fn scope_index(theme: const Theme&, key: const u8[:]) -> i64 {
    var end = key.len;
    while end > 0 {
        let i = scope_exact(theme, key[..end]);
        if i >= 0 { return i; }
        while end > 0 && key[end - 1] != '.' { end -= 1; }
        end -= 1;
    }
    -1
}

fn get_style(theme: const Theme&, key: const u8[:]) -> Style {
    let i = scope_index(theme, key);
    if i < 0 { return Style {}; }
    theme.entries[i].style
}

fn set_style(theme: Theme&, key: const u8[:], style: Style) {
    if key.len == 0 || key.len > 128 { return; }
    let found = scope_exact(theme, key);
    if found >= 0 { theme.entries[found].style = style; return; }
    let bucket = theme_bucket(key);
    var entry = ThemeEntry { style: style, next: theme.buckets[bucket], .. };
    entry.name.append(key);
    theme.entries.push(entry);
    theme.buckets[bucket] = theme.entries.len;
}

fn palette_color(palette: const Theme&, name: const u8[:]) -> i64 {
    let i = scope_exact(palette, name);
    if i >= 0 { return palette.entries[i].style.fg; }
    if starts_with(name, "#") { return from_hex(name); }
    if name == "default" { return RESET; }
    let names: const u8[:][16] = [
        "black", "red", "green", "yellow", "blue", "magenta", "cyan", "light-gray",
        "gray", "light-red", "light-green", "light-yellow", "light-blue", "light-magenta",
        "light-cyan", "white",
    ];
    for n, index in names { if n == name { return INDEXED + index; } }
    let value, ok = parse_int(name);
    if ok && value >= 0 && value <= 255 { return INDEXED + value; }
    INHERIT
}

// Keep byte ranges into the layer source until all parent palettes have
// been merged. Quoted scope names, dotted fields and [scope] tables then
// use the same style decoder as inline TOML tables.
struct ThemeRule {
    key: u8[..128] = "",
    prop: u8[..32] = "",
    first: i64,
    past: i64,
    palette: bool = false,
}
let STYLE_PROPERTIES: const u8[:][6] = [
    "fg","bg","modifiers","underline","underline.style","underline.color"
];

fn theme_rules(source: const u8[:], start: i64, rules: ThemeRule[>..]&,
               parent: u8[..256]&) -> bool {
    let src = source[start..];
    var reader = toml::Reader {};
    var fields = Theme {};
    var colors = Theme {};
    var full: u8[>..] = [];
    var decoded: u8[>..] = [];
    var at = 0;
    while toml::next(src,reader) {
        let line = toml::skip(src,at);
        at = reader.pos;
        if reader.header {
            if reader.list { return false; }
            continue;
        }
        let raw = src[reader.start..reader.end];
        let string = raw[0] == '"' || raw[0] == 39;
        if string && toml::string_end(raw,0) != raw.len { return false; }
        if raw[0] == '{' && raw[raw.len-1] != '}' { return false; }
        if raw[0] == '[' && raw[raw.len-1] != ']' { return false; }
        if reader.section.len == 0 && reader.key == "inherits" {
            if parent.len > 0 || !string || !toml::decode(raw,decoded) || !valid_theme(decoded) { return false; }
            parent.append(decoded);
            continue;
        }
        full.clear();
        if reader.section.len > 0 { format(full,reader.section,"."); }
        full.append(reader.key);
        if full.len == 0 || rules.len >= 32768 { return false; }
        var rule = ThemeRule { first: start + reader.start, past: start + reader.end, .. };
        let eq = toml::key_end(src,line,'=');
        let quoted = reader.section.len == 0 && (src[line] == '"' || src[line] == 39) &&
            eq >= 0 && toml::string_end(src,line) == line + trim(src[line..eq]).len;
        if (!quoted && starts_with(full,"palette.")) || full == "palette" {
            rule.palette = true;
            if full.len > 8 {
                if full.len - 8 > rule.key.cap || scope_exact(colors,full[8..]) >= 0 { return false; }
                rule.key.append(full[8..]);
                set_style(colors,rule.key,Style {});
            } else if !starts_with(raw,"{") { return false; }
        } else {
            var end = full.len;
            var bit = 1;
            if !quoted {
                for prop,i in STYLE_PROPERTIES {
                    let pos = full.len-prop.len-1;
                    if pos > 0 && full[pos] == '.' && full[pos+1..] == prop {
                        end = pos;
                        rule.prop.append(prop);
                        bit = 2 << i;
                        break;
                    }
                }
            }
            if end > rule.key.cap { return false; }
            rule.key.append(full[..end]);
            let found = scope_exact(fields,rule.key);
            let prior = if found < 0 { 0 } else { fields.entries[found].style.add };
            if (prior & (1 | bit)) != 0 || (prior != 0 && bit == 1) { return false; }
            set_style(fields,rule.key,Style { add: prior|bit, .. });
        }
        rules.push(rule);
    }
    !reader.error
}

fn add_modifiers(style: Style&, src: const u8[:]) {
    var name: u8[>..] = [];
    for part in toml::elements(src) {
        name.clear();
        if !toml::decode(part,name) { continue; }
        if name == "bold" { style.add |= BOLD; }
        else if name == "dim" { style.add |= DIM; }
        else if name == "italic" { style.add |= ITALIC; }
        else if name == "slow_blink" { style.add |= SLOW_BLINK; }
        else if name == "rapid_blink" { style.add |= RAPID_BLINK; }
        else if name == "reversed" { style.add |= REVERSED; }
        else if name == "hidden" { style.add |= HIDDEN; }
        else if name == "crossed_out" { style.add |= CROSSED_OUT; }
        else if name == "underlined" { style.underline = 1; }
    }
}

fn set_underline_style(style: Style&, value: const u8[:]) {
    if value == "line" { style.underline = 1; }
    if value == "double_line" { style.underline = 2; }
    if value == "curl" { style.underline = 3; }
    if value == "dotted" { style.underline = 4; }
    if value == "dashed" { style.underline = 5; }
}

fn set_style_property(s: Style&, palette: const Theme&, k: const u8[:], raw: const u8[:]) {
    var value: u8[>..] = [];
    if k == "modifiers" { add_modifiers(s,raw); return; }
    if k == "underline" {
        if toml::decode(toml::field(raw,"color"),value) { s.underline_color = palette_color(palette,value); }
        value.clear();
        if toml::decode(toml::field(raw,"style"),value) { set_underline_style(s,value); }
        return;
    }
    if !toml::decode(raw,value) { return; }
    if k == "fg" { s.fg = palette_color(palette,value); }
    else if k == "bg" { s.bg = palette_color(palette,value); }
    else if k == "underline.style" { set_underline_style(s,value); }
    else if k == "underline.color" { s.underline_color = palette_color(palette,value); }
}

fn parse_style(palette: const Theme&, value: const u8[:]) -> Style {
    var s = Style {};
    if !starts_with(value,"{") { set_style_property(s,palette,"fg",value); return s; }
    var name: u8[..512] = "";
    for pair in toml::elements(value) {
        let eq = toml::key_end(pair,0,'=');
        name.clear();
        if eq > 0 && toml::dotted(pair[..eq],name) {
            set_style_property(s,palette,name,trim(pair[eq+1..]));
        }
    }
    s
}

fn define_color(palette: Theme&, key: const u8[:], raw: const u8[:]) {
    var name: u8[>..] = [];
    if toml::decode(raw,name) {
        let color = if starts_with(name,"#") { from_hex(name) } else { palette_color(palette,name) };
        set_style(palette,key,Style { fg: color, .. });
    }
}

fn collect_palette(palette: Theme&, source: const u8[:], rules: const ThemeRule[:]) {
    var name: u8[>..] = [];
    for &rule in rules {
        if !rule.palette { continue; }
        let raw = source[rule.first..rule.past];
        if rule.key.len != 0 { define_color(palette,rule.key,raw); continue; }
        for pair in toml::elements(raw) {
            let eq = toml::key_end(pair,0,'=');
            name.clear();
            if eq > 0 && toml::decode(pair[..eq],name) { define_color(palette,name,pair[eq+1..]); }
        }
    }
}

fn collect_styles(theme: Theme&, palette: const Theme&, source: const u8[:],
                  rules: const ThemeRule[:], rainbow: ThemeRule&) {
    var properties = Theme {};
    for &rule in rules {
        if rule.palette { continue; }
        let value = source[rule.first..rule.past];
        if rule.prop.len != 0 {
            let prior = scope_exact(properties,rule.key);
            var style = if prior < 0 { Style {} } else { properties.entries[prior].style };
            set_style_property(style,palette,rule.prop,value);
            set_style(properties,rule.key,style);
            set_style(theme,rule.key,style);
        } else if rule.key == "rainbow" { rainbow = rule; }
        else { set_style(theme,rule.key,parse_style(palette,value)); }
    }
}

// A file can inherit the theme with the same name from a lower-priority
// directory. Detect cycles by tracking origins, not just theme names.
fn theme_layers(name: const u8[:], src: const u8[:], provided: bool, dirs: const ThemeDirectory[:],
                layers: ThemeLayer[>..]&, rules: ThemeRule[>..]&, source: u8[>..]&) -> bool {
    if !valid_theme(name) { return false; }
    var key: u8[..256] = "";
    key.append(name);
    while key.len > 0 {
        if layers.len >= 128 || source.len > 4194304 { return false; }
        var origin = -1;
        let start = source.len;
        if provided && layers.len == 0 {
            origin = -2;
            source.append(src);
        } else {
            if key != "default" && key != "base16_default" {
                for &dir,i in dirs {
                    var used = false;
                    for &old in layers { if old.dir == i && old.name == key { used = true; break; } }
                    if used { continue; }
                    var file: u8[>..] = [];
                    format(file,dir.path,"/",key,".toml");
                    let meta = path::metadata(file);
                    if !path::regular(meta) { continue; }
                    if meta.size > 1048576 || !read_file(file,source) { return false; }
                    origin = i;
                    break;
                }
            }
            if origin < 0 {
                let index = theme_index(key);
                if index < 0 { return false; }
                for &old in layers { if old.dir == origin && old.name == key { return false; } }
                source.append(THEME_SOURCES[index].toml);
            }
        }
        var parent: u8[..256] = "";
        let first = rules.len;
        if source.len > 4194304 || !theme_rules(source,start,rules,parent) { return false; }
        layers.push(ThemeLayer { name: key, dir: origin, first: first, past: rules.len });
        key.clear();
        key.append(parent);
    }
    true
}

fn resolve_theme(theme: Theme&, name: const u8[:], src: const u8[:], provided: bool,
                 dirs: const ThemeDirectory[:]) -> bool {
    var layers: ThemeLayer[>..] = [];
    var rules: ThemeRule[>..] = [];
    var source: u8[>..] = [];
    if !theme_layers(name,src,provided,dirs,layers,rules,source) { return false; }
    theme.entries.clear();
    for &bucket in theme.buckets { bucket = 0; }
    theme.name.clear();
    theme.name.append(name);
    theme.rainbow_length = 0;
    var palette = Theme {};
    for i in layers.len {
        let layer .= layers[layers.len-i-1];
        collect_palette(palette,source,rules[layer.first..layer.past]);
    }
    var rainbow = ThemeRule { first: 0, past: 0, .. };
    for i in layers.len {
        let layer .= layers[layers.len-i-1];
        collect_styles(theme,palette,source,rules[layer.first..layer.past],rainbow);
    }
    if rainbow.past > rainbow.first {
        var name: u8[>..] = [];
        for item,i in toml::elements(source[rainbow.first..rainbow.past]) {
            name.clear();
            format(name,"rainbow.",i);
            set_style(theme,name,parse_style(palette,item));
            theme.rainbow_length += 1;
        }
    }
    if theme.rainbow_length == 0 {
        let colors: i64[6] = [1,3,2,4,6,5];
        var key: u8[>..] = [];
        for c, i in colors {
            key.clear();
            format(key, "rainbow.", i);
            set_style(theme, key, Style { fg: INDEXED + c, .. });
        }
        theme.rainbow_length = 6;
    }
    true
}

fn load_theme_source(theme: Theme&, name: const u8[:], src: const u8[:]) -> bool {
    var dirs: ThemeDirectory[>..] = [];
    theme_directories(dirs);
    resolve_theme(theme,name,src,true,dirs)
}

fn load_theme(theme: Theme&, name: const u8[:]) -> bool {
    if theme.name == name && name.len != 0 { return true; }
    var dirs: ThemeDirectory[>..] = [];
    theme_directories(dirs);
    resolve_theme(theme,name,"",false,dirs)
}

// helix-view/src/theme.rs Config::choose. Keep the configured fallback
// independent of the current terminal preference for reloads and resumes.
fn constant_theme(v: Options&) { v.adaptive = AdaptiveTheme {}; }

fn adaptive_member(a: AdaptiveTheme&, field: const u8[:], raw: const u8[:]) -> bool {
    let source = trim(raw);
    if source.len == 0 || (source[0] != '"' && source[0] != 39) { return false; }
    var name: u8[>..] = [];
    if !toml::decode(source,name) || !valid_theme(name) { return false; }
    if field == "dark" { a.dark.clear(); a.dark.append(name); }
    else if field == "light" { a.light.clear(); a.light.append(name); }
    else if field == "fallback" { a.fallback.clear(); a.fallback.append(name); }
    else { return false; }
    true
}

fn valid_adaptive(v: const Options&) -> bool {
    let a .= v.adaptive;
    (a.light.len != 0 && a.dark.len != 0) ||
        (a.light.len == 0 && a.dark.len == 0 && a.fallback.len == 0)
}

fn theme_option(v: Options&, field: const u8[:], raw: const u8[:], out: u8[>..]&) -> bool {
    let source = trim(raw);
    var a = AdaptiveTheme {};
    if field.len != 0 {
        a = v.adaptive;
        if !adaptive_member(a,field,source) { return false; }
    } else if starts_with(source,"{") && ends_with(source,"}") {
        var key: u8[>..] = [];
        for part in toml::elements(source) {
            key.clear();
            let eq = toml::key_end(part,0,'=');
            if eq < 0 || !toml::decode(part[..eq],key) || !adaptive_member(a,key,part[eq+1..]) {
                return false;
            }
        }
        if a.light.len == 0 || a.dark.len == 0 { return false; }
    } else {
        if !adaptive_member(a,"dark",source) { return false; }
        constant_theme(v);
        out.clear(); out.append(a.dark);
        return true;
    }
    v.adaptive = a;
    out.clear();
    if a.fallback.len != 0 { out.append(a.fallback); }
    else { out.append(a.dark); }
    true
}

fn is_16_color(theme: const Theme&) -> bool {
    for &entry in theme.entries {
        if (entry.style.fg >= 0 && entry.style.fg < INDEXED) ||
            (entry.style.bg >= 0 && entry.style.bg < INDEXED) { return false; }
    }
    true
}
