// The derived Deserialize implementations of helix-core/src/syntax/config.rs.
// An invalid languages.toml reports the first field that serde rejects.
namespace langconfig;

import json;
import core.syntax.config;
import core.syntax.languages;
import loader.glob;
import loader.glob_error;
import loader.language_fields;
import loader.toml_display;
import loader.toml_tree;
import loader.toml_value;
import lsp.registry;
import core.search.program;
import stdx.serde;

// A field is written as name:type and a long structure takes several rows.
// "=" marks a field with a default. "?" marks an Option that a positional
// sequence has to supply anyway. "[" and "{" are lists and string maps.
struct Shape { name: const u8[:], fields: const u8[:] }
let LANGUAGE = "LanguageConfiguration";
let SERVER = "LanguageServerConfiguration";
let GRAMMAR = "GrammarConfiguration";
let SHAPES: Shape[20] = [
    Shape { name: LANGUAGE, fields: "name:string language-id:?string scope:string file-types:[file shebangs:=[string" },
    Shape { name: LANGUAGE, fields: "roots:=globs comment-tokens:=comments block-comment-tokens:=blocks text-width:?usize" },
    Shape { name: LANGUAGE, fields: "soft-wrap:?SoftWrap auto-format:=bool code-actions-on-save:=[string" },
    Shape { name: LANGUAGE, fields: "formatter:?FormatterConfiguration path-completion:?bool word-completion:?WordCompletion" },
    Shape { name: LANGUAGE, fields: "diagnostic-severity:=severity grammar:?string injection-regex:=regex" },
    Shape { name: LANGUAGE, fields: "language-servers:=[provider indent:?IndentationConfiguration debugger:?DebugAdapterConfig" },
    Shape { name: LANGUAGE, fields: "auto-pairs:=pairs rulers:?[u16 workspace-lsp-roots:?[path" },
    Shape { name: LANGUAGE, fields: "persistent-diagnostic-sources:=[string rainbow-brackets:?bool" },
    Shape { name: SERVER, fields: "command:string args:=[string environment:={string config:=any timeout:=u64 required-root-patterns:=globs" },
    Shape { name: "FormatterConfiguration", fields: "command:string args:=[string" },
    Shape { name: "IndentationConfiguration", fields: "tab-width:tab unit:string" },
    Shape { name: "SoftWrap", fields: "enable:=bool max-wrap:=u16 max-indent-retain:=u16 wrap-indicator:=string wrap-at-text-width:=bool" },
    Shape { name: "WordCompletion", fields: "enable:=bool trigger-length:=nonzero" },
    Shape { name: "DebugAdapterConfig", fields: "name:string transport:string command:=string args:=[string port-arg:?string templates:[DebugTemplate quirks:=DebuggerQuirks" },
    Shape { name: "DebugTemplate", fields: "name:string request:string completion:=[completion args:{any" },
    Shape { name: "DebuggerQuirks", fields: "absolute_paths:=bool" },
    Shape { name: "BlockCommentToken", fields: "start:string end:string" },
    Shape { name: GRAMMAR, fields: "name:string source:source" },
    // The variants of an untagged enum have no name of their own.
    Shape { name: "Features", fields: "name:string only-features:=[feature except-features:=[feature" },
    Shape { name: "AdvancedCompletion", fields: "name:?string completion:?string default:?string" },
];

// Returns an empty field past the end of the structure.
fn shape_field(shape: const u8[:], index: i64) -> const u8[:] {
    var skip = index;
    for row in SHAPES {
        if row.name != shape { continue; }
        for field in split(row.fields, ' ') {
            if skip == 0 { return field; }
            skip -= 1;
        }
    }
    ""
}

fn strict(shape: const u8[:]) -> bool {
    shape == LANGUAGE || shape == GRAMMAR || shape == "SoftWrap" || shape == "WordCompletion" || shape == "Features"
}

