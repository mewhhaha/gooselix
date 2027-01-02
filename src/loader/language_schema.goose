// The derived Deserialize implementations of helix-core/src/syntax/config.rs.
// An invalid languages.toml reports the first field that serde rejects.
namespace langconfig;

import json;
import dictionary;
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

enum Kind {
    Any, Text, Path, Bool, Usize, U16, U64, TabWidth, NonZero,
    File, Globs, Regex, Severity, Feature,
    // Untagged enums, whose variants serde tries one after another.
    Comments, Blocks, Pairs, Provider, GrammarSource, Completion,
    // Structures, whose members fields() lists.
    Language, Server, Formatter, Indentation, SoftWrap, WordCompletion,
    DebugAdapter, DebugTemplate, Quirks, BlockComment, Grammar,
    Features, AdvancedCompletion,
}

enum Many { One, List, Map }
// A table can leave out an optional field, but a sequence has to supply it.
enum Need { Required, Optional, Default }
struct Field { name: const u8[:], kind: Kind, need: Need = Need.Required, many: Many = Many.One }

let LANGUAGE: Field[26] = [
    Field { "name", Kind.Text, Need.Required, Many.One },
    Field { "language-id", Kind.Text, Need.Optional, Many.One },
    Field { "scope", Kind.Text, Need.Required, Many.One },
    Field { "file-types", Kind.File, Need.Required, Many.List },
    Field { "shebangs", Kind.Text, Need.Default, Many.List },
    Field { "roots", Kind.Globs, Need.Default, Many.One },
    Field { "comment-tokens", Kind.Comments, Need.Default, Many.One },
    Field { "block-comment-tokens", Kind.Blocks, Need.Default, Many.One },
    Field { "text-width", Kind.Usize, Need.Optional, Many.One },
    Field { "soft-wrap", Kind.SoftWrap, Need.Optional, Many.One },
    Field { "auto-format", Kind.Bool, Need.Default, Many.One },
    Field { "code-actions-on-save", Kind.Text, Need.Default, Many.List },
    Field { "formatter", Kind.Formatter, Need.Optional, Many.One },
    Field { "path-completion", Kind.Bool, Need.Optional, Many.One },
    Field { "word-completion", Kind.WordCompletion, Need.Optional, Many.One },
    Field { "diagnostic-severity", Kind.Severity, Need.Default, Many.One },
    Field { "grammar", Kind.Text, Need.Optional, Many.One },
    Field { "injection-regex", Kind.Regex, Need.Default, Many.One },
    Field { "language-servers", Kind.Provider, Need.Default, Many.List },
    Field { "indent", Kind.Indentation, Need.Optional, Many.One },
    Field { "debugger", Kind.DebugAdapter, Need.Optional, Many.One },
    Field { "auto-pairs", Kind.Pairs, Need.Default, Many.One },
    Field { "rulers", Kind.U16, Need.Optional, Many.List },
    Field { "workspace-lsp-roots", Kind.Path, Need.Optional, Many.List },
    Field { "persistent-diagnostic-sources", Kind.Text, Need.Default, Many.List },
    Field { "rainbow-brackets", Kind.Bool, Need.Optional, Many.One },
];
let SERVER: Field[6] = [
    Field { "command", Kind.Text, Need.Required, Many.One },
    Field { "args", Kind.Text, Need.Default, Many.List },
    Field { "environment", Kind.Text, Need.Default, Many.Map },
    Field { "config", Kind.Any, Need.Default, Many.One },
    Field { "timeout", Kind.U64, Need.Default, Many.One },
    Field { "required-root-patterns", Kind.Globs, Need.Default, Many.One },
];
let FORMATTER: Field[2] = [
    Field { "command", Kind.Text, Need.Required, Many.One },
    Field { "args", Kind.Text, Need.Default, Many.List },
];
let INDENTATION: Field[2] = [
    Field { "tab-width", Kind.TabWidth, Need.Required, Many.One },
    Field { "unit", Kind.Text, Need.Required, Many.One },
];
let SOFT_WRAP: Field[5] = [
    Field { "enable", Kind.Bool, Need.Default, Many.One },
    Field { "max-wrap", Kind.U16, Need.Default, Many.One },
    Field { "max-indent-retain", Kind.U16, Need.Default, Many.One },
    Field { "wrap-indicator", Kind.Text, Need.Default, Many.One },
    Field { "wrap-at-text-width", Kind.Bool, Need.Default, Many.One },
];
let WORD_COMPLETION: Field[2] = [
    Field { "enable", Kind.Bool, Need.Default, Many.One },
    Field { "trigger-length", Kind.NonZero, Need.Default, Many.One },
];
let DEBUG_ADAPTER: Field[7] = [
    Field { "name", Kind.Text, Need.Required, Many.One },
    Field { "transport", Kind.Text, Need.Required, Many.One },
    Field { "command", Kind.Text, Need.Default, Many.One },
    Field { "args", Kind.Text, Need.Default, Many.List },
    Field { "port-arg", Kind.Text, Need.Optional, Many.One },
    Field { "templates", Kind.DebugTemplate, Need.Required, Many.List },
    Field { "quirks", Kind.Quirks, Need.Default, Many.One },
];
let DEBUG_TEMPLATE: Field[4] = [
    Field { "name", Kind.Text, Need.Required, Many.One },
    Field { "request", Kind.Text, Need.Required, Many.One },
    Field { "completion", Kind.Completion, Need.Default, Many.List },
    Field { "args", Kind.Any, Need.Required, Many.Map },
];
let QUIRKS: Field[1] = [
    Field { "absolute_paths", Kind.Bool, Need.Default, Many.One },
];
let BLOCK_COMMENT: Field[2] = [
    Field { "start", Kind.Text, Need.Required, Many.One },
    Field { "end", Kind.Text, Need.Required, Many.One },
];
let GRAMMAR: Field[2] = [
    Field { "name", Kind.Text, Need.Required, Many.One },
    Field { "source", Kind.GrammarSource, Need.Required, Many.One },
];
let FEATURES: Field[3] = [
    Field { "name", Kind.Text, Need.Required, Many.One },
    Field { "only-features", Kind.Feature, Need.Default, Many.List },
    Field { "except-features", Kind.Feature, Need.Default, Many.List },
];
let ADVANCED_COMPLETION: Field[3] = [
    Field { "name", Kind.Text, Need.Optional, Many.One },
    Field { "completion", Kind.Text, Need.Optional, Many.One },
    Field { "default", Kind.Text, Need.Optional, Many.One },
];

