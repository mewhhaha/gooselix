// helix-term/src/commands/typed.rs::complete_command_line and ui::completers.
// Parse incomplete tokens without expanding a register, executing a shell
// command, or mutating the document.
namespace editor;
import os;
import dap.parameters;
import core.chars;
import core.command_line;
import core.fuzzy;
import core.graphemes;
import core.line_ending;
import core.syntax;
import loader.ignore;
import loader.walk;
import lsp.commands;
import stdx.path;
import stdx.token_list;
import stdx.directory;
import stdx.remove;
import platform.linux;
import view.document;
import view.encoding;
import view.editor;
import view.expansion;
import view.register;
import view.theme;
import term.keymap;
import term.commands.flags;
import term.commands.registry;
import view.setting_names;
import term.commands.signature;
import term.ui.line;

struct Suggestion { a: i64, b: i64, score: i64, style: walk::EntryKind }

fn register_options(e: const Editor&, out: u8[>..]&, preview: bool, writable: bool = false) {
    for entry in e.registers.list {
        if entry.items.start == entry.items.end || entry.name == '*' || entry.name == '+' { continue; }
        if out.len > 0 { out.push('\n'); }
        push_utf8(out, entry.name);
        if preview {
            var values = reg::Values {};
            reg::saved(e.registers, entry.name, values, 1);
            let value = reg::get(values, 0);
            let end = hx::line_end(value, 0);
            format(out, " ", if value.len == 0 { "<empty>" } else { value[..end] });
        }
    }
    for item in ["_ <empty>", "# <selection indices>", ". <selection contents>", "% <document path>",
                 "+ <system clipboard>", "* <primary clipboard>"] {
        if writable && (item[0]=='%' || item[0]=='#' || item[0]=='.') { continue; }
        line::add(out, if preview { item } else { item[..1] });
    }
}

var programs: u8[>..] = [];
var program_dirs: u8[>..] = [];

fn program_names(out: u8[>..]&) {
    var dirs: u8[>..] = [];
    if !env("PATH", dirs) { return; }
    if program_dirs != dirs {
        programs.clear();
        var names = disk::DirectoryNames {};
        let room = unix::document_limit();
        // Keep regular files and links just like ui::completers::program.
        // Query the directory descriptor only for filesystems without d_type.
        fn offer(fd: i64, file: const u8[:], kind: u8) -> bool {
            var take = kind == disk::DT_REG || kind == disk::DT_LNK;
            if kind == disk::DT_UNKNOWN {
                let mode = path::metadata_at(fd, file).mode & 0xF000;
                take = mode == 0x8000 || mode == 0xA000;
            }
            !take || !hx::valid_utf8(file) || disk::remember_name(names, file, room)
        }
        var target: u8[>..] = [];
        for dir in split(dirs, ':') {
            target.clear();
            if dir.len == 0 || !path::resolve_target(dir, target) { continue; }
            let _ = disk::every_entry_at(target, path::metadata(target)) { fd, file, kind =>
                offer(fd, file, kind)
            };
        }
        disk::sorted_names(names, programs, true);
        program_dirs.clear();
        program_dirs.append(dirs);
    }
    out.append(programs);
}

fn file_names(e: const Editor&, part: const u8[:], directory: bool, out: u8[>..]&,
              styles: walk::EntryKind[>..]&, home_name: u8[>..]&) -> i64 {
    if part == "~" {
        // A bare '~' matches the expanded basename against absolute
        // paths. Typing '~/' instead completes children of the home.
        var home: u8[>..] = [];
        path::expand_tilde(part, home);
        while home.len > 1 && home[home.len-1] == '/' { home.pop(); }
        home_name.append(path::basename(home));
        let parent = if home_name.len == 0 { e.cwd[..] } else { path::parent(home) };
        walk::completion_names(parent, directory, out, styles, true);
        return 0;
    }
    let slash = path::last_separator(part, '/')+1;
    var dir: u8[>..] = [];
    if slash == 0 { dir.append(e.cwd); } else { path::expand_tilde(part[..slash], dir); }
    walk::completion_names(dir, directory, out, styles);
    // Path::file_name returns None for a trailing parent component.
    return if part[slash..] == ".." { part.len } else { slash };
}

fn finish_option(e: Editor&, offset: i64) {
    let n = e.prompt_ends.len;
    let start = if n == 0 { 0 } else { e.prompt_ends[n-1]+1 };
    e.prompt_width = max(e.prompt_width, e.prompt_options.len-start);
    e.prompt_ends.push(e.prompt_options.len);
    e.prompt_offsets.push(offset);
}

