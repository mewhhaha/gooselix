// Port of helix-view/src/expansion.rs. Expansion produces owned argument
// bytes so typed commands can subsequently modify the editor safely.
namespace cmdline;
import std;
import stdx.named;
import stdx.string_list;
import core.command_line;
import core.chars;
import core.position;
import core.selection;
import core.syntax;
import core.line_ending;
import platform.process;
import stdx.path;
import view.document;
import view.editor;
import view.register;
import view.encoding;

enum Variable {
    CursorLine, CursorColumn, BufferName, FilePathAbsolute, LineEnding,
    CurrentWorkingDirectory, WorkspaceDirectory, Language,
    Selection, SelectionLineStart, SelectionLineEnd,
}

let VARIABLES: Named<Variable>[11] = [
    Named { "cursor_line", Variable.CursorLine },
    Named { "cursor_column", Variable.CursorColumn },
    Named { "buffer_name", Variable.BufferName },
    Named { "file_path_absolute", Variable.FilePathAbsolute },
    Named { "line_ending", Variable.LineEnding },
    Named { "current_working_directory", Variable.CurrentWorkingDirectory },
    Named { "workspace_directory", Variable.WorkspaceDirectory },
    Named { "language", Variable.Language },
    Named { "selection", Variable.Selection },
    Named { "selection_line_start", Variable.SelectionLineStart },
    Named { "selection_line_end", Variable.SelectionLineEnd },
];

fn expand_variable(e: const editor::Editor&, name: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    let variable, known = VARIABLES.named(name);
    if !known { format(err, "unknown variable '", name, "'"); return false; }
    let doc .= e.docs[e.doc];
    let text = editor::active_text(e);
    let range = e.ranges[e.primary];
    match variable {
        CursorLine => format(out, hx::line_number(text, editor::cursor(e), doc.revision)+1),
        CursorColumn => format(out, hx::raw_col(text, editor::cursor(e), doc.revision)+1),
        BufferName => if doc.path.len == 0 { out.append("[scratch]"); } else {
            var short: u8[>..] = [];
            encoding::append_lossy(path::display(doc.path, e.cwd, short), out);
        },
        FilePathAbsolute => encoding::append_lossy(if doc.path.len == 0 { e.cwd[..] } else { doc.path[..] }, out),
        LineEnding => out.append(editor::eol(doc)),
        CurrentWorkingDirectory => encoding::append_lossy(e.cwd, out),
        WorkspaceDirectory => encoding::append_lossy(e.root, out),
        Language => out.append(syntax::language_name(doc.language)),
        Selection => out.append(hx::fragment(text, range)),
        SelectionLineStart => { let first, _ = hx::line_range(text, range, doc.revision); format(out, first+1); },
        SelectionLineEnd => { let _, last = hx::line_range(text, range, doc.revision); format(out, last+1); },
    }
    true
}

fn expand_register(e: const editor::Editor&, name: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    if name.len == 0 { err.append("Missing register name"); return false; }
    let ch, end = hx::decode_char(name, 0);
    if end != name.len {
        err.append("Invalid register ");
        err.push(96);
        err.append(name);
        err.push(96);
        err.append(": should only be a single character");
        return false;
    }
    var values = reg::Values {};
    editor::read_register(e, ch, values);
    reg::join(values, "", out);
    return true;
}

fn expand_unicode(content: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    let start = if content.len > 0 && content[0] == '+' { 1 } else { 0 };
    var ch = 0;
    for i in start..content.len {
        let digit = ascii::hex_value(content[i]);
        if digit < 0 { ch = -1; break; }
        ch = ch * 16 + digit;
        if ch > 0x10FFFF { break; }
    }
    if start == content.len || ch < 0 || ch > 0x10FFFF || (ch >= 0xD800 && ch <= 0xDFFF) {
        format(err, "could not interpret '", content, "' as a Unicode character code");
        return false;
    }
    push_utf8(out, ch);
    return true;
}

