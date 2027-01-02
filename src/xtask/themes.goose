// xtask/src/main.rs::themecheck. The renderer's loader collects the
// recoverable mistakes that it only logs while editing.
namespace xtask;
import os;
import stdx.directory;
import view.theme;
import xtask.path;
import xtask.helpers;

fn check_theme(name: const u8[:], dirs: const tui::ThemeDirectory[:]) -> bool {
    var theme = tui::Theme {};
    var warnings: u8[>..] = [];
    var err: u8[>..] = [];
    if !tui::resolve_theme(theme, name, "", false, dirs, warnings, err) {
        print("Cannot load theme '", name, "': ", err);
        return false;
    }
    if warnings.len == 0 { return true; }
    print("Theme '", name, "' loaded with errors:");
    for text in split(warnings, 0) { if text.len > 0 { print("\t* ", text); } }
    false
}

fn theme_check() -> bool {
    var dirs: tui::ThemeDirectory[>..] = [];
    tui::theme_directory(dirs, RUNTIME, "/themes");
    var names: u8[>..] = [];
    if !disk::sorted_entries(THEMES, names) { print("Could not read ", THEMES); return false; }
    var ok = true;
    for name in ["default", "base16_default"] {
        if selected(name) && !check_theme(name, dirs) { ok = false; }
    }
    for file in split(names, 0) {
        if file.len <= 5 || !ends_with(file, ".toml") { continue; }
        let name = file[..file.len-5];
        if selected(name) && !check_theme(name, dirs) { ok = false; }
    }
    if ok { print("Theme check successful!"); }
    return ok;
}