// The typed form of an argument also holds backslashes and doubled quotes.
// Find where the part after `from` bytes of its content starts there.
fn typed_offset(typed: const u8[:], content: const u8[:], from: i64) -> i64 {
    var at = 0;
    var read = 0;
    while read < from && at < typed.len {
        if typed[at] == content[read] { read += 1; }
        at += 1;
    }
    at
}

// Stable ordering on a single fuzzy atom mirrors nucleo::Atom::match_list.
// Use literal punctuation here. Picker-specific query syntax is not active.
fn offer_names(e: Editor&, names: const u8[:], token: const u8[:], offset: i64, from: i64,
               kind: cmdline::TokenKind, paths: bool = false, flags: bool = false,
               styles: const walk::EntryKind[:] = [], home_name: const u8[:] = "",
               separator: u8 = '\n') {
    let query = if paths && token == "~" { home_name } else { token[from..] };
    var m = fuzzy::Matcher {};
    fuzzy::parse(m, query, paths, false);
    var matches: Suggestion[>..] = [];
    var a = 0;
    var row = 0;
    // Files can contain newlines. Language and server-supplied names
    // can also contain NUL. Keep the token boundaries through ranking
    // and use prompt_ends for the completed argument.
    for name in split(names, separator) {
        let score = if query.len == 0 { 0 } else { fuzzy::score(m, name) };
        if name.len > 0 && score >= 0 {
            let style = if row < styles.len { styles[row] } else { walk::EntryKind.File };
            matches.push(Suggestion { a:a, b:a+name.len, score:score, style:style });
        }
        a += name.len+1;
        row += 1;
    }
    if query.len > 0 {
        sort(matches) { x, y => x.score > y.score || (x.score == y.score && x.a < y.a) };
    } else if styles.len > 0 {
        // Buffers keep the order of their documents.
        sort(matches) { x, y => compare(names[x.a..x.b], names[y.a..y.b]) < 0 };
    }
    let start = min(offset, e.prompt_original.len);
    let replaced = offset+typed_offset(e.prompt_original[start..], token, from);
    for hit in matches {
        let name = names[hit.a..hit.b];
        var base = replaced;
        if e.prompt_options.len > 0 { e.prompt_options.push('\n'); }
        if flags {
            base = offset;
            format(e.prompt_options, "--", name);
        } else if kind == cmdline::TokenKind.Unquoted &&
                  (contains(name, ' ') || contains(name, '\t') || contains(name, '%') ||
                  (from == 0 && (name[0] == '\'' || name[0] == '"' || name[0] == 96))) {
            base = offset;
            e.prompt_options.push('\'');
            format_replaced(e.prompt_options, token[..from], "'", "''");
            format_replaced(e.prompt_options, name, "'", "''");
            e.prompt_options.push('\'');
        } else if kind == cmdline::TokenKind.Single { format_replaced(e.prompt_options, name, "'", "''"); }
        else if kind == cmdline::TokenKind.Backtick {
            for ch in name { e.prompt_options.push(ch); if ch == 96 { e.prompt_options.push(ch); } }
        } else if kind == cmdline::TokenKind.Expand {
            format_replaced(e.prompt_options, name, "\"", "\"\"");
        } else { e.prompt_options.append(name); }
        finish_option(e, base);
        if styles.len > 0 { e.prompt_styles.push(hit.style); }
    }
}

fn expansions(e: Editor&, kind: cmdline::TokenKind, content: const u8[:], offset: i64) -> bool {
    var names: u8[>..] = [];
    if kind == cmdline::TokenKind.Variable {
        for variable in cmdline::VARIABLES { line::add(names, variable.name); }
    } else if kind == cmdline::TokenKind.Register { register_options(e, names, false); }
    else if kind == cmdline::TokenKind.ExpansionKind { names.append("u\nsh\nreg"); }
    else if kind == cmdline::TokenKind.Unicode { return true; }
    else { return false; }
    offer_names(e, names, content, offset, 0, kind);
    return true;
}

