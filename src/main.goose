// helix-term/src/main.rs. One entry point for the interactive editor and
// the headless driver, compiled to WebAssembly and linked by wtime-aot.
import term.logging;
import os;
import version;
import term.ui.preview;
import core.history;
import loader.grammar_build;
import term.application;
import term.args;
import term.config;
import term.configuration;
import term.health;
import term.review;
import stdx.path;
import term.settings;
import term.startup;
import term.state;
import term.terminal;
import view.editor;
import view.register;

let USAGE: const u8[:] = embed_file("term/usage.txt");

fn report(msg: const u8[:]) -> i32 {
    write_stderr("gooselix: ");
    write_stderr(msg);
    write_stderr("\n");
    return 1;
}

fn show_version() -> i32 {
    var banner: u8[>..] = [];
    format(banner, "gooselix ", version::NUMBER, " (Helix ", version::HELIX, ", ", version::COMMIT, ")\n");
    write_stdout(banner);
    return 0;
}

fn edit(a: const cli::Args&) -> i32 {
    var cfg = editor::Config {};
    config::paths(cfg, a.config_file, a.log_file, a.config_given, a.log_given);
    // Also --help and --version leave these directories behind.
    let _ = path::mkdir_all(path::parent(cfg.config_file));
    let _ = path::mkdir_all(path::parent(cfg.log_file));
    if a.help { write_stdout(USAGE); return 0; }
    if a.version { return show_version(); }
    if a.health { return cli::health(cfg, a.category, a.strict); }
    if a.grammar.len > 0 {
        var problem: u8[>..] = [];
        return if grammar::run(a.grammar, "", a.strict, problem) { 0 } else { report(problem) };
    }
    if !hxlog::init(cfg.log_file, a.verbose) && (a.log_given || a.verbose > 0) {
        return report("Failed to initialize logging");
    }
    defer { hxlog::close(); }
    if a.working_dir.len > 0 {
        if path::set_working_dir(a.working_dir) < 0 { return report("Could not change working directory"); }
    } else if a.files.len > 0 && path::directory(a.files[0].path) {
        if path::set_working_dir(a.files[0].path) < 0 { return report("Could not enter directory"); }
    }
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config:cfg, history:history, registers:registers, strict:a.strict, headless:a.headless, .. };
    editor::init(e);
    let code = session(e, a);
    editor::stop(e);
    hxlog::record(hxlog::INFO, "helix_term", "Session ended");
    return code;
}

fn session(e: editor::Editor&, a: const cli::Args&) -> i32 {
    hxlog::record(hxlog::INFO, "helix_term", "Starting Gooselix");
    hxlog::record(hxlog::DEBUG, "helix_term::application", "Working directory ", e.cwd);
    if !editor::configure(e) {
        if a.strict || e.quit { return report(e.status); }
    }
    if !editor::startup(e, a) { return report(e.status); }
    if a.headless {
        if !editor::run_keys(e, a.keys) { e.exit_code = 1; }
        if a.json {
            var out: u8[>..] = [];
            editor::snapshot_json(e, out, true);
            write_stdout(out);
        } else {
            if e.error { let _ = report(e.status); }
            write_stdout(editor::active_text(e));
        }
    } else if !editor::interactive(e) { return report(e.status); }
    return e.exit_code;
}

fn run() -> i32 {
    let argv = command_line();
    if argv.len == 2 && argv[1] == "--gooselix-preview-worker" { return pick::preview_worker(); }
    // A real file named "review" remains editable unless a subcommand follows.
    if argv.len > 1 && argv[1] == "review" &&
        ((argv.len > 2 && review::is_subcommand(argv[2])) || !path::metadata("review").exists) {
        return review::run(argv[2..]);
    }
    var opts = cli::Args {};
    if !cli::parse(opts, argv) { return report(opts.error); }
    pick::enable_preview_worker();
    return edit(opts);
}

fn main() {
    let code = run();
    if code != 0 { exit(code); }
}
