// helix-term/src/health.rs. Report resolved commands and query files for
// the same merged language profiles used by the editor.
namespace cli;
import os;
import core.chars;
import core.syntax;
import core.syntax.languages;
import core.syntax.query;
import core.syntax.transport;
import dap.config;
import loader.grammar;
import loader.runtime;
import loader.workspace_trust;
import lsp.registry;
import lsp.config;
import stdx.token_list;
import loader.toml_tree;
import loader.language_config;
import platform.linux;
import platform.process;
import stdx.path;
import stdx.fs;
import stdx.remove;
import term.settings;
import term.config;
import term.config.load;
import view.clipboard;

const FEATURES = [ts::Kind.Highlights, ts::Kind.Textobjects, ts::Kind.Indents, ts::Kind.Tags, ts::Kind.Rainbows];
let TITLES = ["Highlight", "Textobject", "Indent", "Tags", "Rainbow"];

fn has_query(language: const u8[:], kind: ts::Kind) -> bool {
    var query: u8[>..] = [];
    ts::load_query(language, kind, query)
}

// Individual diagnostics use Termina's NO_COLOR convention even when
// redirected. The summary table also tests whether stdout is a terminal.
fn health_colors() -> bool {
    var value: u8[>..] = [];
    return !env("NO_COLOR", value) || value.len == 0;
}

fn health_style(out: u8[>..]&, color: bool, code: const u8[:]) {
    if !color { return; }
    if code.len == 0 { out.append("\x1b[m"); }
    else { format(out, "\x1b[0;", code, "m"); }
}

fn health_item(out: u8[>..]&, color: bool, code: const u8[:], text: const u8[:]) {
    health_style(out, color, code);
    out.append(text);
    health_style(out, color, "");
}

fn binary_status(name: const u8[:], program: const u8[:], out: u8[>..]&, color: bool, named: bool) {
    var executable: u8[>..] = [];
    let found = proc::which(program, executable);
    let code = if found { "32" } else { "31" };
    out.append("  ");
    health_item(out, color, code, if found { "✓" } else { "✘" });
    out.push(' ');
    if named { format(out, name, ": "); }
    health_style(out, color, code);
    if found { out.append(executable); }
    else { format(out, "'", program, "' not found in $PATH"); }
    health_style(out, color, "");
    out.push('\n');
}

fn probe(kind: const u8[:], program: const u8[:], out: u8[>..]&, color: bool, configured: bool) {
    format(out, "Configured ", kind, ":");
    if !configured && program.len == 0 { health_item(out, color, "33", " None"); out.push('\n'); return; }
    out.push('\n');
    binary_status("", program, out, color, false);
}

fn language_status(language: const u8[:], tree: const toml::Tree&, out: u8[>..]&) {
    let color = health_colors();
    let id = syntax::language_id(language);
    if id < 0 {
        health_style(out, color, "31");
        format(out, "Language '", language, "' not found");
        health_style(out, color, "");
        out.push('\n');
        var first = true;
        for i in syntax::language_count() {
            let name = syntax::language_name(syntax::configured_id(i));
            if name.len == 0 || language.len == 0 || hx::char_at(name, 0) != hx::char_at(language, 0) { continue; }
            if first {
                out.append("Did you mean one of these: ");
                health_style(out, color, "33");
            } else { out.append(", "); }
            out.append(name);
            first = false;
        }
        if !first { health_style(out, color, ""); out.append(" ?\n"); }
        return;
    }
    let lang = syntax::language(id);
    var names: u8[>..] = [];
    lsp::server_names(tree, lang.name, names);
    out.append("Configured language servers:");
    var first = true;
    var at = 0;
    while at < names.len {
        let name = token_list::next(names, at);
        var plan = lsp::ServerConfig {};
        lsp::configure(tree, name, plan);
        if plan.program.len == 0 && langconfig::server(tree, name) < 0 { continue; }
        if first { out.push('\n'); first = false; }
        binary_status(name, plan.program, out, color, true);
    }
    if first { health_item(out, color, "33", " None"); out.push('\n'); }
    var adapter = dap::Config {};
    dap::configure(adapter, lang.name, tree);
    probe("debug adapter", adapter.program, out, color, adapter.name.len > 0);
    probe("formatter", lang.formatter, out, color, lsp::language_option(tree, lang.name, "formatter") >= 0);
    out.append("Tree-sitter parser: ");
    if ts::available(language) { health_item(out, color, "32", "✓"); }
    else { health_item(out, color, "33", "None"); }
    out.push('\n');
    for feature, i in FEATURES {
        format(out, TITLES[i], " queries: ");
        let found = has_query(lang.name, feature);
        health_item(out, color, if found { "32" } else { "31" }, if found { "✓" } else { "✘" });
        out.push('\n');
    }
}

