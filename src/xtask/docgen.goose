// xtask/src/docgen.rs. Generate the same chapter fragments using the
// editor's own command, language, server and keybinding registries.
namespace xtask;
import os;
import stdx.path;
import xtask.path;
import xtask.helpers;
import term.keymap;
import term.keymap.default;
import term.commands.static;
import term.commands.registry;
import core.syntax.config;
import lsp.registry;

fn quoted(out: u8[>..]&, label: const u8[:]) {
    for ch in label {
        if ch == '|' { out.push('\\'); }
        out.push(ch);
    }
}

fn typable_commands(out: u8[>..]&) {
    out.append("| Name | Description |\n| --- | --- |\n");
    for &command in keys::TYPABLE {
        out.append("| `:");
        quoted(out, command.name);
        out.push('`');
        for alias in split(command.aliases, ' ') {
            if alias.len == 0 { continue; }
            out.append(", `:");
            quoted(out, alias);
            out.push('`');
        }
        out.append(" | ");
        for c in command.doc {
            if c == '\n' { out.append("<br>"); }
            else { out.push(c); }
        }
        out.append(" |\n");
    }
}

struct Sequence { text: u8[..512] = "" }

fn reverse_map(command: keys::Command, mode: editor::Mode, out: Sequence[>..]&) {
    if command == keys::Command.NoOp { return; }
    for &binding, index in keys::BINDINGS {
        if binding.command != command || keys::lookup(mode, binding.prefix, binding.key) != index { continue; }
        var name: u8[>..] = [];
        for key in split(binding.prefix, ' ') { keys::encode(key, name); }
        keys::encode(binding.key, name);
        var label: u8[>..] = [];
        quoted(label, name);
        let seq .= out.push(Sequence {});
        seq.text.append(label);
    }
    sort(out) { a, b => a.text.len < b.text.len || (a.text.len == b.text.len && compare(a.text, b.text) < 0) };
}

fn static_commands(out: u8[>..]&) {
    out.append("| Name | Description | Default keybinds |\n| --- | --- | --- |\n");
    for &command in keys::COMMANDS {
        format(out, "| `", command.name, "` | ", command.doc, " | ");
        var first = true;
        for mode in [editor::Mode.Normal, editor::Mode.Select, editor::Mode.Insert] {
            var entries: Sequence[>..] = [];
            reverse_map(command.command, mode, entries);
            if entries.len == 0 { continue; }
            if !first { out.append(", "); }
            first = false;
            format(out, editor::mode_name(mode), ": ");
            for &seq, i in entries {
                if i > 0 { out.append(", "); }
                format(out, "`` ", seq.text, " ``");
            }
        }
        out.append(" |\n");
    }
}

fn server_commands(language: const u8[:], out: u8[>..]&) {
    let lang = lsp::language(language);
    var commands: const u8[:][>..] = [];
    for name in split(lang.servers, 0) {
        if name.len == 0 { continue; }
        let program = lsp::server(name).program;
        if program.len == 0 { continue; }
        var found = false;
        for other in commands { if other == program { found = true; break; } }
        if found { continue; }
        if commands.len > 0 { out.append(", "); }
        format(out, "`", program, "`");
        commands.push(program);
    }
}

fn lang_features(out: u8[>..]&) -> bool {
    var queries: u8[>..] = [];
    if !files(QUERIES, "", queries) { return false; }
    out.append("| Language | Syntax Highlighting | Treesitter Textobjects | Auto Indent | Code Navigation Tags | Rainbow Brackets | Default language servers |\n");
    out.append("| --- | --- | --- | --- | --- | --- | --- |\n");
    var names: const u8[:][>..] = [];
    for &lang in syntax::LANGUAGES { names.push(lang.name); }
    sort(names) { a, b => compare(a, b) < 0 };
    for name in names {
        format(out, "| ", name, " | ");
        for kind in FEATURES {
            if has_feature(queries, name, kind) { out.append("✓"); }
            out.append(" | ");
        }
        server_commands(name, out);
        out.append(" |\n");
    }
    true
}

fn publish(name: const u8[:], data: const u8[:], check: bool) -> bool {
    var file: u8[>..] = [];
    path::join(BOOK, name, file);
    if check {
        var current: u8[>..] = [];
        if read_file(file, current) && current == data { return true; }
        print("Outdated ", file, ". Run make docgen");
        return false;
    }
    if !write_file_atomic(file, data) { print("Could not write ", file); return false; }
    true
}

fn docgen(check: bool) -> bool {
    if !check && !path::mkdir_all(BOOK) { print("Could not create ", BOOK); return false; }
    var out: u8[>..] = [];
    typable_commands(out);
    var ok = publish("typable-cmd.md", out, check);
    out.clear();
    static_commands(out);
    ok = publish("static-cmd.md", out, check) && ok;
    out.clear();
    if !lang_features(out) { print("Could not read ", QUERIES); return false; }
    return publish("lang-support.md", out, check) && ok;
}
