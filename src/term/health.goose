// helix-term/src/health.rs. Report resolved commands and query files for
// the same merged language profiles used by the editor.
namespace cli;
import os;
import core.chars;
import core.graphemes;
import core.syntax;
import core.syntax.languages;
import core.syntax.query;
import core.syntax.transport;
import dap.config;
import loader.grammar;
import lsp.registry;
import lsp.config;
import loader.toml_tree;
import loader.language_config;
import platform.linux;
import platform.process;
import stdx.path;
import term.settings;
import term.config;
import term.config.load;
import tui.text;
import view.clipboard;

let FEATURES = ["highlights","textobjects","indents","tags","rainbows"];
let TITLES = ["Highlight","Textobject","Indent","Tags","Rainbow"];

fn has_query(language: const u8[:], kind: const u8[:]) -> bool {
    var query: u8[>..] = [];
    ts::load_query(language,kind,query);
    return query.len > 0;
}

fn binary_status(name: const u8[:], program: const u8[:], out: u8[>..]&) {
    var executable: u8[>..] = [];
    let found = proc::which(program,executable);
    out.append(if found { "  ✓ " } else { "  ✘ " });
    if name.len > 0 { format(out,name,": "); }
    if found { out.append(executable); }
    else { format(out,"'",program,"' not found in $PATH"); }
    out.push('\n');
}

fn probe(kind: const u8[:], program: const u8[:], out: u8[>..]&, configured: bool = false) {
    format(out,"Configured ",kind,":");
    if !configured && program.len == 0 { out.append(" None\n"); return; }
    out.push('\n');
    binary_status("",program,out);
}

fn language_status(language: const u8[:], settings: const u8[:], tree: const toml::Tree&, out: u8[>..]&) {
    let id = syntax::language_id(language);
    if id < 0 {
        format(out,"Language '",language,"' not found\n");
        var first = true;
        for i in syntax::language_count() {
            let name = syntax::language_name(i);
            if name.len == 0 || language.len == 0 || hx::char_at(name,0) != hx::char_at(language,0) { continue; }
            out.append(if first { "Did you mean one of these: " } else { ", " });
            out.append(name);
            first = false;
        }
        if !first { out.append(" ?\n"); }
        return;
    }
    let lang = syntax::language(id);
    var names: u8[>..] = [];
    lsp::server_names(settings,lang.name,names);
    out.append("Configured language servers:");
    var first = true;
    for name in split(names,0) {
        if name.len == 0 { continue; }
        var plan = lsp::ServerConfig {};
        lsp::configure(settings,name,plan);
        if plan.program.len == 0 { continue; }
        if first { out.push('\n'); first = false; }
        binary_status(name,plan.program,out);
    }
    if first { out.append(" None\n"); }
    var adapter = dap::Config {};
    dap::configure(adapter,lang.name,tree);
    probe("debug adapter",adapter.program,out,adapter.name.len > 0);
    probe("formatter",lang.formatter,out);
    format(out,"Tree-sitter parser: ",if ts::available(language) { "✓" } else { "None" },"\n");
    for feature,i in FEATURES {
        format(out,TITLES[i]," queries: ",if has_query(lang.name,feature) { "✓" } else { "✘" },"\n");
    }
}

struct HealthTable {
    width: i64,
    color: bool,
}

fn column(table: HealthTable, out: u8[>..]&, value: const u8[:], style: const u8[:] = "") {
    if table.color && style.len > 0 { format(out,"\x1b[",style,"m"); }
    let limit = table.width-2;
    var clipped: u8[>..] = [];
    if value.len >= limit && (value.len == limit || (value[limit] & 0xC0) != 0x80) {
        clipped.append(value[..limit]);
        clipped.append("…");
    } else { clipped.append(value); }
    out.append(clipped);
    for _ in max(0,table.width-tui::text_width(clipped)) { out.push(' '); }
    if table.color && style.len > 0 { out.append("\x1b[0m"); }
}

fn program_cell(table: HealthTable, out: u8[>..]&, name: const u8[:], program: const u8[:], configured: bool = false) {
    if !configured && program.len == 0 { column(table,out,"None","93"); return; }
    var executable: u8[>..] = [];
    var value: u8[>..] = [];
    let found = proc::which(program,executable);
    format(value,if found { "✓ " } else { "✘ " },name);
    column(table,out,value,if found { "92" } else { "91" });
}

fn table_row(table: HealthTable, id: i64, user: const u8[:], tree: const toml::Tree&, out: u8[>..]&) {
    let lang = syntax::language(id);
    column(table,out,lang.name);
    var names: u8[>..] = [];
    var more: u8[>..] = [];
    lsp::server_names(user,lang.name,names);
    var first = true;
    for name in split(names,0) {
        if name.len == 0 { continue; }
        var plan = lsp::ServerConfig {};
        lsp::configure(user,name,plan);
        if plan.program.len == 0 { continue; }
        if first { program_cell(table,out,name,plan.program); first = false; }
        else {
            column(table,more,"");
            program_cell(table,more,name,plan.program);
            more.push('\n');
        }
    }
    if first { column(table,out,"None","93"); }
    var adapter = dap::Config {};
    dap::configure(adapter,lang.name,tree);
    program_cell(table,out,adapter.program,adapter.program,adapter.name.len > 0);
    program_cell(table,out,lang.formatter,lang.formatter);
    for feature in FEATURES {
        let found = has_query(lang.name,feature);
        column(table,out,if found { "✓" } else { "✘" },if found { "92" } else { "91" });
    }
    out.push('\n');
    out.append(more);
}

