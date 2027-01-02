// Port of helix-view/src/theme.rs. Resolve an inheritance chain first, merge
// the palettes, and only then resolve the styles. This lets a child change
// the color of a parent's scope without redefining the scope itself.
namespace tui;
import std;
import core.chars;
import os;
import stdx.debug;
import stdx.path;
import stdx.directory;
import stdx.fs;
import stdx.remove;
import platform.linux;
import term.logging;
import view.graphics;
import loader.toml_display;
import loader.toml_error;
import loader.toml_tree;
import loader.toml_value;
import loader.runtime;
import stdx.bundle;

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

fn bundled_theme(name: const u8[:], out: u8[>..]&) -> bool {
    if name == "default" { return bundle::read("theme.toml", out); }
    if name == "base16_default" { return bundle::read("base16_theme.toml", out); }
    var file: u8[>..] = [];
    format(file, "runtime/themes/", name, ".toml");
    bundle::read(file, out)
}

fn bundled_themes() -> const u8[:][>..] {
    var names = bundle::names("runtime/themes/", ".toml");
    names.push("default");
    names.push("base16_default");
    names
}

struct ThemeDirectory { path: u8[..4096] = "" }

fn theme_directory(out: ThemeDirectory[>..]&, root: const u8[:], subdir: const u8[:]) {
    if root.len == 0 || root.len+subdir.len > 4096 { return; }
    var dir = ThemeDirectory {};
    dir.path.append(root);
    dir.path.append(subdir);
    for &seen in out { if seen.path == dir.path { return; } }
    if path::directory(dir.path) { out.push(dir); }
}

fn theme_directories(out: ThemeDirectory[>..]&) {
    var config: u8[>..] = [];
    let _ = path::config_base(config);
    theme_directory(out, config, "/helix/themes");
    config.clear();
    let _ = path::editor_config(config);
    theme_directory(out, config, "/themes");
    for &entry in runtime::roots() { theme_directory(out, entry.path, "/themes"); }
}

fn valid_theme(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 256 || name == "." || name == ".." { return false; }
    !contains(name, 0) && hx::valid_utf8(name)
}

fn has_theme(name: const u8[:]) -> bool {
    if position(bundled_themes(), name) >= 0 { return true; }
    var theme = Theme {};
    load_theme(theme, name)
}