fn complete_expansion(e: Editor&, kind: cmdline::TokenKind, content: const u8[:], offset: i64) -> bool {
    if expansions(e, kind, content, offset) { return true; }
    if kind != cmdline::TokenKind.Expand && kind != cmdline::TokenKind.Shell { return false; }
    var p = 0;
    var atom: u8[>..] = [];
    var err: u8[>..] = [];
    while p < content.len {
        if content[p] != '%' { p += 1; continue; }
        if p+1 < content.len && content[p+1] == '%' { p += 2; continue; }
        atom.clear();
        let tok = cmdline::percent_token(content, p, false, atom, err);
        if !tok.terminated {
            if tok.kind == cmdline::TokenKind.Shell { p = tok.content_start; continue; }
            return expansions(e, tok.kind, atom, offset+tok.content_start);
        }
    }
    return false;
}

// Blanks behind the last name belong to it.
fn last_name(content: const u8[:]) -> i64 {
    var from = 0;
    var pos = 0;
    var arg: u8[>..] = [];
    var err: u8[>..] = [];
    while pos < content.len {
        let t = cmdline::next_token(content, pos, false, false, arg, err);
        if t.kind != cmdline::TokenKind.End { from = t.content_start; }
    }
    from
}

fn buffer_names(e: const Editor&, out: u8[>..]&) {
    for &doc in e.docs {
        if !doc.active { continue; }
        var short: u8[>..] = [];
        if out.len > 0 { out.push(0); }
        encoding::append_lossy(if doc.path.len == 0 { "[scratch]" } else { path::display(doc.path, e.cwd, short) },
                               out);
    }
}

fn suggest_argument(e: Editor&, completer: keys::Completer, kind: cmdline::TokenKind, content: const u8[:],
                    offset: i64) {
    var names: u8[>..] = [];
    match completer {
        None => { return; },
        Filename, Directory, RepeatingFilenames => {
            suggest_files(e, completer, kind, content, offset);
            return;
        },
        Theme => { tui::theme_names(names); },
        Language => {
            for i in syntax::language_count() {
                token_list::add(names, syntax::language_name(syntax::configured_id(i)));
            }
            token_list::add(names, "text");
        },
        Setting => { for row in tui::SETTINGS { line::add(names, row.name); } },
        Buffer => { buffer_names(e, names); },
        Register => { register_options(e, names, false, true); },
        Program => { program_names(names); },
        WorkspaceCommand, ConfiguredServers, ActiveServers => { svc::prompt_names(completer, names); },
    }
    let separator: u8 = match completer {
        Language, WorkspaceCommand, ConfiguredServers, ActiveServers => token_list::END,
        Theme, Buffer, Program => 0,
        _ => '\n',
    };
    offer_names(e, names, content, offset, 0, kind, completer == keys::Completer.Buffer, false, [], "", separator);
}

fn suggest_files(e: Editor&, completer: keys::Completer, kind: cmdline::TokenKind, content: const u8[:],
                 offset: i64) {
    var names: u8[>..] = [];
    var styles: walk::EntryKind[>..] = [];
    var home_name: u8[>..] = [];
    let first = if completer == keys::Completer.RepeatingFilenames { last_name(content) } else { 0 };
    let from = first+file_names(e, content[first..], completer == keys::Completer.Directory, names, styles, home_name);
    offer_names(e, names, content, offset, from, kind, true, false, styles, home_name, 0);
}

fn argument_labels(e: Editor&, spec: const keys::Typable&, input: const u8[:], offset: i64) {
    var pos = 0;
    var n = 0;
    var flags = true;
    var content: u8[>..] = [];
    var err: u8[>..] = [];
    while true {
        let raw = spec.raw_after >= 0 && n >= spec.raw_after;
        let token = cmdline::next_token(input, pos, raw, false, content, err);
        let flag = flags && !raw && starts_with(content, "-");
        if pos >= input.len {
            if token.terminated { return; }
            let at = offset+token.content_start;
            let kind = if token.kind == cmdline::TokenKind.End { cmdline::TokenKind.Unquoted } else { token.kind };
            if complete_expansion(e, kind, content, at) { return; }
            if flag {
                var names: u8[>..] = [];
                for item, i in keys::FLAGS { if accepts_flag(spec, i) { line::add(names, item.name); } }
                var from = 0;
                while from < content.len && content[from]=='-' { from += 1; }
                offer_names(e, names, content, at, from, kind, false, true);
            } else {
                suggest_argument(e, if n == 0 { spec.first } else { spec.rest }, kind, content, at);
            }
            return;
        }
        if content == "--" && flags { flags = false; }
        // Args::push keeps a flag that it does not know as a positional.
        else if !flag || flag_index(spec, content) < 0 { n += 1; }
    }
}