fn split_field(field: const u8[:]) -> const u8[:], const u8[:], u8 {
    var at = 0;
    while at < field.len && field[at] != ':' { at += 1; }
    if at == field.len { return "", "", 0; }
    let kind = field[at+1..];
    if kind[0] == '=' || kind[0] == '?' { return field[..at], kind[1..], kind[0]; }
    return field[..at], kind, ' ';
}

root struct Check {
    // The rejected value and the tables around it, innermost first.
    trail: i64[>..] = [],
    err: u8[>..] = [],
    // Compiled definitions of the same name.
    builtin: bool = false,
    comment_key: u8 = '-',
}

fn scalar(t: const toml::Tree&, id: i64) -> json::WireNode {
    json::WireNode { next: null, first: null, key: "", val: toml::decoded(t, t.entries[id]) }
}

fn wrong(t: const toml::Tree&, c: Check&, id: i64, expected: const u8[:], value: bool = false) -> bool {
    var node = scalar(t, id);
    serde::unexpected(node, expected, c.err, value);
    false
}

fn unsigned_error(t: const toml::Tree&, c: Check&, id: i64, kind: const u8[:]) -> bool {
    let entry .= t.entries[id];
    let expected = if kind == "tab" { "usize" } else if kind == "nonzero" { "a nonzero u8" } else { kind };
    if entry.kind != toml::Kind.Integer { return wrong(t, c, id, expected); }
    let limit = if kind == "u16" { 65535 } else if kind == "nonzero" { 255 } else { 9223372036854775807 };
    if entry.value < (if kind == "nonzero" { 1 } else { 0 }) || entry.value > limit { return wrong(t, c, id, expected, true); }
    if kind == "tab" && (entry.value == 0 || entry.value > 16) {
        c.err.append("tab width must be a value from 1 to 16 inclusive");
        return false;
    }
    true
}

fn compile_glob(c: Check&, pattern: const u8[:], context: const u8[:] = "") -> bool {
    var set = glob::Set {};
    let _, ok = glob::compile_set(set, pattern, glob::Mode.Default);
    if !ok {
        c.err.append(context);
        glob::explain(pattern, c.err);
    }
    ok
}

fn check_file(t: const toml::Tree&, c: Check&, id: i64) -> bool {
    if toml::is_string(t, id) { return true; }
    if !toml::is_table(t, id) { return wrong(t, c, id, "string or table"); }
    let item = toml::first(t, id);
    if item < 0 { c.err.append("expected a \x60suffix\x60 key in the \x60file-types\x60 entry"); return false; }
    if !toml::is_string(t, item) { c.trail.push(item); return wrong(t, c, item, "a string"); }
    if toml::name(t, item) != "glob" {
        format(c.err, "unknown key in \x60file-types\x60 list: ", toml::name(t, item));
        return false;
    }
    // A relative pattern also matches below any directory.
    let pattern = toml::text(t, item);
    var full: u8[>..] = [];
    if !starts_with(pattern, "/") && !starts_with(pattern, "*/") { full.append("*/"); }
    full.append(pattern);
    if !compile_glob(c, full, "invalid \x60glob\x60 pattern: ") { return false; }
    let size = t.entries[id].count;
    if size == 1 { return true; }
    format(c.err, "invalid length ", size, ", expected fewer elements in map");
    false
}

fn valid_pairs(t: const toml::Tree&, id: i64) -> bool {
    if toml::flag(t, id) >= 0 { return true; }
    if !toml::is_table(t, id) { return false; }
    var i = toml::first(t, id);
    while i >= 0 {
        let left = toml::name(t, i);
        let right = toml::text(t, i);
        if left.len == 0 || right.len == 0 || hx::next_char(left, 0) != left.len ||
           hx::next_char(right, 0) != right.len { return false; }
        i = t.entries[i].next;
    }
    true
}

// helix-loader/src/grammar.rs::GrammarSource
fn valid_source(t: const toml::Tree&, id: i64) -> bool {
    if !toml::is_table(t, id) { return false; }
    if toml::is_string(t, toml::member(t, id, "path")) { return true; }
    let subpath = toml::member(t, id, "subpath");
    toml::is_string(t, toml::member(t, id, "git")) && toml::is_string(t, toml::member(t, id, "rev")) &&
        (subpath < 0 || toml::is_string(t, subpath))
}