fn run_expansion(e: const editor::Editor&, command: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    if contains(command, 0) || !string_list::usable(e.config.shell) || !string_list::usable(e.config.shell_args) {
        err.append("Failed to start shell: nul byte found in provided data");
        return false;
    }
    var args: u8[>..] = [];
    args.append(e.config.shell_args);
    args.append(command);
    args.push(0);
    var result: u8[>..] = [];
    var errors: u8[>..] = [];
    let status = proc::run(e.config.shell, args, e.cwd, "", result, errors, proc::Mode.Shell);
    if status < 0 {
        if status == -27 { err.append("Shell output exceeds size limit"); }
        else { err.append("Failed to start shell: "); path::os_error(err, status); }
        return false;
    }
    // A nonzero exit status still supplies its stdout. Strip exactly one
    // LF or CRLF and decode malformed bytes with replacement characters.
    if result.len > 0 && result[result.len - 1] == '\n' {
        result.pop_n(1);
        if result.len > 0 && result[result.len - 1] == '\r' { result.pop_n(1); }
    }
    let first = out.len;
    if encoding::append_lossy_checked(result, out) { return true; }
    out.pop_n(out.len-first);
    err.append("Shell output exceeds size limit");
    return false;
}

fn expand_atom(e: const editor::Editor&, kind: TokenKind, value: const u8[:],
               out: u8[>..]&, err: u8[>..]&) -> bool {
    if kind == TokenKind.Variable { return expand_variable(e, value, out, err); }
    if kind == TokenKind.Unicode { return expand_unicode(value, out, err); }
    if kind == TokenKind.Register { return expand_register(e, value, out, err); }
    out.append(value);
    return true;
}

struct Frame {
    start: i64,
    pos: i64,
    end: i64,
    output: i64,
}

// Save an input and output offset for each enclosing shell expansion. This
// makes nested command substitution independent of the Wasm call stack.
fn expand(e: const editor::Editor&, text: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    var stack: Frame[>..] = [];
    var source: u8[>..] = [];
    source.append(text);
    var frame = Frame { start: 0, pos: 0, end: text.len, output: out.len };
    var content: u8[>..] = [];
    while true {
        var p = frame.pos;
        while p < frame.end && source[p] != '%' { p += 1; }
        if p == frame.end {
            let from = if out.len == frame.output { frame.start } else { frame.pos };
            out.append(source[from..frame.end]);
            if stack.len == 0 { return true; }
            content.clear();
            content.append(out[frame.output..]);
            out.pop_n(out.len - frame.output);
            source.pop_n(source.len - frame.start);
            if !run_expansion(e, content, out, err) { return false; }
            frame = stack.pop();
            continue;
        }
        out.append(source[frame.pos..p]);
        if p + 1 < frame.end && source[p + 1] == '%' {
            out.push('%');
            frame.pos = p + 2;
            continue;
        }
        content.clear();
        let token = percent_token(source[..frame.end], p, true, content, err);
        if token.kind == TokenKind.Invalid { return false; }
        frame.pos = p;
        if token.kind == TokenKind.Shell {
            stack.push(frame);
            let start = source.len;
            source.append(content);
            frame = Frame { start: start, pos: start, end: source.len, output: out.len };
        } else if !expand_atom(e, token.kind, content, out, err) { return false; }
    }
    return true;
}

fn expand_token(e: const editor::Editor&, kind: TokenKind, value: const u8[:],
                out: u8[>..]&, err: u8[>..]&) -> bool {
    if kind == TokenKind.Expand { return expand(e, value, out, err); }
    if kind == TokenKind.Shell {
        var command: u8[>..] = [];
        if !expand(e, value, command, err) { return false; }
        return run_expansion(e, command, out, err);
    }
    return expand_atom(e, kind, value, out, err);
}

fn parse(e: const editor::Editor&, line: const u8[:], arguments: reg::Values&, err: u8[>..]&,
         raw_after: i64) -> bool {
    var pos = 0;
    var content: u8[>..] = [];
    var value: u8[>..] = [];
    while pos < line.len {
        let raw = raw_after >= 0 && arguments.items.len >= raw_after;
        let token = next_token(line, pos, raw, true, content, err);
        if token.kind == TokenKind.End { break; }
        value.clear();
        if token.kind == TokenKind.Invalid || !expand_token(e, token.kind, content, value, err) { return false; }
        reg::add(arguments, value);
    }
    return true;
}

fn parse(e: const editor::Editor&, line: const u8[:], arguments: reg::Values&, err: u8[>..]&) -> bool {
    return parse(e, line, arguments, err, -1);
}
