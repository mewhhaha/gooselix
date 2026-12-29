// Port of helix-view/src/theme.rs. Resolve an inheritance chain first, merge
// the palettes, and only then resolve the styles. This lets a child change
// the color of a parent's scope without redefining the scope itself.
namespace tui;
import std;
import os;
import stdx.path;
import view.graphics;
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

fn choose_theme(dark: const u8[:], light: const u8[:], fallback: const u8[:], preference: const u8[:]) -> const u8[:] {
    if preference == "light" { return light; }
    if preference == "dark" || fallback.len == 0 { return dark; }
    fallback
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

// A theme contains TOML strings, arrays, table literals, and one [palette]
// table. Preserve nested expressions as slices so lists can span lines and
// '#' can begin an RGB value inside either kind of quoted string.
fn theme_value(src: const u8[:], pos: i64&) -> const u8[:] {
    while pos < src.len {
        let c = src[pos];
        if c == '#' { while pos < src.len && src[pos] != '\n' { pos += 1; } }
        else if c == ',' || c == '=' || c <= 32 { pos += 1; }
        else { break; }
    }
    let begin = pos;
    var depth = 0;
    var quote: u8 = 0;
    while pos < src.len {
        let c = src[pos];
        if quote != 0 {
            pos += 1;
            if c == quote {
                quote = 0;
                if depth == 0 { return src[begin + 1..pos - 1]; }
            } else if c == '\\' && quote == '"' && pos < src.len { pos += 1; }
        } else if c == '"' || c == '\'' { quote = c; pos += 1; }
        else if c == '[' || c == '{' { depth += 1; pos += 1; }
        else if c == ']' || c == '}' {
            depth -= 1;
            pos += 1;
            if depth <= 0 { break; }
        } else if depth == 0 && (c <= 32 || c == '=' || c == ',' || c == '#') { break; }
        else if c == '#' { while pos < src.len && src[pos] != '\n' { pos += 1; } }
        else { pos += 1; }
    }
    src[begin..pos]
}

// A quoted scope may itself have a dotted property, e.g.
// "diagnostic.error".underline = { style = "curl" }.
fn theme_pair(src: const u8[:], pos: i64&) -> const u8[:], const u8[:], const u8[:] {
    let key = theme_value(src, pos);
    if key == "[palette]" { return key, "", ""; }
    while pos < src.len && (src[pos] == ' ' || src[pos] == '\t') { pos += 1; }
    if pos < src.len && src[pos] == '.' {
        pos += 1;
        let prop = theme_value(src, pos);
        return key, prop, theme_value(src, pos);
    }
    return key, "", theme_value(src, pos);
}

fn theme_body(src: const u8[:]) -> const u8[:] {
    if src.len < 2 { return ""; }
    src[1..src.len - 1]
}

fn add_modifiers(style: Style&, src: const u8[:]) {
    var pos = 0;
    while pos < src.len {
        let name = theme_value(src, pos);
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

fn parse_underline(style: Style&, palette: const Theme&, src: const u8[:]) {
    var pos = 0;
    while pos < src.len {
        let key = theme_value(src, pos);
        let value = theme_value(src, pos);
        if key == "color" { style.underline_color = palette_color(palette, value); }
        if key == "style" { set_underline_style(style, value); }
    }
}

fn set_style_property(s: Style&, palette: const Theme&, k: const u8[:], v: const u8[:]) {
    if k == "fg" { s.fg = palette_color(palette, v); }
    else if k == "bg" { s.bg = palette_color(palette, v); }
    else if k == "modifiers" { add_modifiers(s, theme_body(v)); }
    else if k == "underline" { parse_underline(s, palette, theme_body(v)); }
    else if k == "underline.style" { set_underline_style(s, v); }
    else if k == "underline.color" { s.underline_color = palette_color(palette, v); }
}

fn parse_style(palette: const Theme&, value: const u8[:]) -> Style {
    if !starts_with(value, "{") { return Style { fg: palette_color(palette, value), .. }; }
    var s = Style {};
    let body = theme_body(value);
    var pos = 0;
    while pos < body.len {
        let k = theme_value(body, pos);
        let v = theme_value(body, pos);
        set_style_property(s, palette, k, v);
    }
    s
}

fn parent_theme(src: const u8[:]) -> const u8[:] {
    var pos = 0;
    while pos < src.len {
        let key, prop, value = theme_pair(src, pos);
        if key == "[palette]" { break; }
        if key == "inherits" && prop.len == 0 { return value; }
    }
    ""
}

fn collect_palette(palette: Theme&, src: const u8[:]) {
    var pos = 0;
    var reading = false;
    while pos < src.len {
        let key, _, value = theme_pair(src, pos);
        if key == "[palette]" { reading = true; continue; }
        if reading && key.len != 0 {
            let color = if starts_with(value, "#") { from_hex(value) } else { palette_color(palette, value) };
            set_style(palette, key, Style { fg: color, .. });
        }
    }
}

fn collect_styles(theme: Theme&, palette: const Theme&, src: const u8[:]) {
    var pos = 0;
    var properties = Theme {};
    while pos < src.len {
        let key, prop, value = theme_pair(src, pos);
        if key == "[palette]" { break; }
        if key == "inherits" || key.len == 0 { continue; }
        if prop.len != 0 {
            let prior = scope_exact(properties,key);
            var style = if prior < 0 { Style {} } else { properties.entries[prior].style };
            set_style_property(style, palette, prop, value);
            set_style(properties,key,style);
            set_style(theme, key, style);
        } else if key == "rainbow" {
            let body = theme_body(value);
            var cursor = 0;
            theme.rainbow_length = 0;
            var name: u8[>..] = [];
            while cursor < body.len {
                let item = theme_value(body, cursor);
                if item.len == 0 { break; }
                name.clear();
                format(name, "rainbow.", theme.rainbow_length);
                set_style(theme, name, parse_style(palette, item));
                theme.rainbow_length += 1;
            }
        } else { set_style(theme, key, parse_style(palette, value)); }
    }
}

// A file can inherit the theme with the same name from a lower-priority
// directory. Detect cycles by tracking origins, not just theme names.
fn resolve_theme(theme: Theme&, name: const u8[:], src: const u8[:], provided: bool,
                 dirs: const ThemeDirectory[:]) -> bool {
    if !valid_theme(name) { return false; }
    var layers: ThemeLayer[>..] = [];
    var source: u8[>..] = [];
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
        layers.push(ThemeLayer { name: key, dir: origin, first: start, past: source.len });
        let parent = parent_theme(source[start..]);
        if parent.len > 0 && !valid_theme(parent) { return false; }
        key.clear();
        key.append(parent);
    }
    theme.entries.clear();
    for &bucket in theme.buckets { bucket = 0; }
    theme.name.clear();
    theme.name.append(name);
    theme.rainbow_length = 0;
    var palette = Theme {};
    for i in layers.len {
        let layer .= layers[layers.len-i-1];
        collect_palette(palette,source[layer.first..layer.past]);
    }
    for i in layers.len {
        let layer .= layers[layers.len-i-1];
        collect_styles(theme,palette,source[layer.first..layer.past]);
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