recursive fn matches_variant(t: const toml::Tree&, c: Check&, id: i64, kind: const u8[:]) -> bool {
    if kind == "comments" { return check(t, c, id, "[string") || check(t, c, id, "string"); }
    if kind == "blocks" { return check(t, c, id, "[BlockCommentToken") || check(t, c, id, "BlockCommentToken"); }
    if kind == "pairs" { return valid_pairs(t, id); }
    if kind == "source" { return valid_source(t, id); }
    if toml::is_string(t, id) { return true; }
    if kind == "provider" { return toml::is_table(t, id) && check(t, c, id, "Features"); }
    check(t, c, id, "AdvancedCompletion")
}

// serde keeps none of the errors of an untagged enum's variants.
recursive fn untagged(t: const toml::Tree&, c: Check&, id: i64, kind: const u8[:]) -> bool {
    let ok = matches_variant(t, c, id, kind);
    c.err.clear();
    c.trail.clear();
    if ok { return true; }
    let name = if kind == "comments" { "CommentTokens" }
               else if kind == "blocks" { "BlockCommentTokens" }
               else if kind == "pairs" { "AutoPairConfig" }
               else if kind == "provider" { "LanguageServerFeatureConfiguration" }
               else if kind == "source" { "GrammarSource" }
               else { "DebugConfigCompletion" };
    format(c.err, "data did not match any variant of untagged enum ", name);
    false
}

// The field is known by two names. A merged table can hold both.
fn aliased(t: const toml::Tree&, parent: i64, id: i64, builtin: u8) -> bool {
    if toml::name(t, id) == "comment-token" { return builtin == 'p'; }
    builtin == 's' || toml::member(t, parent, "comment-token") >= 0
}

fn report_unknown(shape: const u8[:], key: const u8[:], err: u8[>..]&) {
    var names: u8[>..] = [];
    var index = 0;
    while true {
        let name, _, _ = split_field(shape_field(shape, index));
        if name.len == 0 { break; }
        if index > 0 { names.push(' '); }
        // serde lists an alias before the name it stands for.
        if name == "comment-tokens" { names.append("comment-token "); }
        names.append(name);
        index += 1;
    }
    serde::unknown("field", key, names, err);
}

fn field_kind(shape: const u8[:], key: const u8[:]) -> const u8[:] {
    let wanted = if key == "comment-token" { "comment-tokens" } else { key };
    var index = 0;
    while true {
        let name, kind, _ = split_field(shape_field(shape, index));
        if name.len == 0 || name == wanted { return kind; }
        index += 1;
    }
}

fn check_required(t: const toml::Tree&, c: Check&, id: i64, shape: const u8[:]) -> bool {
    // A compiled definition supplies the fields that its file leaves out.
    if c.builtin && (shape == LANGUAGE || shape == SERVER) { return true; }
    var index = 0;
    while true {
        let name, _, mark = split_field(shape_field(shape, index));
        if name.len == 0 { return true; }
        if mark == ' ' && toml::member(t, id, name) < 0 {
            format(c.err, "missing field \x60", name, "\x60");
            return false;
        }
        index += 1;
    }
}

recursive fn check_table(t: const toml::Tree&, c: Check&, id: i64, shape: const u8[:]) -> bool {
    var i = toml::first(t, id);
    while i >= 0 {
        let key = toml::name(t, i);
        let kind = field_kind(shape, key);
        if kind.len == 0 && strict(shape) { report_unknown(shape, key, c.err); return false; }
        let comments = kind == "comments";
        let duplicate = comments && aliased(t, id, i, c.comment_key);
        if (!duplicate || key == "comment-token") && kind.len > 0 && !check(t, c, i, kind) { c.trail.push(i); return false; }
        if duplicate { c.err.append("duplicate field \x60comment-tokens\x60"); return false; }
        i = t.entries[i].next;
    }
    check_required(t, c, id, shape)
}