// The members of a structure. Nothing else has any.
fn fields(kind: Kind) -> const Field[:] {
    match kind {
        Language => LANGUAGE[..], Server => SERVER[..], Formatter => FORMATTER[..], Indentation => INDENTATION[..],
        SoftWrap => SOFT_WRAP[..], WordCompletion => WORD_COMPLETION[..], DebugAdapter => DEBUG_ADAPTER[..],
        DebugTemplate => DEBUG_TEMPLATE[..], Quirks => QUIRKS[..], BlockComment => BLOCK_COMMENT[..],
        Grammar => GRAMMAR[..], Features => FEATURES[..], AdvancedCompletion => ADVANCED_COMPLETION[..],
        _ => QUIRKS[..0],
    }
}

// The name of a structure or an untagged enum in the Rust source.
fn rust_name(kind: Kind) -> const u8[:] {
    match kind {
        Language => "LanguageConfiguration", Server => "LanguageServerConfiguration",
        Formatter => "FormatterConfiguration", Indentation => "IndentationConfiguration",
        SoftWrap => "SoftWrap", WordCompletion => "WordCompletion", DebugAdapter => "DebugAdapterConfig",
        DebugTemplate => "DebugTemplate", Quirks => "DebuggerQuirks", BlockComment => "BlockCommentToken",
        Grammar => "GrammarConfiguration", Comments => "CommentTokens", Blocks => "BlockCommentTokens",
        Pairs => "AutoPairConfig", Provider => "LanguageServerFeatureConfiguration",
        GrammarSource => "GrammarSource", Completion => "DebugConfigCompletion", _ => "",
    }
}

// Whether the structure rejects a field that it does not know.
fn strict(kind: Kind) -> bool {
    match kind {
        Language => true, Grammar => true, SoftWrap => true, WordCompletion => true, Features => true, _ => false,
    }
}

root struct Check {
    // The rejected value and the tables around it, innermost first.
    trail: i64[>..] = [],
    err: u8[>..] = [],
    // Compiled definitions of the same name.
    builtin: bool = false,
    comment_key: u8 = '-',
    languages: dictionary<const u8[:], i64> = dictionary<const u8[:], i64> {},
}

fn wrong(t: const toml::Tree&, c: Check&, id: i64, expected: const u8[:], value: bool = false) -> bool {
    var node = json::WireNode { next: null, first: null, key: "", val: toml::decoded(t, t.entries[id]) };
    serde::unexpected(node, expected, c.err, value);
    false
}

