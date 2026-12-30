// xtask/src/main.rs::themecheck. Use the same inherited palettes and
// parsed rules as the renderer, with errors for its recoverable warnings.
namespace xtask;
import os;
import stdx.directory;
import loader.toml;
import view.graphics;
import view.theme;
import xtask.path;
import xtask.helpers;

fn color(palette: const tui::Theme&, text: const u8[:]) -> bool {
    var name: u8[>..] = [];
    return text.len > 0 && (text[0] == '"' || text[0] == '\'') &&
           toml::decode(text,name) && tui::palette_color(palette,name) != tui::INHERIT;
}

fn underline(text: const u8[:]) -> bool {
    var value: u8[>..] = [];
    if !toml::decode(text,value) { return false; }
    var s = tui::Style {};
    tui::set_underline_style(s,value);
    return s.underline > 0;
}

fn property(palette: const tui::Theme&, key: const u8[:], text: const u8[:]) -> bool {
    if key == "fg" || key == "bg" || key == "underline.color" { return color(palette,text); }
    if key == "underline.style" { return underline(text); }
    if key == "modifiers" {
        if !starts_with(text,"[") { return false; }
        for item in toml::elements(text) {
            var modifier: u8[>..] = [];
            format(modifier,"[",item,"]");
            var s = tui::Style {};
            tui::add_modifiers(s,modifier);
            if s.add == 0 && s.underline <= 0 { return false; }
        }
        return true;
    }
    if key != "underline" || !starts_with(text,"{") { return false; }
    for pair in toml::elements(text) {
        let k,v,ok = split_once(pair,'=');
        var name: u8[>..] = [];
        if !ok || !toml::decode(k,name) { return false; }
        if name == "style" {
            if !underline(trim(v)) { return false; }
        } else if name != "color" || !color(palette,trim(v)) { return false; }
    }
    true
}

fn valid_style(palette: const tui::Theme&, text: const u8[:]) -> bool {
    if !starts_with(text,"{") { return color(palette,text); }
    for pair in toml::elements(text) {
        let eq = toml::key_end(pair,0,'=');
        var name: u8[..512] = "";
        if eq <= 0 || !toml::dotted(pair[..eq],name) || !property(palette,name,trim(pair[eq+1..])) {
            return false;
        }
    }
    true
}

fn check_theme(name: const u8[:], dirs: const tui::ThemeDirectory[:]) -> bool {
    var rules: tui::ThemeRule[>..] = [];
    var layers: tui::ThemeLayer[>..] = [];
    var text: u8[>..] = [];
    if !tui::theme_layers(name,"",false,dirs,layers,rules,text) {
        print("Cannot load theme '",name,"'");
        return false;
    }
    var palette = tui::Theme {};
    for i in layers.len {
        let layer .= layers[layers.len-i-1];
        tui::collect_palette(palette,text,rules[layer.first..layer.past]);
    }
    var ok = true;
    for &entry in palette.entries {
        if entry.style.fg == tui::INHERIT {
            print("Theme '",name,"' has an invalid palette color for ",entry.name);
            ok = false;
        }
    }
    var seen = tui::Theme {};
    for &layer in layers {
        for &rule in rules[layer.first..layer.past] {
            if rule.palette { continue; }
            let old = tui::scope_exact(seen,rule.key);
            if old >= 0 && seen.entries[old].style.add != layer.first { continue; }
            if old < 0 { tui::set_style(seen,rule.key,tui::Style { add:layer.first, .. }); }
            let raw = text[rule.first..rule.past];
            var valid = true;
            if rule.key == "rainbow" && starts_with(raw,"[") {
                for item in toml::elements(raw) { if !valid_style(palette,item) { valid = false; } }
            } else if rule.prop.len > 0 { valid = property(palette,rule.prop,raw); }
            else { valid = valid_style(palette,raw); }
            if !valid {
                print("Theme '",name,"' has an invalid style for ",rule.key,": ",raw);
                ok = false;
            }
        }
    }
    return ok;
}

fn theme_check() -> bool {
    var dirs: tui::ThemeDirectory[>..] = [];
    tui::theme_directory(dirs,RUNTIME,"/themes");
    var names: u8[>..] = [];
    if !disk::sorted_entries(THEMES,names) { print("Could not read ",THEMES); return false; }
    var ok = true;
    for name in ["default","base16_default"] {
        if selected(name) && !check_theme(name,dirs) { ok = false; }
    }
    for file in split(names,0) {
        if file.len <= 5 || !ends_with(file,".toml") { continue; }
        let name = file[..file.len-5];
        if selected(name) && !check_theme(name,dirs) { ok = false; }
    }
    if ok { print("Theme check successful!"); }
    return ok;
}