recursive fn check_sequence(t: const toml::Tree&, c: Check&, id: i64, shape: const u8[:]) -> bool {
    var i = toml::first(t, id);
    var count = 0;
    var absent = -1;
    let given = t.entries[id].count;
    while true {
        let name, kind, mark = split_field(shape_field(shape, count));
        if name.len == 0 { break; }
        if i >= 0 {
            if !check(t, c, i, kind) { return false; }
            i = t.entries[i].next;
        } else if mark != '=' && absent < 0 { absent = count; }
        count += 1;
    }
    if absent >= 0 {
        let noun = if count == 1 { " element" } else { " elements" };
        format(c.err, "invalid length ", absent, ", expected struct ", shape, " with ", count, noun);
        return false;
    }
    if given <= count { return true; }
    format(c.err, "invalid length ", given, ", expected fewer elements in array");
    false
}

fn check_globs(t: const toml::Tree&, c: Check&, id: i64) -> bool {
    var i = toml::first(t, id);
    while i >= 0 {
        if !compile_glob(c, toml::text(t, i)) { return false; }
        i = t.entries[i].next;
    }
    true
}

fn check_regex(t: const toml::Tree&, c: Check&, id: i64) -> bool {
    if !toml::is_string(t, id) { return wrong(t, c, id, "a string"); }
    var regex = hxre::Program {};
    var ignored: u8[>..] = [];
    if syntax::compile_injection(regex, toml::text(t, id), ignored) { return true; }
    c.err.append("error parsing pattern 0");
    false
}

fn check_severity(t: const toml::Tree&, c: Check&, id: i64) -> bool {
    if t.entries[id].kind == toml::Kind.Datetime { c.err.append(serde::NOT_A_VARIANT); return false; }
    var nodes: json::WireNode[>..] = [];
    toml::values(t, nodes);
    let _, ok = serde::unit_variant(nodes[id], "hint info warning error", c.err, true);
    ok
}

recursive fn check_list(t: const toml::Tree&, c: Check&, id: i64, kind: const u8[:]) -> bool {
    if !toml::is_array(t, id) { return wrong(t, c, id, "a sequence"); }
    var i = toml::first(t, id);
    while i >= 0 {
        if !check(t, c, i, kind) { return false; }
        i = t.entries[i].next;
    }
    true
}

recursive fn check_map(t: const toml::Tree&, c: Check&, id: i64, kind: const u8[:]) -> bool {
    if !toml::is_table(t, id) { return wrong(t, c, id, "a map"); }
    var i = toml::first(t, id);
    while i >= 0 {
        if !check(t, c, i, kind) { c.trail.push(i); return false; }
        i = t.entries[i].next;
    }
    true
}

recursive fn check(t: const toml::Tree&, c: Check&, id: i64, kind: const u8[:]) -> bool {
    if kind[0] == '[' { return check_list(t, c, id, kind[1..]); }
    if kind[0] == '{' { return check_map(t, c, id, kind[1..]); }
    if kind[0] >= 'A' && kind[0] <= 'Z' {
        if toml::is_table(t, id) { return check_table(t, c, id, kind); }
        if toml::is_array(t, id) { return check_sequence(t, c, id, kind); }
        var expected: u8[..64] = "struct ";
        expected.append(kind);
        return wrong(t, c, id, expected);
    }
    if kind == "any" { return true; }
    if kind == "string" || kind == "path" {
        return toml::is_string(t, id) || wrong(t, c, id, if kind == "path" { "path string" } else { "a string" });
    }
    if kind == "bool" { return toml::flag(t, id) >= 0 || wrong(t, c, id, "a boolean"); }
    if kind == "feature" { return serde::listed(SERVER_FEATURES, toml::text(t, id)); }
    if kind == "severity" { return check_severity(t, c, id); }
    if kind == "file" { return check_file(t, c, id); }
    if kind == "globs" { return check(t, c, id, "[string") && check_globs(t, c, id); }
    if kind == "regex" { return check_regex(t, c, id); }
    if serde::listed("usize u16 u64 tab nonzero", kind) { return unsigned_error(t, c, id, kind); }
    untagged(t, c, id, kind)
}

