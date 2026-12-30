// helix-core/src/command_line.rs and helix-term/src/commands/typed.rs.
// Command signatures serve argument validation, flag completion and help.
namespace editor;
import std;
import core.command_line;
import view.editor;
import view.expansion;
import view.register;
import term.keymap;
import term.commands.flags;
import term.commands.registry;

fn accepts_flag(spec: keys::Typable, index: i64) -> bool { (spec.flags & (1<<index)) != 0 }

fn has_flag(mask: i64, name: const u8[:]) -> bool {
    for f,i in keys::FLAGS { if f.name == name { return (mask & (1<<i)) != 0; } }
    return false;
}

fn flag_index(spec: keys::Typable, arg: const u8[:]) -> i64 {
    for f,i in keys::FLAGS {
        if !accepts_flag(spec,i) { continue; }
        if starts_with(arg,"--") {
            if arg[2..] == f.name { return i; }
        } else if arg.len > 1 && arg[0] == '-' && arg[1..] == f.alias { return i; }
    }
    return -1;
}

fn check_positionals(spec: keys::Typable, n: i64, err: u8[>..]&) -> bool {
    if n >= spec.minimum && (spec.maximum < 0 || n <= spec.maximum) { return true; }
    err.append("expected ");
    if spec.maximum == 0 { err.append("no arguments"); }
    else {
        let expected = if n < spec.minimum { spec.minimum } else { spec.maximum };
        if spec.minimum == spec.maximum { err.append("exactly "); }
        else { err.append(if n < spec.minimum { "at least " } else { "at most " }); }
        format(err,expected,if expected == 1 { " argument" } else { " arguments" });
    }
    format(err,", got ",n);
    return false;
}

fn command_args(e: const Editor&, spec: keys::Typable, line: const u8[:],
                args: reg::Values&, flags: i64&, err: u8[>..]&) -> bool {
    var pos = 0;
    var content: u8[>..] = [];
    var value: u8[>..] = [];
    var positional = false;
    while pos < line.len {
        let raw = spec.raw_after >= 0 && args.items.len >= spec.raw_after;
        let token = cmdline::next_token(line,pos,raw,true,content,err);
        if token.kind == cmdline::TokenKind.End { break; }
        value.clear();
        // Expansion and validation are interleaved. An invalid flag must
        // stop parsing before evaluating any subsequent shell expansions.
        if token.kind == cmdline::TokenKind.Invalid || !cmdline::expand_token(e,token.kind,content,value,err) {
            return false;
        }
        if !raw && !positional && starts_with(value,"-") {
            if value == "--" { positional = true; continue; }
            let i = flag_index(spec,value);
            if i < 0 { format(err,"unknown flag '",value,"'"); return false; }
            if (flags & (1<<i)) != 0 {
                format(err,"flag '--",keys::FLAGS[i].name,"' specified more than once");
                return false;
            }
            flags |= 1<<i;
        } else { reg::add(args,value); }
    }
    return check_positionals(spec,args.items.len,err);
}

fn flag_width(f: keys::Flag) -> i64 {
    f.name.len+(if f.alias.len == 0 { 0 } else { f.alias.len+2 })
}

fn command_documentation(input: const u8[:], out: u8[>..]&) {
    let name,_,_ = cmdline::split_command(input);
    let id = keys::typed(name);
    if id < 0 { return; }
    let spec = keys::TYPABLE[id];
    out.append(spec.doc);
    if spec.aliases.len > 0 {
        out.append("\nAliases: ");
        format_replaced(out,spec.aliases," ",", ");
    }
    if spec.flags == 0 { return; }
    out.append("\nFlags:");
    var longest = 0;
    for f,i in keys::FLAGS { if accepts_flag(spec,i) { longest = max(longest,flag_width(f)); } }
    for f,i in keys::FLAGS {
        if !accepts_flag(spec,i) { continue; }
        format(out,"\n  --",f.name);
        if f.alias.len > 0 { format(out,"/-",f.alias); }
        for _ in longest-flag_width(f)+2 { out.push(' '); }
        out.append(f.doc);
    }
}