// commands.rs::search_completions. Snapshot the first 200 items when
// entering a prompt, before any preview can change a dynamic register.
fn snapshot_search(e: Editor&) {
    var values = reg::Values {};
    read_register(e, selected_register(e, '/'), values, 200);
    var matches: const u8[:][>..] = [];
    for i in values.items.len { matches.push(reg::get(values, i)); }
    sort(matches) { a, b => compare(a, b) < 0 };
    for &item, i in matches {
        if i > 0 && matches[i-1] == item { continue; }
        let start = e.prompt_original.len;
        e.prompt_original.append(item);
        e.prompt_matches.push(reg::Span { start:start, end:e.prompt_original.len });
    }
}

// Keep each label on one line. Like the line break it replaces, the control
// character takes no cell. Accepting a label inserts its exact bytes.
fn search_options(e: Editor&) {
    for span, i in e.prompt_matches {
        let item = e.prompt_original[span.start..span.end];
        if !starts_with(item, e.prompt) { continue; }
        if e.prompt_offsets.len > 0 { e.prompt_options.push('\n'); }
        format_replaced(e.prompt_options, item, "\n", "\x01");
        finish_option(e, i);
    }
}

// Ctrl-r shows register previews as ordinary whole-line completions. A
// later character resolves the actual register contents in the prompt.
fn register_labels(e: Editor&) {
    e.prompt_dirty = false;
    e.prompt_complete = -1;
    e.prompt_options.clear();
    e.prompt_offsets.clear();
    e.prompt_styles.clear();
    register_options(e, e.prompt_options, true);
    e.prompt_width = line::index_labels(e.prompt_options, e.prompt_ends);
    for _ in e.prompt_ends.len { e.prompt_offsets.push(-1); }
}

fn option_labels(e: Editor&) {
    if !e.prompt_dirty { return; }
    e.prompt_dirty = false;
    e.prompt_complete = -1;
    e.prompt_options.clear();
    e.prompt_offsets.clear();
    e.prompt_ends.clear();
    e.prompt_width = 0;
    e.prompt_styles.clear();
    if searching(e) { search_options(e); return; }
    e.prompt_original.clear();
    e.prompt_original.append(e.prompt);
    var input: u8[>..] = [];
    input.append(e.prompt);
    match e.prompt_kind {
        Command => { command_labels(e, input); },
        Shell => { argument_labels(e, keys::TYPABLE[keys::typed("sh")], input, 0); },
        // DAP parameters are literal text, including embedded whitespace.
        Answer => {
            if e.prompt_kind == PARAMETER {
                suggest_argument(e, dap::parameter_completer(), cmdline::TokenKind.End, input, 0);
            }
        },
        None, Filter, Search => {},
    }
}

fn command_labels(e: Editor&, input: const u8[:]) {
    let command, tail, complete = cmdline::split_command(input);
    if complete {
        var names: u8[>..] = [];
        for item in keys::TYPABLE { line::add(names, item.name); }
        offer_names(e, names, input, 0, 0, cmdline::TokenKind.Unquoted);
        return;
    }
    let id = keys::typed(command);
    if id >= 0 { argument_labels(e, keys::TYPABLE[id], tail, command.len+1); }
}

fn searching(e: const Editor&) -> bool {
    match e.prompt_kind { Search => true, _ => false }
}

fn complete_prompt(e: Editor&, direction: i64) {
    option_labels(e);
    let n = e.prompt_offsets.len;
    if n == 0 { return; }
    if e.prompt_complete < 0 && direction < 0 { e.prompt_complete = 0; }
    e.prompt_complete = (e.prompt_complete+direction+n)%n;
    let offset = e.prompt_offsets[e.prompt_complete];
    e.prompt.clear();
    if offset < 0 { e.prompt.append(line::indexed(e.prompt_options, e.prompt_ends, e.prompt_complete)); }
    else if searching(e) {
        let span = e.prompt_matches[offset];
        e.prompt.append(e.prompt_original[span.start..span.end]);
    } else {
        e.prompt.append(e.prompt_original[..min(e.prompt_original.len, offset)]);
        e.prompt.append(line::indexed(e.prompt_options, e.prompt_ends, e.prompt_complete));
    }
    e.prompt_pos = e.prompt.len;
    if n == 1 && ends_with(e.prompt, "/") && direction > 0 { e.prompt_dirty = true; }
}