struct HealthTable {
    width: i64,
    tty: bool,
    color: bool,
}

fn column(table: HealthTable, out: u8[>..]&, value: const u8[:], style: const u8[:] = "") {
    let colored = if style == "1" { table.tty } else { table.color && style.len > 0 };
    health_style(out, colored, style);
    // Rust fits a UTF-8 byte prefix if the cut lands on a boundary.
    // The formatting width counts Unicode scalars, including wide glyphs.
    let limit = table.width-2;
    let short = limit >= 0 && value.len >= limit && (value.len == limit || (value[limit] & 0xC0) != 0x80);
    let visible = if short { value[..limit] } else { value };
    out.append(visible);
    var count = 0;
    for b in visible { if (b & 0xC0) != 0x80 { count += 1; } }
    if short { out.append("…"); count += 1; }
    for _ in max(0, table.width-count) { out.push(' '); }
    health_style(out, colored, "");
}

fn program_cell(table: HealthTable, out: u8[>..]&, name: const u8[:], program: const u8[:], configured: bool = false) {
    if !configured && program.len == 0 { column(table, out, "None", "93"); return; }
    var executable: u8[>..] = [];
    var value: u8[>..] = [];
    let found = proc::which(program, executable);
    format(value, if found { "✓ " } else { "✘ " }, name);
    column(table, out, value, if found { "92" } else { "91" });
}

fn table_row(table: HealthTable, id: i64, tree: const toml::Tree&, out: u8[>..]&) {
    let lang = syntax::language(id);
    column(table, out, lang.name);
    var names: u8[>..] = [];
    var more: u8[>..] = [];
    lsp::server_names(tree, lang.name, names);
    var first = true;
    var at = 0;
    while at < names.len {
        let name = token_list::next(names, at);
        var plan = lsp::ServerConfig {};
        lsp::configure(tree, name, plan);
        if plan.program.len == 0 && langconfig::server(tree, name) < 0 { continue; }
        if first { program_cell(table, out, name, plan.program, true); first = false; }
        else {
            column(table, more, "");
            program_cell(table, more, name, plan.program, true);
            more.push('\n');
        }
    }
    if first { column(table, out, "None", "93"); }
    var adapter = dap::Config {};
    dap::configure(adapter, lang.name, tree);
    program_cell(table, out, adapter.program, adapter.program, adapter.name.len > 0);
    program_cell(table, out, lang.formatter, lang.formatter, lsp::language_option(tree, lang.name, "formatter") >= 0);
    for feature in FEATURES {
        let found = has_query(lang.name, feature);
        column(table, out, if found { "✓" } else { "✘" }, if found { "92" } else { "91" });
    }
    out.push('\n');
    out.append(more);
}

fn included(plan: const grammar::Plan&, name: const u8[:]) -> bool {
    if !grammar::selected(plan, name, "") { return false; }
    if plan.only { return true; }
    // With "except", Helix constructs the complement from grammar IDs.
    for &source in plan.grammars { if source.name == name { return true; } }
    return false;
}

fn languages(tree: const toml::Tree&, all: bool, out: u8[>..]&) {
    var size: u8[8] = [0;8];
    let tty = unix::hx_tty(size[..], 1, 0x5413) == 0;
    let cols = if tty { path::number(size, 2, 2) } else { 80 };
    let table = HealthTable { width: cols/(4+FEATURES.len), tty: tty, color: tty && health_colors() };
    for name in ["Language", "Language servers", "Debug adapter", "Formatter"] { column(table, out, name, "1"); }
    for name in TITLES { column(table, out, name, "1"); }
    out.push('\n');
    var plan = grammar::Plan {};
    var ignored: u8[>..] = [];
    let filtered = !all && grammar::settings(plan, ignored) && (plan.only || plan.selection.len > 0);
    var ids: i64[>..] = [];
    for i in syntax::language_count() {
        if !filtered || included(plan, syntax::language_name(i)) { ids.push(i); }
    }
    sort(ids) { a, b => compare(syntax::language_name(a), syntax::language_name(b)) < 0 };
    for id in ids { table_row(table, id, tree, out); }
    if filtered {
        out.append("\nThis list is filtered according to the 'use-grammars' option in languages.toml file.\n");
        out.append("To see the full list, use the '--health all' or '--health all-languages' option.\n");
    }
}

fn general(cfg: const editor::Config&, out: u8[>..]&) {
    var lang_file: u8[>..] = [];
    config::user_dir(lang_file);
    lang_file.append("/languages.toml");
    format(out, "Config file: ", if path::metadata(cfg.config_file).exists { cfg.config_file[..] } else { "default" }, "\n");
    format(out, "Language file: ", if path::metadata(lang_file).exists { lang_file[..] } else { "default" }, "\n");
    format(out, "Log file: ", cfg.log_file, "\nRuntime directories: ");
    for &entry in runtime::roots() { format(out, entry.path, ";"); }
    out.append("embedded\n");
    let color = health_colors();
    for &entry in runtime::roots() { runtime_health(entry.path, color, out); }
}