fn theme_names(out: u8[>..]&) {
    var names = disk::DirectoryNames {};
    let room = unix::document_limit() - out.len;
    for name in bundled_themes() { let _ = disk::remember_name(names, name, room); }
    var dirs: ThemeDirectory[>..] = [];
    theme_directories(dirs);
    fn offer(file: const u8[:]) -> bool {
        if !ends_with(file, ".toml") { return true; }
        let name = file[..file.len-5];
        !valid_theme(name) || disk::remember_name(names, name, room)
    }
    var target: u8[>..] = [];
    for &dir in dirs {
        target.clear();
        if !path::resolve_target(dir.path, target) { continue; }
        let _ = disk::every_entry(target, path::metadata(target)) { file => offer(file) };
    }
    disk::sorted_names(names, out, true);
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

fn from_ansi(name: const u8[:]) -> i32 {
    let digits = if starts_with(name, "+") { name[1..] } else { name };
    let value, ok = parse_int(digits);
    if ok && digits[0] != '-' && digits[0] != '+' && value <= 255 { return (INDEXED+value) as i32; }
    INHERIT
}

fn named_color(name: const u8[:]) -> i32 {
    if name == "default" { return RESET; }
    let names: const u8[:][16] = [
        "black", "red", "green", "yellow", "blue", "magenta", "cyan", "light-gray",
        "gray", "light-red", "light-green", "light-yellow", "light-blue", "light-magenta",
        "light-cyan", "white",
    ];
    for n, index in names { if n == name { return (INDEXED+index) as i32; } }
    INHERIT
}

// ThemePalette::string_to_rgb accepts a hexadecimal color or the number of
// a terminal color. Names are looked up in the palette before this.
fn color_from_text(name: const u8[:], err: u8[>..]&) -> i32 {
    let color = if starts_with(name, "#") { from_hex(name) } else { from_ansi(name) };
    if color != INHERIT { return color; }
    if name.len == 0 || name[0] != '#' { format(err, "Malformed ANSI: ", name); return color; }
    let reason = if name.len != 4 && name.len != 7 { "Must be 12 or 24 bit RGB" }
                 else { "One or more chars is not hex digit (nibble)" };
    format(err, "Malformed hex color code: ", reason, ": ", name);
    color
}

// A date is not a string here, although it also keeps its spelling.
fn is_text(t: const toml::Tree&, id: i64) -> bool { toml::plain_string(t, id) }

fn parse_color(palette: const Theme&, t: const toml::Tree&, id: i64, err: u8[>..]&) -> i32 {
    if !is_text(t, id) { err.append("Unrecognized value: "); toml::display(t, id, err); return INHERIT; }
    let name = toml::text(t, id);
    let i = scope_exact(palette, name);
    if i >= 0 { return palette.entries[i].style.fg; }
    let color = named_color(name);
    if color != INHERIT { return color; }
    color_from_text(name, err)
}

fn modifier(name: const u8[:]) -> i16 {
    let names: const u8[:][8] = ["bold", "dim", "italic", "slow_blink", "rapid_blink", "reversed", "hidden",
                                 "crossed_out"];
    let bits: i16[8] = [BOLD, DIM, ITALIC, SLOW_BLINK, RAPID_BLINK, REVERSED, HIDDEN, CROSSED_OUT];
    for n, i in names { if n == name { return bits[i]; } }
    0
}

fn underline_style(name: const u8[:]) -> i32 {
    let names: const u8[:][5] = ["line", "double_line", "curl", "dotted", "dashed"];
    for n, i in names { if n == name { return (i+1) as i32; } }
    0
}

fn parse_modifiers(s: Style&, t: const toml::Tree&, id: i64, err: u8[>..]&) {
    if !toml::is_array(t, id) { err.append("Modifiers should be an array"); return; }
    var item = toml::first(t, id);
    while item >= 0 {
        let name = if is_text(t, item) { toml::text(t, item) } else { "" };
        let bit = modifier(name);
        if name == "underlined" { s.underline = 1; }
        else if bit > 0 { s.add |= bit; }
        else { err.append("Invalid modifier: "); toml::display(t, item, err); return; }
        item = t.entries[item].next;
    }
}

fn parse_underline(s: Style&, palette: const Theme&, t: const toml::Tree&, id: i64, err: u8[>..]&) {
    if !toml::is_table(t, id) { err.append("Underline must be table"); return; }
    let color = toml::member(t, id, "color");
    if color >= 0 {
        let value = parse_color(palette, t, color, err);
        if err.len > 0 { return; }
        s.underline_color = value;
    }
    let line = toml::member(t, id, "style");
    if line >= 0 {
        let value = underline_style(toml::text(t, line));
        if value == 0 { err.append("Invalid underline style: "); toml::display(t, line, err); return; }
        s.underline = value;
    }
    var item = toml::first(t, id);
    while item >= 0 {
        if item != color && item != line { format(err, "Invalid underline attribute: ", toml::name(t, item)); return; }
        item = t.entries[item].next;
    }
}

// The attributes before a mistake stay in force.
fn parse_style(palette: const Theme&, t: const toml::Tree&, id: i64, err: u8[>..]&) -> Style {
    var s = Style {};
    if !toml::is_table(t, id) { s.fg = parse_color(palette, t, id, err); return s; }
    var item = toml::first(t, id);
    while item >= 0 && err.len == 0 {
        let key = toml::name(t, item);
        if key == "fg" { s.fg = parse_color(palette, t, item, err); }
        else if key == "bg" { s.bg = parse_color(palette, t, item, err); }
        else if key == "underline" { parse_underline(s, palette, t, item, err); }
        else if key == "modifiers" { parse_modifiers(s, t, item, err); }
        else { format(err, "Invalid style attribute: ", key); }
        item = t.entries[item].next;
    }
    s
}

// A name in one directory can inherit the same name from a directory with
// a lower priority, so the search remembers files and not names.
struct ThemeOrigin { name: u8[..256] = "", dir: i64 }

fn visited(origins: const ThemeOrigin[:], name: const u8[:], dir: i64) -> bool {
    for &old in origins { if old.dir == dir && old.name == name { return true; } }
    false
}

fn read_theme(file: const u8[:], text: u8[>..]&, err: u8[>..]&) -> bool {
    let fd = unix::hx_open(file, unix::O_NONBLOCK, 0);
    if fd < 0 { path::os_error(err, fd); return false; }
    let _ = unix::hx_close(fd);
    let meta = path::metadata(file);
    if path::directory(meta) { path::os_error(err, -21); return false; }
    if !disk::read(file, meta, text) { err.append("The file is too large"); return false; }
    if hx::valid_utf8(text) { return true; }
    err.append("stream did not contain valid UTF-8");
    false
}

fn find_theme(name: const u8[:], dirs: const ThemeDirectory[:], origins: ThemeOrigin[>..]&,
              text: u8[>..]&, err: u8[>..]&) -> bool {
    var cycle = false;
    if valid_theme(name) {
        var origin = ThemeOrigin { dir: -1, .. };
        origin.name.append(name);
        var file: u8[>..] = [];
        for &dir, i in dirs {
            file.clear();
            if name[0] != '/' { format(file, dir.path, "/"); }
            format(file, name, ".toml");
            if !path::metadata(file).exists { continue; }
            if visited(origins, name, i) { cycle = true; continue; }
            origin.dir = i;
            origins.push(origin);
            return read_theme(file, text, err);
        }
        if visited(origins, name, -1) { cycle = true; }
        else if bundled_theme(name, text) { origins.push(origin); return true; }
    }
    format(err, if cycle { "Cycle found in inheriting: " } else { "File not found for: " }, name);
    false
}

// Collect a theme and the themes it inherits, the most specific one first.
fn theme_layers(t: toml::Tree&, name: const u8[:], src: const u8[:], provided: bool,
                dirs: const ThemeDirectory[:], layers: i64[>..]&, err: u8[>..]&) -> bool {
    var origins: ThemeOrigin[>..] = [];
    var key: u8[>..] = [];
    key.append(name);
    loop {
        var text: u8[>..] = [];
        if provided && layers.len == 0 { text.append(src); }
        else if key == "default" || key == "base16_default" { let _ = bundled_theme(key, text); }
        else if !find_theme(key, dirs, origins, text, err) { return false; }
        let root = toml::document(t, text);
        if root < 0 { toml::explain_fault(t, text, err); return false; }
        toml::sort_tables(t, root);
        layers.push(root);
        let parent = toml::member(t, root, "inherits");
        if parent < 0 || key == "default" || key == "base16_default" { return true; }
        if !is_text(t, parent) {
            err.append("Expected 'inherits' to be a string: ");
            toml::display(t, parent, err);
            return false;
        }
        key.clear();
        key.append(toml::text(t, parent));
    }
}

// Entries of an inherited table are only visible under keys that the more
// specific tables leave out.
fn inherited(t: const toml::Tree&, tables: const i64[:]) -> i64[>..] {
    var ids: i64[>..] = [];
    var seen = Theme {};
    for table in tables {
        var id = toml::first(t, table);
        while id >= 0 {
            let key = toml::name(t, id);
            if key.len > 0 && scope_exact(seen, key) < 0 { set_style(seen, key, Style {}); ids.push(id); }
            id = t.entries[id].next;
        }
    }
    sort(ids) { a, b => compare(toml::name(t, a), toml::name(t, b)) < 0 };
    ids
}

fn warn(warnings: u8[>..]&, text: const u8[:]) {
    warnings.append(text);
    warnings.push(0);
}

// One bad color makes Helix ignore the whole palette.
fn read_palette(palette: Theme&, t: const toml::Tree&, layers: const i64[:], warnings: u8[>..]&) {
    var tables: i64[>..] = [];
    for root in layers {
        let table = toml::member(t, root, "palette");
        if table < 0 { continue; }
        if !toml::is_table(t, table) { break; }
        tables.push(table);
    }
    var err: u8[>..] = [];
    for id in inherited(t, tables) {
        var color: i32 = INHERIT;
        if is_text(t, id) { color = color_from_text(toml::text(t, id), err); }
        else { err.append("Unrecognized value: "); toml::display(t, id, err); }
        if err.len > 0 {
            warn(warnings, err);
            palette.entries.clear();
            for &bucket in palette.buckets { bucket = 0; }
            return;
        }
        set_style(palette, toml::name(t, id), Style { fg: color, .. });
    }
}

fn read_rainbow(theme: Theme&, palette: const Theme&, t: const toml::Tree&, id: i64, warnings: u8[>..]&) {
    var styles: Style[>..] = [];
    var err: u8[>..] = [];
    if id >= 0 && !toml::is_array(t, id) {
        err.append("Could not parse value as an array: '");
        toml::display(t, id, err);
        err.push('\'');
    }
    var item = if err.len > 0 { -1 } else { toml::first(t, id) };
    while item >= 0 && err.len == 0 {
        styles.push(parse_style(palette, t, item, err));
        item = t.entries[item].next;
    }
    if err.len > 0 { warn(warnings, err); }
    if id < 0 || err.len > 0 {
        styles.clear();
        let colors: i32[6] = [1, 3, 2, 4, 6, 5];
        for color in colors { styles.push(Style { fg: INDEXED+color, .. }); }
    }
    var name: u8[>..] = [];
    for style, i in styles {
        name.clear();
        format(name, "rainbow.", i);
        set_style(theme, name, style);
    }
    theme.rainbow_length = styles.len;
}

// Replace the theme unless the named one cannot be loaded. The warnings
// are separated by zero bytes.
fn resolve_theme(theme: Theme&, name: const u8[:], src: const u8[:], provided: bool,
                 dirs: const ThemeDirectory[:], warnings: u8[>..]&, err: u8[>..]&) -> bool {
    var t = toml::Tree {};
    var layers: i64[>..] = [];
    if !theme_layers(t, name, src, provided, dirs, layers, err) { return false; }
    theme.entries.clear();
    for &bucket in theme.buckets { bucket = 0; }
    theme.name.clear();
    theme.name.append(name);
    var palette = Theme {};
    read_palette(palette, t, layers, warnings);
    var rainbow = -1;
    let ids = inherited(t, layers);
    for id in ids { if toml::name(t, id) == "rainbow" { rainbow = id; } }
    read_rainbow(theme, palette, t, rainbow, warnings);
    var fault: u8[>..] = [];
    for id in ids {
        let key = toml::name(t, id);
        if key == "rainbow" || key == "palette" || key == "inherits" { continue; }
        fault.clear();
        set_style(theme, key, parse_style(palette, t, id, fault));
        if fault.len == 0 { continue; }
        warnings.append("Failed to parse style for key ");
        debug::quoted(warnings, key);
        format(warnings, ". ", fault);
        warnings.push(0);
    }
    true
}

fn load_theme_source(theme: Theme&, name: const u8[:], src: const u8[:]) -> bool {
    var dirs: ThemeDirectory[>..] = [];
    theme_directories(dirs);
    var warnings: u8[>..] = [];
    var err: u8[>..] = [];
    resolve_theme(theme, name, src, true, dirs, warnings, err)
}

// Loader::load. The error is ready to be shown.
fn read_named_theme(theme: Theme&, name: const u8[:], err: u8[>..]&) -> bool {
    var dirs: ThemeDirectory[>..] = [];
    theme_directories(dirs);
    var warnings: u8[>..] = [];
    var reason: u8[>..] = [];
    if !resolve_theme(theme, name, "", false, dirs, warnings, reason) {
        format(err, "Could not load theme: ", reason);
        return false;
    }
    var start = 0;
    for c, i in warnings {
        if c != 0 { continue; }
        reason.clear();
        format(reason, "Theme '", name, "': ", warnings[start..i]);
        hxlog::record(hxlog::WARN, "helix_view::theme", reason);
        start = i+1;
    }
    true
}

// Editor::set_theme refuses a theme without this scope.
fn selectable(theme: const Theme&) -> bool { scope_exact(theme, "ui.selection") >= 0 }

fn copy_theme(theme: Theme&, src: const Theme&) {
    theme.name.clear();
    theme.name.append(src.name);
    theme.rainbow_length = src.rainbow_length;
    theme.buckets = src.buckets;
    theme.entries.clear();
    theme.entries.append(src.entries);
}

fn load_theme(theme: Theme&, name: const u8[:], err: u8[>..]&) -> bool {
    if theme.name == name && name.len != 0 { return true; }
    var fresh = Theme {};
    if !read_named_theme(fresh, name, err) { return false; }
    if !selectable(fresh) {
        err.append("Invalid theme: `ui.selection` required");
        return false;
    }
    copy_theme(theme, fresh);
    true
}

fn load_theme(theme: Theme&, name: const u8[:]) -> bool {
    var err: u8[>..] = [];
    load_theme(theme, name, err)
}

// helix-view/src/theme.rs Config::choose. Keep the configured fallback
// independent of the current terminal preference for reloads and resumes.
fn constant_theme(v: Options&) { v.adaptive = AdaptiveTheme {}; }

fn adaptive_name(a: AdaptiveTheme&, field: const u8[:], name: const u8[:]) -> bool {
    if !valid_theme(name) { return false; }
    if field == "dark" { a.dark.clear(); a.dark.append(name); }
    else if field == "light" { a.light.clear(); a.light.append(name); }
    else if field == "fallback" { a.fallback.clear(); a.fallback.append(name); }
    else { return false; }
    true
}

fn use_adaptive(v: Options&, a: AdaptiveTheme, out: u8[>..]&) {
    v.adaptive = a;
    out.clear();
    if a.fallback.len != 0 { out.append(a.fallback); }
    else { out.append(a.dark); }
}

fn is_16_color(theme: const Theme&) -> bool {
    for &entry in theme.entries {
        if (entry.style.fg >= 0 && entry.style.fg < INDEXED) ||
            (entry.style.bg >= 0 && entry.style.bg < INDEXED) { return false; }
    }
    true
}
