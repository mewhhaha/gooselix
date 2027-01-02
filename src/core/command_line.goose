// Port of helix-core/src/command_line.rs. Tokenization is independent of
// the active editor so completion can inspect incomplete input without
// evaluating variables, registers or shell commands.
namespace cmdline;

import std;

enum TokenKind {
    End, Invalid, Unquoted, Single, Backtick, Expand,
    Variable, Unicode, Shell, Register, ExpansionKind,
}

struct Token {
    kind: TokenKind,
    content_start: i64,
    terminated: bool = false,
}

fn blank(ch: u8) -> bool { ch == ' ' || ch == '\t' }

// Parse the target editor's usize. Ranges and widths use signed offsets,
// so a value larger than the largest possible buffer is saturated.
fn unsigned_number(arg: const u8[:]) -> i64, const u8[:] {
    if arg.len == 0 { return 0, "cannot parse integer from empty string"; }
    var i = if arg[0] == '+' { 1 } else { 0 };
    if i == arg.len { return 0, "invalid digit found in string"; }
    let limit: u64 = 18446744073709551615;
    var n: u64 = 0;
    while i < arg.len {
        if !ascii::is_digit(arg[i]) { return 0, "invalid digit found in string"; }
        let d = (arg[i]-'0') as u64;
        if n > (limit-d)/10 { return 0, "number too large to fit in target type"; }
        n = n*10+d;
        i += 1;
    }
    if n > 9223372036854775807 { return 9223372036854775807, ""; }
    return n as i64, "";
}

fn split_command(line: const u8[:]) -> const u8[:], const u8[:], bool {
    var p = 0;
    while p < line.len && !blank(line[p]) { p += 1; }
    let rest = line[min(p + 1, line.len)..];
    return line[..p], rest, p == 0 || (trim(rest).len == 0 && !blank(line[line.len - 1]));
}

// Serialize a token for the next command-line parser, preserving empty
// strings, spaces, quotes and literal expansion markers.
fn push_quoted(line: u8[>..]&, arg: const u8[:]) {
    if line.len > 0 { line.push(' '); }
    line.push('\'');
    for c in arg {
        if c == '\'' { line.push(c); }
        line.push(c);
    }
    line.push('\'');
}

fn quoted(input: const u8[:], pos: i64&, open: u8, close: u8, out: u8[>..]&) -> bool {
    pos += 1;
    var level = 1;
    while pos < input.len {
        let ch = input[pos];
        pos += 1;
        if ch == close {
            if open == close && pos < input.len && input[pos] == ch { pos += 1; }
            else {
                level -= 1;
                if level == 0 { return true; }
            }
        } else if ch == open { level += 1; }
        out.push(ch);
    }
    return false;
}

fn read_quoted(input: const u8[:], pos: i64&, kind: TokenKind, close: u8, validate: bool,
               content: u8[>..]&, err: u8[>..]&) -> Token {
    let start = pos + 1;
    let open = input[pos];
    let closed = quoted(input, pos, open, close, content);
    if validate && !closed {
        format(err, "unterminated token ", content);
        return Token { kind: TokenKind.Invalid, content_start: start, .. };
    }
    return Token { kind: kind, content_start: start, terminated: closed };
}

fn percent_token(input: const u8[:], pos: i64&, validate: bool, content: u8[>..]&, err: u8[>..]&) -> Token {
    pos += 1;
    let start = pos;
    while pos < input.len && input[pos] >= 'a' && input[pos] <= 'z' { pos += 1; }
    let name = input[start..pos];
    let open: u8 = if pos < input.len { input[pos] } else { 0 };
    var close = open;
    if open == '(' { close = ')'; }
    else if open == '[' { close = ']'; }
    else if open == '{' { close = '}'; }
    else if open == '<' { close = '>'; }
    else if open != '\'' && open != '"' && open != '|' {
        if !validate {
            content.append(name);
            return Token { kind: TokenKind.ExpansionKind, content_start: start, .. };
        }
        if name.len == 0 { err.append("'%' was not properly escaped. Please use '%%'"); }
        else { format(err, "missing a string delimiter after '%", name, "'"); }
        return Token { kind: TokenKind.Invalid, content_start: start, .. };
    }
    var kind = TokenKind.Expand;
    if name.len == 0 { kind = TokenKind.Variable; }
    else if name == "reg" { kind = TokenKind.Register; }
    else if name == "u" { kind = TokenKind.Unicode; }
    else if name == "sh" { kind = TokenKind.Shell; }
    else if validate {
        format(err, "unknown expansion '", name, "'");
        return Token { kind: TokenKind.Invalid, content_start: start, .. };
    }
    return read_quoted(input, pos, kind, close, validate, content, err);
}

fn next_token(input: const u8[:], pos: i64&, raw: bool, validate: bool,
              content: u8[>..]&, err: u8[>..]&) -> Token {
    content.clear();
    while pos < input.len && blank(input[pos]) { pos += 1; }
    let start = pos;
    if pos == input.len { return Token { kind: TokenKind.End, content_start: start, .. }; }
    if raw {
        content.append(input[start..]);
        pos = input.len;
        return Token { kind: TokenKind.Expand, content_start: start, .. };
    }
    let first = input[start];
    if first == '%' { return percent_token(input, pos, validate, content, err); }
    if first == '"' || first == '\'' || first == 96 {
        let kind = if first == '"' { TokenKind.Expand } else if first == 96 { TokenKind.Backtick } else { TokenKind.Single };
        return read_quoted(input, pos, kind, first, validate, content, err);
    }
    // Unix allows escaping the first quote or percent. Elsewhere only
    // whitespace is escaped. A trailing backslash is omitted for completion.
    if first == '\\' && start + 1 < input.len {
        let second = input[start + 1];
        if second == '"' || second == '\'' || second == 96 || second == '%' { pos += 1; }
    }
    while pos < input.len && !blank(input[pos]) {
        let ch = input[pos];
        pos += 1;
        if ch == '\\' {
            if pos == input.len { break; }
            if blank(input[pos]) { content.push(input[pos]); pos += 1; continue; }
        }
        content.push(ch);
    }
    return Token { kind: TokenKind.Unquoted, content_start: start, .. };
}
