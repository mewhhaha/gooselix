// helix-term/src/health.rs
namespace cli;
import os;
import core.syntax;
import core.syntax.languages;
import core.syntax.transport;
import loader.grammar;
import lsp.registry;
import lsp.config;
import platform.process;
import term.settings;
import term.config;
import view.clipboard;

fn binary_status(program: const u8[:], out: u8[>..]&) {
    if program.len == 0 { out.append("-"); return; }
    var executable: u8[>..] = [];
    if proc::which(program,executable) { out.append(executable); }
    else { format(out,program," (not found)"); }
}

fn language_status(id: i64, root: const u8[:], settings: const u8[:], out: u8[>..]&) {
    let lang = syntax::language(id);
    out.append(lang.name);
    out.push('\t');
    var names: u8[>..] = [];
    lsp::server_names(settings,lang.name,names);
    var first = true;
    for name in split(names,0) {
        if name.len == 0 { continue; }
        if !first { out.append(", "); }
        first = false;
        var plan = lsp::ServerConfig {};
        lsp::configure(settings,name,plan);
        binary_status(plan.program,out);
    }
    if first { out.append("-"); }
    out.push('\t');
    binary_status(lang.formatter,out);
    out.push('\t');
    var file: u8[>..] = [];
    format(file,root,"/grammars/",lang.grammar,".so");
    if file_exists(file) && ts::installed() { out.append("installed"); }
    else { out.append("not installed"); }
    out.push('\n');
}

fn health(cfg: const editor::Config&, category: const u8[:]) -> i32 {
    var out: u8[>..] = [];
    var root: u8[>..] = [];
    let _ = grammar::runtime(root);
    let all = category.len == 0 || category == "all";
    if all {
        format(out,"Config file: ",cfg.config_file,"\nLog file: ",cfg.log_file,"\n");
        format(out,"Runtime directory: ",root,"\n");
        out.append("Default themes, language settings and queries are embedded.\n");
    }
    if category == "clipboard" || all {
        var src: u8[>..] = [];
        var err: u8[>..] = [];
        var config = editor::Config {};
        if file_exists(cfg.config_file) && read_file(cfg.config_file,src) && config::load(config,src,err) {
            clipboard::install(config.clipboard,config.clipboard_data);
        }
        out.append("Clipboard provider: ");
        clipboard::describe(out);
        out.push('\n');
    }
    if category != "clipboard" {
        var user: u8[>..] = [];
        lsp::user_languages(user);
        var profiles = syntax::Profiles {};
        var err: u8[>..] = [];
        if !syntax::load_profiles(profiles,user,err) {
            write_stderr(err);
            write_stderr("\n");
            return 1;
        }
        syntax::install_profiles(profiles);
        out.append("Language\tLanguage servers\tFormatter\tTree-sitter\n");
        if all || category == "languages" || category == "all-languages" {
            for id in syntax::language_count() { language_status(id,root,user,out); }
        } else {
            let id = syntax::language_id(category);
            if id < 0 {
                write_stderr("Unknown language: ");
                write_stderr(category);
                write_stderr("\n");
                return 1;
            }
            language_status(id,root,user,out);
        }
    }
    write_stdout(out);
    return 0;
}