fn describe(t: const toml::Tree&, c: Check&, base: i64, err: u8[>..]&) {
    err.append(c.err);
    err.push('\n');
    if base >= 0 || c.trail.len > 0 {
        err.append("in \x60");
        if base >= 0 { err.append(toml::name(t, base)); }
        var i = c.trail.len;
        while i > 0 {
            i -= 1;
            if base >= 0 || i+1 < c.trail.len { err.push('.'); }
            err.append(toml::name(t, c.trail[i]));
        }
        err.append("\x60\n");
    }
}

fn check_language(t: const toml::Tree&, c: Check&, id: i64) -> bool {
    let name = toml::member(t, id, "name");
    c.builtin = false;
    c.comment_key = '-';
    for &language, i in syntax::LANGUAGES {
        if language.name == toml::text(t, name) { c.builtin = true; c.comment_key = COMMENT_KEYS[i]; }
    }
    check(t, c, id, LANGUAGE)
}

fn name_language(t: const toml::Tree&, id: i64, err: u8[>..]&) {
    let name = toml::member(t, id, "name");
    err.append(" for ");
    if name < 0 { err.append("unknown language"); }
    else {
        err.append("language ");
        toml::display(t, name, err);
    }
}

fn check_servers(t: const toml::Tree&, c: Check&, section: i64) -> bool {
    var i = toml::first(t, section);
    if section >= 0 && !toml::is_table(t, section) { wrong(t, c, section, "a map"); i = -1; }
    while i >= 0 {
        c.builtin = lsp::server(toml::name(t, i)).program.len > 0;
        if !check(t, c, i, SERVER) { c.trail.push(i); break; }
        i = t.entries[i].next;
    }
    c.err.len == 0
}

// helix-core/src/config.rs::user_lang_loader names the first language that
// fails. An error elsewhere leaves a space where the language would be.
// Without that context the message is the one of user_lang_config.
fn validate(t: const toml::Tree&, err: u8[>..]&, context: bool = true) -> bool {
    var c = Check {};
    let list = toml::member(t, 0, "language");
    if list >= 0 && !toml::is_array(t, list) { wrong(t, c, list, "a sequence"); }
    var i = if c.err.len == 0 { toml::first(t, list) } else { -1 };
    while i >= 0 && check_language(t, c, i) { i = t.entries[i].next; }
    let section = toml::member(t, 0, "language-server");
    let base = if c.err.len > 0 { list } else { section };
    if c.err.len == 0 && check_servers(t, c, section) { return true; }
    if context {
        err.append("Failed to parse language config");
        if i >= 0 { name_language(t, i, err); } else { err.push(' '); }
        err.append(": ");
    }
    describe(t, c, if context && i >= 0 { -1 } else { base }, err);
    false
}

fn valid_selection(t: const toml::Tree&, id: i64) -> bool {
    for key in ["only", "except"] {
        let list = toml::member(t, id, key);
        if !toml::is_array(t, list) { continue; }
        var i = toml::first(t, list);
        while i >= 0 && toml::is_string(t, i) { i = t.entries[i].next; }
        if i < 0 { return true; }
    }
    false
}

// helix-loader/src/grammar.rs::Configuration
fn validate_grammars(t: const toml::Tree&, err: u8[>..]&) -> bool {
    var c = Check {};
    let list = toml::member(t, 0, "grammar");
    if !check(t, c, list, "[GrammarConfiguration") { describe(t, c, list, err); return false; }
    let selection = toml::member(t, 0, "use-grammars");
    if selection < 0 || valid_selection(t, selection) { return true; }
    c.err.append("data did not match any variant of untagged enum GrammarSelection");
    describe(t, c, selection, err);
    false
}