fn check_unsigned(t: const toml::Tree&, c: Check&, id: i64, expected: const u8[:], low: i64, high: i64) -> bool {
    match t.entries[id].value {
        Integer n => if n.v >= low && n.v <= high { true } else { wrong(t, c, id, expected, true) },
        _ => wrong(t, c, id, expected),
    }
}

fn check_tab(t: const toml::Tree&, c: Check&, id: i64) -> bool {
    if !check_unsigned(t, c, id, "usize", 0, 9223372036854775807) { return false; }
    if toml::unsigned(t, id, 16) > 0 { return true; }
    c.err.append("tab width must be a value from 1 to 16 inclusive");
    false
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
    toml::each(t, id) { pair =>
        for text in [toml::name(t, pair), toml::text(t, pair)] {
            if text.len == 0 || hx::next_char(text, 0) != text.len { return false; }
        }
    };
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

recursive fn matches_variant(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    match kind {
        Comments => check_list(t, c, id, Kind.Text) || check(t, c, id, Kind.Text),
        Blocks => check_list(t, c, id, Kind.BlockComment) || check(t, c, id, Kind.BlockComment),
        Pairs => valid_pairs(t, id),
        GrammarSource => valid_source(t, id),
        Provider => toml::is_string(t, id) || (toml::is_table(t, id) && check(t, c, id, Kind.Features)),
        _ => toml::is_string(t, id) || check(t, c, id, Kind.AdvancedCompletion),
    }
}

// serde keeps none of the errors of an untagged enum's variants.
recursive fn check_untagged(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    let ok = matches_variant(t, c, id, kind);
    c.err.clear();
    c.trail.clear();
    if !ok { format(c.err, "data did not match any variant of untagged enum ", rust_name(kind)); }
    ok
}

// The field is known by two names. A merged table can hold both.
fn aliased(t: const toml::Tree&, parent: i64, id: i64, builtin: u8) -> bool {
    if toml::name(t, id) == "comment-token" { return builtin == 'p'; }
    builtin == 's' || toml::member(t, parent, "comment-token") >= 0
}

fn report_unknown(kind: Kind, key: const u8[:], err: u8[>..]&) {
    var names: u8[>..] = [];
    for field, i in fields(kind) {
        if i > 0 { names.push(' '); }
        // serde lists an alias before the name it stands for.
        if field.name == "comment-tokens" { names.append("comment-token "); }
        names.append(field.name);
    }
    serde::unknown("field", key, names, err);
}

// The position of a field, or -1.
fn field_named(kind: Kind, key: const u8[:]) -> i64 {
    let wanted = if key == "comment-token" { "comment-tokens" } else { key };
    for field, i in fields(kind) { if field.name == wanted { return i; } }
    -1
}

fn check_required(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    // A compiled definition supplies the fields that its file leaves out.
    if c.builtin && (kind == Kind.Language || kind == Kind.Server) { return true; }
    for field in fields(kind) {
        if field.need == Need.Required && toml::member(t, id, field.name) < 0 {
            format(c.err, "missing field \x60", field.name, "\x60");
            return false;
        }
    }
    true
}

// Checks a value that is known by the name of its field.
recursive fn check_member(t: const toml::Tree&, c: Check&, parent: i64, id: i64, field: Field) -> bool {
    let duplicate = field.kind == Kind.Comments && aliased(t, parent, id, c.comment_key);
    if (!duplicate || toml::name(t, id) == "comment-token") && !check_field(t, c, id, field) { c.trail.push(id); return false; }
    if duplicate { c.err.append("duplicate field \x60comment-tokens\x60"); }
    !duplicate
}

recursive fn check_table(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    toml::each(t, id) { item =>
        let at = field_named(kind, toml::name(t, item));
        if at >= 0 { if !check_member(t, c, id, item, fields(kind)[at]) { return false; } }
        else if strict(kind) { report_unknown(kind, toml::name(t, item), c.err); return false; }
    };
    check_required(t, c, id, kind)
}

// The items of a sequence are the fields in their order.
recursive fn check_sequence(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    let known = fields(kind);
    let given = t.entries[id].count;
    var item = toml::first(t, id);
    for field in known {
        if item < 0 { break; }
        if !check_field(t, c, item, field) { return false; }
        item = t.entries[item].next;
    }
    if given > known.len {
        format(c.err, "invalid length ", given, ", expected fewer elements in array");
        return false;
    }
    for i in given..known.len {
        if known[i].need == Need.Default { continue; }
        let noun = if known.len == 1 { " element" } else { " elements" };
        format(c.err, "invalid length ", i, ", expected struct ", rust_name(kind), " with ", known.len, noun);
        return false;
    }
    true
}

recursive fn check_struct(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    if toml::is_table(t, id) { return check_table(t, c, id, kind); }
    if toml::is_array(t, id) { return check_sequence(t, c, id, kind); }
    var expected: u8[..64] = "struct ";
    expected.append(rust_name(kind));
    wrong(t, c, id, expected)
}

fn check_globs(t: const toml::Tree&, c: Check&, id: i64) -> bool {
    if !check_list(t, c, id, Kind.Text) { return false; }
    toml::each(t, id) { item => if !compile_glob(c, toml::text(t, item)) { return false; } };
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
    let names = "hint info warning error";
    let plain = toml::plain_string(t, id);
    if plain && serde::listed(names, toml::text(t, id)) { return true; }
    if !plain && toml::is_string(t, id) { c.err.append(serde::NOT_A_VARIANT); return false; }
    var nodes: json::WireNode[>..] = [];
    toml::values(t, nodes);
    let _, ok = serde::unit_variant(nodes[id], names, c.err, true);
    ok
}

recursive fn check_list(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    if !toml::is_array(t, id) { return wrong(t, c, id, "a sequence"); }
    toml::each(t, id) { item => if !check(t, c, item, kind) { return false; } };
    true
}

recursive fn check_map(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    if !toml::is_table(t, id) { return wrong(t, c, id, "a map"); }
    toml::each(t, id) { item => if !check(t, c, item, kind) { c.trail.push(item); return false; } };
    true
}

recursive fn check_field(t: const toml::Tree&, c: Check&, id: i64, field: Field) -> bool {
    match field.many {
        One => check(t, c, id, field.kind),
        List => check_list(t, c, id, field.kind),
        Map => check_map(t, c, id, field.kind),
    }
}

recursive fn check(t: const toml::Tree&, c: Check&, id: i64, kind: Kind) -> bool {
    match kind {
        Any => true,
        Text => toml::is_string(t, id) || wrong(t, c, id, "a string"),
        Path => toml::is_string(t, id) || wrong(t, c, id, "path string"),
        Bool => toml::flag(t, id) >= 0 || wrong(t, c, id, "a boolean"),
        Usize => check_unsigned(t, c, id, "usize", 0, 9223372036854775807),
        U16 => check_unsigned(t, c, id, "u16", 0, 65535),
        U64 => check_unsigned(t, c, id, "u64", 0, 9223372036854775807),
        NonZero => check_unsigned(t, c, id, "a nonzero u8", 1, 255),
        TabWidth => check_tab(t, c, id),
        File => check_file(t, c, id),
        Globs => check_globs(t, c, id),
        Regex => check_regex(t, c, id),
        Severity => check_severity(t, c, id),
        Feature => serde::listed(SERVER_FEATURES, toml::text(t, id)),
        Comments => check_untagged(t, c, id, kind),
        Blocks => check_untagged(t, c, id, kind),
        Pairs => check_untagged(t, c, id, kind),
        Provider => check_untagged(t, c, id, kind),
        GrammarSource => check_untagged(t, c, id, kind),
        Completion => check_untagged(t, c, id, kind),
        _ => check_struct(t, c, id, kind),
    }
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
    if c.languages.count == 0 {
        for &language, i in syntax::LANGUAGES { c.languages.insert(language.name, i); }
    }
    let found .= c.languages.get(toml::text(t, id, "name"));
    c.builtin = found != null;
    c.comment_key = if found { COMMENT_KEYS[found] } else { '-' };
    check(t, c, id, Kind.Language)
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
    if section < 0 { return true; }
    if !toml::is_table(t, section) { return wrong(t, c, section, "a map"); }
    toml::each(t, section) { item =>
        c.builtin = lsp::server(toml::name(t, item)).program.len > 0;
        if !check(t, c, item, Kind.Server) { c.trail.push(item); return false; }
    };
    true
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
    if !check_list(t, c, list, Kind.Grammar) { describe(t, c, list, err); return false; }
    let selection = toml::member(t, 0, "use-grammars");
    if selection < 0 || valid_selection(t, selection) { return true; }
    c.err.append("data did not match any variant of untagged enum GrammarSelection");
    describe(t, c, selection, err);
    false
}