fn runtime_health(root: const u8[:], color: bool, out: u8[>..]&) {
    var link: u8[4096] = [0;4096];
    let len = unix::hx_readlink(root, link[..]);
    if len > 0 && len <= link.len {
        health_style(out, color, "33");
        format(out, "Runtime directory ", root, " is symlinked to: ", link[..len]);
        health_style(out, color, "");
        out.push('\n');
    }
    let meta = path::metadata(root);
    let exists = meta.exists;
    var target: u8[>..] = [];
    if !exists || (path::directory(meta) && path::resolve_target(root, target) && disk::empty_directory(target, meta)) {
        health_style(out, color, "33");
        format(out, if exists { "Runtime directory is empty: " } else { "Runtime directory does not exist: " }, root);
        health_style(out, color, "");
        out.push('\n');
    }
}

// Config::load_default. Without a global file the workspace's own is ignored.
fn load_default(file: const u8[:], config: editor::Config&, err: u8[>..]&) -> bool {
    if !path::metadata(file).exists { return true; }
    var src: u8[>..] = [];
    if !path::read_text(file, src, err) { return false; }
    if !config::load(config, src, err) { return false; }
    var cwd: u8[>..] = [];
    var root: u8[>..] = [];
    if !path::working_dir(cwd) { return true; }
    path::workspace(cwd, root);
    var project = trust::Files { want_config: true, .. };
    let state = trust::settings_status(root, project);
    let local, _ = trust::allowed(config, root, state);
    if local && state != trust::Status.Trusted { trust::read_implicit(root, project); }
    if !local || project.config.len == 0 { return true; }
    config::load_workspace(config, src, project.config, err)
}

fn check_clipboard(cfg: const editor::Config&, out: u8[>..]&) {
    var err: u8[>..] = [];
    var config = editor::Config {};
    if !load_default(cfg.config_file, config, err) {
        health_item(out, health_colors(), "31", "Configuration file malformed");
        format(out, "\n", err, "\n");
        return;
    }
    clipboard::install(config.clipboard, config.clipboard_data);
    if clipboard::provider() == clipboard::Provider.None {
        let color = health_colors();
        health_item(out, color, "31", "System clipboard provider: Not installed");
        out.append("\n    ");
        health_item(out, color, "31", "For troubleshooting system clipboard issues, refer");
        out.append("\n    ");
        health_item(out, true, if color { "31;4" } else { "4" },
                    "https://github.com/helix-editor/helix/wiki/Troubleshooting#copypaste-fromto-system-clipboard-not-working");
    } else {
        out.append("System clipboard provider: ");
        clipboard::describe(out);
    }
    out.push('\n');
}

fn health(cfg: const editor::Config&, category: const u8[:], strict: bool = false) -> i32 {
    var out: u8[>..] = [];
    let summary = category.len == 0 || category == "all";
    if summary { general(cfg, out); }
    if category == "clipboard" || summary { check_clipboard(cfg, out); }
    if summary { out.push('\n'); }
    if category != "clipboard" {
        var tree = toml::Tree {};
        var profiles = syntax::Profiles {};
        var err: u8[>..] = [];
        // helix-term uses fully_trusted() for this read-only report.
        // Explicit exclusions still win. Look up configured executables
        // without invoking them. The filter for installed grammars has
        // its own trust check in grammar::settings.
        var cwd: u8[>..] = [];
        var root: u8[>..] = [];
        if path::working_dir(cwd) { path::workspace(cwd, root); }
        let local = root.len > 0 && trust::status(root) != trust::Status.Excluded;
        if !langconfig::read(tree, cwd, "", local, err) || !langconfig::validate(tree, err, false) ||
           !syntax::load_profiles(profiles, tree, err) {
            let color = health_colors();
            write_stdout(out);
            out.clear();
            var note: u8[>..] = [];
            health_item(note, color, "31", "Error parsing user language config");
            format(note, ": ", err, "\n");
            if !strict {
                health_item(note, color, "33", "Using default language config");
                note.push('\n');
            }
            write_stderr(note);
            if strict { return 1; }
            tree.entries.clear();
            tree.data.clear();
        } else {
            syntax::install_profiles(profiles);
        }
        if summary || category == "languages" || category == "all-languages" {
            languages(tree, category == "all" || category == "all-languages", out);
        } else { language_status(category, tree, out); }
    }
    write_stdout(out);
    return 0;
}
