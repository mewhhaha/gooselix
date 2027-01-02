// The predicates and properties that tree-house and helix-core accept in
// each kind of query. As there, an unknown one makes the query invalid.
namespace ts;

import std;
import core.search.compiler;
import core.syntax.predicates;
import core.syntax.query;
import core.syntax.transport;

// A value of "*" allows any, and "+" requires one.
struct Property { kind: Kind, op: const u8[:], key: const u8[:], value: const u8[:] = "" }

let PROPERTIES = [
    Property { kind: Kind.Highlights, op: "is-not?", key: "local", .. },
    Property { kind: Kind.Highlights, op: "set!", key: "local.scope-inherits", value: "*" },
    Property { kind: Kind.Locals, op: "set!", key: "local.scope-inherits", value: "*" },
    Property { kind: Kind.Injections, op: "set!", key: "injection.include-unnamed-children", .. },
    Property { kind: Kind.Injections, op: "set!", key: "injection.include-children", .. },
    Property { kind: Kind.Injections, op: "set!", key: "injection.combined", .. },
    Property { kind: Kind.Injections, op: "set!", key: "injection.language", value: "+" },
    Property { kind: Kind.Indents, op: "set!", key: "scope", value: "header" },
    Property { kind: Kind.Tags, op: "is?", key: "local", value: "*" },
    Property { kind: Kind.Tags, op: "is-not?", key: "local", value: "*" },
    Property { kind: Kind.Rainbows, op: "set!", key: "rainbow.include-children", .. },
];

fn arguments_fit(args: const Step[:], shape: const u8[:]) -> bool {
    var i = 0;
    for want in shape {
        if want == '?' && i == args.len { return true; }
        if want == '*' {
            for &arg in args[i..] { if arg.kind != StepKind.Text { return false; } }
            return true;
        }
        if i == args.len || (want == 'c' && args[i].kind != StepKind.Capture) ||
           ((want == 's' || want == '?') && args[i].kind != StepKind.Text) { return false; }
        i += 1;
    }
    i == args.len
}

fn known_property(kind: Kind, op: const u8[:], args: const Step[:]) -> bool {
    for p in PROPERTIES {
        if p.kind != kind || p.op != op || p.key != args[0].text { continue; }
        if p.value == "*" { return true; }
        if p.value == "+" { return args.len == 2; }
        return if args.len == 2 { p.value.len > 0 && args[1].text == p.value } else { p.value.len == 0 };
    }
    false
}

// Write what is wrong with a predicate. Text object queries can hold
// predicates for other editors, and tags two that are not in use yet.
fn check_predicate(kind: Kind, op: const u8[:], args: const Step[:], error: u8[>..]&) -> bool {
    let operator = operator_named(op, kind);
    guard operator else {
        if kind == Kind.Textobjects || (kind == Kind.Tags && (op == "strip!" || op == "select-adjacent!")) { return true; }
        format(error, "unknown predicate #", op);
        return false;
    }
    if !arguments_fit(args, operator.arguments) {
        format(error, "invalid arguments for #", op);
        return false;
    }
    if operator.arguments == "s?" && kind != Kind.Textobjects && !known_property(kind, op, args) {
        format(error, "unknown property '", args[0].text, "'");
        return false;
    }
    if operator.operation != Operation.Match { return true; }
    var regex = hxre::Program {};
    hxre::compile(regex, args[1].text, false, false, error, false, false)
}

// Check the query in the latest reply, which starts with its metadata.
fn check_query(kind: Kind, error: u8[>..]&) -> bool {
    var names: const u8[:][>..] = [];
    var patterns: Pattern[>..] = [];
    var steps: Step[>..] = [];
    var r = Read {};
    if !metadata(r, names, patterns, steps) { return true; }
    var valid = true;
    for &pattern in patterns {
        each_predicate(pattern, steps) { op, args =>
            valid = valid && check_predicate(kind, op, args, error);
        };
    }
    valid
}