fn included(plan: const grammar::Plan&, name: const u8[:]) -> bool {
    if !grammar::selected(plan,name,"") { return false; }
    if plan.only { return true; }
    // With "except", Helix constructs the complement from grammar IDs.
    for &source in plan.grammars { if source.name == name { return true; } }
    return false;
}

fn languages(user: const u8[:], tree: const toml::Tree&, all: bool, out: u8[>..]&) {
    var size: u8[8] = [0;8];
    let color = unix::hx_tty(size[..],1,0x5413) == 0;
    let cols = if color { path::number(size,2,2) } else { 80 };
    let table = HealthTable { width:max(5,cols/(4+FEATURES.len)),color:color };
    for name in ["Language","Language servers","Debug adapter","Formatter"] { column(table,out,name,"1"); }
    for name in TITLES { column(table,out,name,"1"); }
    out.push('\n');
    var plan = grammar::Plan {};
    let filtered = !all && grammar::settings(plan) && (plan.only || plan.selection.len > 0);
    var ids: i64[>..] = [];
    for i in syntax::language_count() {
        if !filtered || included(plan,syntax::language_name(i)) { ids.push(i); }
    }
    sort(ids) { a,b => compare(syntax::language_name(a),syntax::language_name(b)) < 0 };
    for id in ids { table_row(table,id,user,tree,out); }
    if filtered {
        out.append("\nThis list is filtered according to the 'use-grammars' option in languages.toml file.\n");
        out.append("To see the full list, use the '--health all' or '--health all-languages' option.\n");
    }
}

fn general(cfg: const editor::Config&, out: u8[>..]&) {
    var root: u8[>..] = [];
    var lang_file: u8[>..] = [];
    let _ = grammar::runtime(root);
    config::user_dir(lang_file);
    lang_file.append("/languages.toml");
    format(out,"Config file: ",if file_exists(cfg.config_file) { cfg.config_file[..] } else { "default" },"\n");
    format(out,"Language file: ",if file_exists(lang_file) { lang_file[..] } else { "default" },"\n");
    format(out,"Log file: ",cfg.log_file,"\nRuntime directories: ",root,";embedded\n");
    if !is_dir(root) { format(out,"Runtime directory does not exist: ",root,"\n"); }
    else {
        var entries: u8[>..] = [];
        if list_dir(root,entries) && entries.len == 0 { format(out,"Runtime directory is empty: ",root,"\n"); }
    }
}

fn check_clipboard(cfg: const editor::Config&, out: u8[>..]&) {
    var src: u8[>..] = [];
    var err: u8[>..] = [];
    var config = editor::Config {};
    if file_exists(cfg.config_file) {
        if !read_file(cfg.config_file,src) || !config::load(config,src,err) {
            format(out,"Configuration file malformed\n",err,"\n");
            return;
        }
        clipboard::install(config.clipboard,config.clipboard_data);
    }
    out.append("System clipboard provider: ");
    if clipboard::provider() == "none" {
        out.append("Not installed\n    For troubleshooting system clipboard issues, refer\n");
        out.append("    https://github.com/helix-editor/helix/wiki/Troubleshooting#copypaste-fromto-system-clipboard-not-working");
    } else { clipboard::describe(out); }
    out.push('\n');
}

fn health(cfg: const editor::Config&, category: const u8[:], strict: bool = false) -> i32 {
    var out: u8[>..] = [];
    let summary = category.len == 0 || category == "all";
    if summary { general(cfg,out); }
    if category == "clipboard" || summary { check_clipboard(cfg,out); }
    if summary { out.push('\n'); }
    if category != "clipboard" {
        var user: u8[>..] = [];
        var tree = toml::Tree {};
        var profiles = syntax::Profiles {};
        var err: u8[>..] = [];
        if !langconfig::read(tree,"","",false,err) || !syntax::load_profiles(profiles,tree,err) {
            write_stderr("Error parsing user language config\n");
            write_stderr(err);
            write_stderr("\n");
            if strict { return 1; }
            write_stderr("Using default language config\n");
            tree.entries.clear();
            tree.data.clear();
        } else {
            syntax::install_profiles(profiles);
            lsp::user_languages(user);
        }
        if summary || category == "languages" || category == "all-languages" {
            languages(user,tree,category == "all" || category == "all-languages",out);
        } else { language_status(category,user,tree,out); }
    }
    write_stdout(out);
    return 0;
}
