import os;
import binary;
import loader.walk;
import loader.workspace_trust;
import loader.ignore;
import loader.editorconfig;
import core.editor_config;
import term.settings;
import stdx.path;

// Compare policy decisions against build_trusted_globs, independently
// of the on-disk grant for each path.
fn trust_globs(input: const u8[:], out: u8[>..]&) {
    let end = find(input, "\x1e");
    assert(end >= 0);
    var c = editor::Config {};
    c.trust_level = editor::TrustLevel.None;
    for patterns in split(input[end+1..], 0) {
        c.trusted.clear();
        for ch in patterns { c.trusted.push(if ch == 31 { 0 } else { ch }); }
        for root in split(input[..end], 0) {
            let local, servers = trust::allowed(c, root, trust::Status.Untrusted);
            assert(local == servers);
            let config, allowed = trust::allowed(c, root, trust::Status.Excluded);
            assert(!config && !allowed);
            out.push(if local { '1' } else { '0' });
        }
    }
}

// Read and write trust files in separate processes to exercise the
// on-disk records shared with helix-loader.
fn trust_records(command: const u8[:], out: u8[>..]&) {
    var input: u8[>..] = [];
    read_stdin(input);
    if command == "globs" { trust_globs(input, out); return; }
    var files = trust::Files { want_config: command == "both", want_languages: true, .. };
    for root in split(input, 0) {
        if root.len == 0 { continue; }
        if command == "both" || command == "languages" {
            let _ = trust::snapshot_status(root, files);
            binary::write_u64le(out, files.config.len as u64);
            out.append(files.config);
            binary::write_u64le(out, files.languages.len as u64);
            out.append(files.languages);
            continue;
        }
        let change = if command == "workspace-trust" { trust::Change.Trust }
                     else if command == "workspace-untrust" { trust::Change.Forget } else { trust::Change.Exclude };
        if command != "status" && !trust::change(root, change) {
            out.append("Error\n");
            continue;
        }
        let status = trust::status(root);
        if status == trust::Status.Trusted { out.append("Trusted\n"); }
        else if status == trust::Status.Untrusted { out.append("Untrusted\n"); }
        else if status == trust::Status.Excluded { out.append("Excluded\n"); }
        else { out.append("Stale\n"); }
    }
}

fn settings(out: u8[>..]&) {
    var input: u8[>..] = [];
    read_stdin(input);
    for filename in split(input, 0) {
        if filename.len == 0 { continue; }
        let s = ec::lookup(filename);
        let name = if s.charset < 0 { "-" } else { ec::charset(s) };
        format(out, s.indent, " ", s.tab_width, " ", s.line_ending, " ", name, " ",
               s.trim_trailing, " ", s.insert_final_newline, " ", s.text_width, "\n");
    }
}

fn main() {
    let av = args();
    if av.len < 2 { print("Run tests/core_walk.py to prepare the temporary workspace"); return; }
    let root = av[1];
    let mode = if av.len > 2 { av[2] } else { "files" };
    var cfg = editor::Config {};
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    if mode == "trust" { trust_records(av[3], out); }
    else if mode == "settings" { settings(out); }
    else if mode == "config" {
        let s = ec::lookup(root);
        format(out, s.indent, "|", s.tab_width, "|", max(s.text_width, 0), "|", s.trim_trailing, "|",
               s.insert_final_newline, "|", ec::charset(s));
    } else if mode == "entries" {
        assert(walk::entries(root, cfg, out, err));
        var stream: u8[>..] = [];
        assert(walk::begin_files(root, cfg, err, false, true));
        assert(walk::next_files(stream, 1) && stream.len == 0);
        walk::cancel_files();
        assert(!walk::next_files(stream, -1) && stream.len == 0);
        assert(walk::begin_files(root, cfg, err, false, true));
        cfg.explorer.flatten = !cfg.explorer.flatten;
        cfg.explorer.hidden = !cfg.explorer.hidden;
        var attempts = 0;
        while walk::next_files(stream, clock_ns()+2500) {
            attempts += 1;
            assert(attempts < 100000);
            assert(stream.len == 0 || stream[stream.len-1] != 0);
        }
        assert(stream == out);
        assert(!walk::next_files(stream, -1) && stream == out);
    } else if mode == "search" {
        assert(walk::begin_files(root, cfg, err, true));
        assert(!walk::next_files(out, -1));
    } else if mode == "complete" {
        let opts = walk::Options { explorer: true, depth: 1, all_files: true, .. };
        assert(walk::enumerate(root, opts, out, err));
    } else if mode == "incremental" {
        assert(walk::begin_files(root, cfg, err));
        assert(walk::next_files(out, clock_ns()));
        assert(out.len == 0);
        walk::cancel_files();
        assert(!walk::next_files(out, clock_ns()+1000000));
        assert(out.len == 0);
        assert(walk::begin_files(root, cfg, err));
        assert(!walk::begin_files("", cfg, err));
        assert(err.len > 0);
        assert(!walk::next_files(out, clock_ns()+1000000));
        err.clear();
        assert(walk::begin_files(root, cfg, err));
        cfg.files.hidden = false;
        cfg.files.ignore = false;
        cfg.files.git_ignore = false;
        cfg.files.depth = 1;
        var explorer: u8[>..] = [];
        assert(walk::entries(root, cfg, explorer, err));
        var complete: u8[>..] = [];
        assert(walk::files(root, cfg, complete, err));
        var attempts = 0;
        while walk::next_files(out, clock_ns()+2500) {
            attempts += 1;
            assert(attempts < 100000);
            assert(out.len == 0 || out[out.len-1] != 0);
        }
        assert(attempts > 0);
        assert(!walk::next_files(out, clock_ns()+1000000));
        cfg.files.depth = 0;
        assert(walk::begin_files(root, cfg, err));
        assert(!walk::next_files(out, clock_ns()+1000000));
    } else {
        if mode == "noignore" { cfg.files.git_ignore = false; cfg.files.ignore = false; cfg.files.hidden = false; }
        if mode == "show" { cfg.files.hidden = false; }
        if mode == "globalonly" { cfg.files.git_ignore = false; cfg.files.git_exclude = false; }
        if mode == "gitonly" { cfg.files.ignore = false; cfg.files.git_global = false; cfg.files.git_exclude = false; }
        if mode == "depth" { cfg.files.depth = 1; }
        if mode == "links" { cfg.files.dedup = false; }
        if mode == "parents" { cfg.files.parents = false; }
        if mode == "nofollow" { cfg.files.follow = false; }
        assert(walk::files(root, cfg, out, err));
    }
    if mode != "trust" && (av.len < 4 || av[3] != "raw") {
        for &ch in out { if ch == 0 { ch = '\n'; } }
    }
    write_stdout(out);
}
