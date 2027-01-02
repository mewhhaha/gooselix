// Reads TOML into a tree, as toml_parser 1.1.2 and the toml crate do (MIT, see
// LICENSE-toml_parser), which Helix uses for config.toml and languages.toml.
// The first fault explains a rejected document in the words of that crate, with
// the span that the message underlines.
namespace toml;
import std;
import core.chars;
import loader.toml_tree;
import loader.toml_number;
import loader.toml_scalar;

enum Kind {
    End, Blank, Newline, Comment,
    Dot, Equals, Comma, Open, Close, OpenInline, CloseInline,
    // Anything without quotes, such as a key or a number.
    Atom,
    Basic, Literal, BasicBlock, LiteralBlock,
}
struct Token { kind: Kind = Kind.End, start: i64 = 0, end: i64 = 0 }

const MAX_NESTING = 80;
struct Parser {
    tree: Tree&,
    text: const u8[:],
    next: Token = Token {},
    // The end of the last token which is not blank or a comment.
    last: i64 = 0,
    depth: i64 = 0,
    // What breaks the grammar anywhere comes first. Then it counts whether a
    // key or scalar is invalid, or a key is defined twice. Nothing more
    // is added to the tree after that, and an invalid key or scalar explains
    // an item better than a name which was used before it.
    fault: Fault = Fault {},
    late: Fault = Fault {},
    clash: Fault = Fault {},
}

fn set_fault(f: Fault&, message: const u8[:], expected: const u8[:], start: i64, end: i64) {
    if f.start >= 0 { return; }
    f.start = start;
    f.end = end;
    f.message.append(message);
    if expected.len > 0 { format(f.message, ", expected ", expected); }
}

fn fail(p: Parser&, message: const u8[:], expected: const u8[:], start: i64, end: i64) {
    set_fault(p.fault, message, expected, start, end);
}

fn late(p: Parser&, message: const u8[:], expected: const u8[:], start: i64, end: i64) {
    set_fault(p.late, message, expected, start, end);
}

fn blank(c: u8) -> bool { c == ' ' || c == '\t' }

// A quoted string stops at the end of its line when the quote is missing.
fn quoted_token(text: const u8[:], at: i64) -> Token {
    let quote = text[at];
    let multiline = at+2 < text.len && text[at+1] == quote && text[at+2] == quote;
    let kind = if quote == '"' { if multiline { Kind.BasicBlock } else { Kind.Basic } }
               else { if multiline { Kind.LiteralBlock } else { Kind.Literal } };
    var p = at+(if multiline { 3 } else { 1 });
    while p < text.len {
        let c = text[p];
        if !multiline && c == '\n' { break; }
        if quote == '"' && c == '\\' {
            p += 1;
            if p < text.len && (text[p] == '\\' || text[p] == '"') { p += 1; }
            continue;
        }
        p += 1;
        if c != quote { continue; }
        if !multiline { break; }
        if p+1 < text.len && text[p] == quote && text[p+1] == quote {
            p += 2;
            for _ in 2 { if p < text.len && text[p] == quote { p += 1; } }
            break;
        }
    }
    Token { kind, at, p }
}

fn punctuation(c: u8) -> Kind {
    match c {
        '.' => Kind.Dot, '=' => Kind.Equals, ',' => Kind.Comma, '[' => Kind.Open, ']' => Kind.Close,
        '{' => Kind.OpenInline, '}' => Kind.CloseInline, '\n' => Kind.Newline,
        ' ', '\t' => Kind.Blank, '#' => Kind.Comment, '\r' => Kind.Newline,
        _ => Kind.Atom,
    }
}

fn lex(text: const u8[:], at: i64) -> Token {
    if at >= text.len { return Token { Kind.End, text.len, text.len }; }
    let c = text[at];
    if c == '"' || c == '\'' { return quoted_token(text, at); }
    let kind = punctuation(c);
    var p = at+1;
    match kind {
        Atom => { while p < text.len && punctuation(text[p]) == Kind.Atom { p += 1; } },
        Blank => { while p < text.len && blank(text[p]) { p += 1; } },
        Comment => { while p < text.len && text[p] != '\r' && text[p] != '\n' { p += 1; } },
        Newline => { if c == '\r' && p < text.len && text[p] == '\n' { p += 1; } },
        _ => {},
    }
    Token { kind, at, p }
}

fn trivia(kind: Kind) -> bool { kind == Kind.Blank || kind == Kind.Comment || kind == Kind.Newline }
fn quoted_kind(kind: Kind) -> bool {
    kind == Kind.Basic || kind == Kind.Literal || kind == Kind.BasicBlock || kind == Kind.LiteralBlock
}

fn check_trivia(p: Parser&, t: Token) {
    if t.kind == Kind.Comment {
        for c, i in p.text[t.start..t.end] {
            if (c < 32 && c != '\t') || c == 127 {
                fail(p, "invalid comment character", "printable characters", t.start+i, t.start+i);
            }
        }
    } else if t.kind == Kind.Newline && p.text[t.end-1] == '\r' {
        fail(p, "carriage return must be followed by newline", "newline", t.end, t.end);
    }
}

fn take(p: Parser&) -> Token {
    let t = p.next;
    p.next = lex(p.text, t.end);
    if trivia(t.kind) { check_trivia(p, t); } else if t.kind != Kind.End { p.last = t.end; }
    t
}

fn take_blank(p: Parser&) { if p.next.kind == Kind.Blank { let _ = take(p); } }

fn building(p: const Parser&) -> bool { p.late.start < 0 && p.clash.start < 0 }

// Where the text of a multi-line string starts, without the line break after the quotes.
fn block_start(raw: const u8[:]) -> i64 {
    if raw.len > 3 && raw[3] == '\n' { return 4; }
    if raw.len > 4 && raw[3] == '\r' && raw[4] == '\n' { return 5; }
    3
}

fn read_literal(p: Parser&, raw: const u8[:], at: i64, multiline: bool, out: u8[>..]&) {
    let name = if multiline { "invalid multi-line literal string" } else { "invalid literal string" };
    let end = raw.len-(if multiline { 3 } else { 1 });
    let first = if multiline { block_start(raw) } else { 1 };
    if end < first || !ends_with(raw, if multiline { "'''" } else { "'" }) {
        late(p, name, "\x60'\x60", at+raw.len, at+raw.len);
        return;
    }
    for i in first..end {
        let c = raw[i];
        if multiline && c == '\r' {
            if i+1 == end || raw[i+1] != '\n' {
                late(p, "carriage return must be followed by newline", "newline", at+i+1, at+i+1);
            }
        } else if c == 127 || (c < 32 && c != '\t' && !(multiline && c == '\n')) {
            late(p, name, if multiline { "non-single-quote characters" } else { "non-single-quote visible characters" }, at+i, at+i);
        }
    }
    out.append(raw[first..end]);
}

fn plain_basic(c: u8, multiline: bool) -> bool {
    if c == '"' || c == '\n' { return multiline; }
    c == '\t' || (c >= 32 && c != '\\' && c != 127)
}

fn simple_escape(c: u8) -> u8, bool {
    match c {
        'b' => { return 8, true; }, 'e' => { return 27, true; }, 'f' => { return 12, true; },
        'n' => { return '\n', true; }, 'r' => { return '\r', true; }, 't' => { return '\t', true; },
        '\\', '"' => { return c, true; },
        _ => { return 0, false; },
    }
}

// Reads the rest of an escape sequence from START and returns its end.
fn read_escape(p: Parser&, raw: const u8[:], at: i64, start: i64, end: i64, out: u8[>..]&) -> i64 {
    let id = if start < end { raw[start] } else { 0 };
    let c, known = simple_escape(id);
    if known { out.push(c); return start+1; }
    let count = if id == 'x' { 2 } else if id == 'u' { 4 } else if id == 'U' { 8 } else { 0 };
    if count == 0 {
        late(p, "missing escaped value",
             "\x60b\x60, \x60e\x60, \x60f\x60, \x60n\x60, \x60r\x60, \x60\\\x60, \x60\"\x60, \x60x\x60, \x60u\x60, \x60U\x60",
             at+start, at+start);
        return end;
    }
    var i = start+1;
    while i < end && i < start+1+count && parse_digit(raw[i], 16) >= 0 { i += 1; }
    if i != start+1+count {
        late(p, "too few unicode value digits", "unicode hexadecimal value", at+i, at+i);
        return i;
    }
    let ch, _ = parse_int(raw[start+1..i], 16);
    if ch > 0x10ffff || (ch >= 0xd800 && ch <= 0xdfff) {
        late(p, "invalid value", "unicode hexadecimal value", at+start+1, at+start+1);
    } else { push_utf8(out, ch); }
    i
}

// A backslash can hide a line break and all blanks after it.
fn skip_hidden(p: Parser&, raw: const u8[:], at: i64, start: i64, end: i64) -> i64 {
    var i = start;
    while i < end && blank(raw[i]) { i += 1; }
    if i == end || (raw[i] != '\n' && raw[i] != '\r') {
        late(p, "invalid multi-line basic string", "newline", at+i, at+i);
        return end;
    }
    while i < end && (blank(raw[i]) || raw[i] == '\n' || raw[i] == '\r') {
        if raw[i] == '\r' && (i+1 == end || raw[i+1] != '\n') {
            late(p, "carriage return must be followed by newline", "newline", at+i+1, at+i+1);
        }
        i += 1;
    }
    i
}

fn read_basic(p: Parser&, raw: const u8[:], at: i64, multiline: bool, out: u8[>..]&) {
    let name = if multiline { "invalid multi-line basic string" } else { "invalid basic string" };
    let end = raw.len-(if multiline { 3 } else { 1 });
    var i = if multiline { block_start(raw) } else { 1 };
    if end < i || !ends_with(raw, if multiline { "\"\"\"" } else { "\"" }) {
        late(p, name, "\x60\"\x60", at+raw.len, at+raw.len);
        return;
    }
    loop {
        var start = i;
        while i < end && plain_basic(raw[i], multiline) { i += 1; }
        out.append(raw[start..i]);
        if i == end { return; }
        if raw[i] == '\\' {
            i += 1;
            let hidden = multiline && i < end && (blank(raw[i]) || raw[i] == '\r' || raw[i] == '\n');
            i = if hidden { skip_hidden(p, raw, at, i, end) } else { read_escape(p, raw, at, i, end, out) };
        } else if multiline && raw[i] == '\r' {
            out.push('\r');
            i += 1;
            if i == end || raw[i] != '\n' {
                late(p, "carriage return must be followed by newline", "newline", at+i, at+i);
            }
        } else {
            start = i;
            while i < end && !plain_basic(raw[i], multiline) && raw[i] != '\\' && !(multiline && raw[i] == '\r') { i += 1; }
            late(p, name, if multiline { "\x60\\\x60, characters" } else { "non-double-quote visible characters, \x60\\\x60" },
                 at+start, at+i);
        }
    }
}

// Appends what a quoted token stands for.
fn read_string(p: Parser&, t: Token, out: u8[>..]&) {
    let raw = p.text[t.start..t.end];
    match t.kind {
        Basic => { read_basic(p, raw, t.start, false, out); },
        BasicBlock => { read_basic(p, raw, t.start, true, out); },
        Literal => { read_literal(p, raw, t.start, false, out); },
        LiteralBlock => { read_literal(p, raw, t.start, true, out); },
        _ => {},
    }
}

fn missing_key(p: Parser&, at: i64) {
    late(p, "unquoted keys cannot be empty", "letters, numbers, \x60-\x60, \x60_\x60", at, at);
}

fn key_byte(c: u8) -> bool { ascii::is_alnum(c) || c == '-' || c == '_' }

fn check_bare_key(p: Parser&, t: Token) {
    let raw = p.text[t.start..t.end];
    for c, i in raw {
        if key_byte(c) { continue; }
        var end = i+1;
        while end < raw.len && !key_byte(raw[end]) { end += 1; }
        late(p, "invalid unquoted key", "letters, numbers, \x60-\x60, \x60_\x60", t.start+i, t.start+end);
        return;
    }
}

enum Path { Assignment, Header, List }

// One or more keys with dots between them. An absent one counts as empty.
// Returns whether the last one is there, and the entry to which the path leads
// from ROOT, or -1 once the tree is not built any more.
fn read_path(p: Parser&, root: i64, path: Path) -> bool, i64 {
    var id = root;
    loop {
        take_blank(p);
        let t = p.next;
        let found = quoted_kind(t.kind) || t.kind == Kind.Atom;
        var decoded: u8[>..] = [];
        if found {
            let _ = take(p);
            match t.kind {
                Atom => { check_bare_key(p, t); },
                BasicBlock => { late(p, "keys cannot be multi-line basic strings", "basic string, literal string", t.start, t.end); },
                LiteralBlock => { late(p, "keys cannot be multi-line literal strings", "basic string, literal string", t.start, t.end); },
                _ => { read_string(p, t, decoded); },
            }
            take_blank(p);
        } else { missing_key(p, t.start); }
        let more = p.next.kind == Kind.Dot;
        if id >= 0 && building(p) {
            let key = if t.kind == Kind.Atom { p.text[t.start..t.end] } else { decoded[..] };
            id = if more { enter(p, id, key, path, t, root) } else { define(p, id, key, path, t) };
        } else { id = -1; }
        if !more { return found, id; }
        let _ = take(p);
    }
}

fn add_entry(p: Parser&, parent: i64, key: const u8[:], value: Value, at: Token) -> i64 {
    let id = new_entry(p.tree, parent, key, value, span(at.start, at.end));
    // Without a message, the document is too large.
    if id < 0 { set_fault(p.clash, "", "", at.start, at.end); }
    id
}

fn duplicate(p: Parser&, at: Token) -> i64 {
    set_fault(p.clash, "duplicate key", "", at.start, at.end);
    -1
}

// The table KEY on the way to the last key of a path.
fn enter(p: Parser&, parent: i64, key: const u8[:], path: Path, at: Token, root: i64) -> i64 {
    let header = path != Path.Assignment;
    let id = member(p.tree, parent, key);
    if id < 0 { return add_entry(p, parent, key, if header { Value.Implicit } else { Value.Dotted }, at); }
    let entry .= p.tree.entries[id];
    match entry.value {
        Implicit, Dotted => {
            if !header { entry.value = Value.Dotted; }
            return id;
        },
        Table => { if header { return id; } return duplicate(p, at); },
        Tables => { if header { return entry.last; } return duplicate(p, at); },
        Inline => { if p.tree.entries[root].value == Value.Inline { return duplicate(p, at); } },
        _ => {},
    }
    if p.clash.start < 0 {
        set_fault(p.clash, "cannot extend value of type ", "", at.start, at.end);
        format(p.clash.message, type_name(entry.value), " with a dotted key");
    }
    -1
}

// The last key of a path.
fn define(p: Parser&, parent: i64, key: const u8[:], path: Path, at: Token) -> i64 {
    let found = member(p.tree, parent, key);
    if path == Path.List {
        let list = if found < 0 { add_entry(p, parent, key, Value.Tables, at) } else { found };
        if list < 0 { return -1; }
        if p.tree.entries[list].value != Value.Tables { return duplicate(p, at); }
        return add_entry(p, list, "", Value.Table, at);
    }
    let header = path == Path.Header;
    if found < 0 { return add_entry(p, parent, key, if header { Value.Table } else { Value.Bool { false } }, at); }
    let entry .= p.tree.entries[found];
    if !header || entry.value != Value.Implicit { return duplicate(p, at); }
    entry.value = Value.Table;
    entry.name = span(at.start, at.end);
    found
}

fn type_name(value: Value) -> const u8[:] {
    match value {
        Text => "string", Datetime => "datetime", Bool => "boolean", Integer => "integer", Float => "float",
        Tables => "array", Array => "array", Inline => "inline table", _ => "table",
    }
}

fn read_line_end(p: Parser&) {
    take_blank(p);
    let t = take(p);
    if t.kind == Kind.Comment { let _ = take(p); }
    else if t.kind != Kind.Newline && t.kind != Kind.End {
        fail(p, "unexpected key or value", "newline, \x60#\x60", t.start, t.start);
    }
}

// Returns the table that the next lines belong to.
fn read_header(p: Parser&, root: i64) -> i64 {
    let open = take(p);
    let list = p.next.kind == Kind.Open;
    if list { let _ = take(p); }
    let named, id = read_path(p, root, if list { Path.List } else { Path.Header });
    if p.next.kind != Kind.Close {
        // An absent key already explains the header.
        if named {
            fail(p, if list { "unclosed array table" } else { "unclosed table" },
                 if list { "\x60]]\x60" } else { "\x60]\x60" }, p.last, p.last);
        }
        while p.next.kind != Kind.Newline && p.next.kind != Kind.End { let _ = take(p); }
        return -1;
    }
    let close = take(p);
    if list {
        if p.next.kind != Kind.Close { fail(p, "unclosed array table", "\x60]\x60", close.end, close.end); return -1; }
        let _ = take(p);
    }
    if id >= 0 { p.tree.entries[id].source = span(open.start, p.last); }
    read_line_end(p);
    id
}

fn read_unquoted(p: Parser&, first: Token) -> Value {
    var end = first.end;
    loop {
        // Only a date and its time can be separated by blanks.
        if p.next.kind == Kind.Blank {
            if lex(p.text, p.next.end).kind != Kind.Atom { break; }
            let _ = take(p);
        } else if p.next.kind != Kind.Atom && p.next.kind != Kind.Dot { break; }
        end = take(p).end;
    }
    let raw = p.text[first.start..end];
    if raw == "true" { return Value.Bool { true }; }
    if raw == "false" { return Value.Bool { false }; }
    let n, whole = integer(raw);
    if whole { return Value.Integer { n }; }
    let f, decimal = float_value(raw);
    if decimal { return Value.Float { f }; }
    check_unquoted(raw, first.start, p);
    let start = p.tree.data.len;
    if building(p) && !datetime(raw, p.tree.data) { set_fault(p.clash, "", "", first.start, end); }
    Value.Datetime { span(start, p.tree.data.len) }
}

recursive fn read_array(p: Parser&, id: i64) {
    var separated = true;
    while p.fault.start < 0 {
        let t = p.next;
        match t.kind {
            End => { fail(p, "unclosed array", "\x60]\x60", p.last, p.last); },
            Blank, Comment, Newline => { let _ = take(p); },
            Close => { let _ = take(p); return; },
            Equals => { fail(p, "unexpected \x60=\x60 in array", "value, \x60]\x60", t.start, t.end); },
            Comma => {
                if separated { fail(p, "extra comma in array", "value", t.start, t.end); }
                separated = true;
                let _ = take(p);
            },
            _ => {
                if !separated { fail(p, "missing comma between array elements", "\x60,\x60", t.start, t.start); }
                let nameless = Token { Kind.End, 0, 0 };
                read_value(p, if id >= 0 && building(p) { add_entry(p, id, "", Value.Bool { false }, nameless) } else { -1 });
                separated = false;
            },
        }
    }
}

enum Need { Key, Equals, Value, Comma }

fn needed(n: Need) -> const u8[:] {
    match n { Key => "key", Equals => "\x60=\x60", Value => "value", Comma => "\x60,\x60", }
}

fn misplaced(kind: Kind, need: Need) -> const u8[:] {
    match kind {
        Comma => if need != Need.Comma { "extra comma in inline table" } else { "" },
        Equals => if need == Need.Value || need == Need.Comma { "extra assignment between key-value pairs" } else { "" },
        Close => if need != Need.Value { "invalid inline table element" } else { "" },
        OpenInline, Open => if need == Need.Equals { "missing assignment between key-value pairs" }
                            else if need != Need.Value { "missing key for inline table element" } else { "" },
        _ => if need == Need.Equals { "missing assignment between key-value pairs" }
             else if need == Need.Comma { "missing comma between key-value pairs" } else { "" },
    }
}

recursive fn read_inline(p: Parser&, id: i64) {
    var need = Need.Key;
    var child = -1;
    while p.fault.start < 0 {
        let t = p.next;
        if trivia(t.kind) { let _ = take(p); continue; }
        if t.kind == Kind.CloseInline || t.kind == Kind.End {
            // The value of a key without one is an empty string.
            let at = if t.kind == Kind.End { p.last } else { t.start };
            if need == Need.Equals || need == Need.Value { late(p, "invalid literal string", "\x60'\x60", at, at); }
            if t.kind == Kind.End { fail(p, "unclosed inline table", "\x60}\x60", at, at); }
            let _ = take(p);
            return;
        }
        let problem = misplaced(t.kind, need);
        if problem.len > 0 { fail(p, problem, needed(need), t.start, t.start); return; }
        if need == Need.Value { read_value(p, child); need = Need.Comma; }
        else if t.kind == Kind.Comma { let _ = take(p); need = Need.Key; }
        else if t.kind == Kind.Equals {
            if need == Need.Key { missing_key(p, t.start); child = -1; }
            let _ = take(p);
            need = Need.Value;
        } else {
            let _, found = read_path(p, id, Path.Assignment);
            child = found;
            need = Need.Equals;
        }
    }
}

// Reads a value into an entry, or only checks it if that is -1.
recursive fn read_value(p: Parser&, id: i64) {
    let t = p.next;
    var value = Value.Array;
    match t.kind {
        Equals => { fail(p, "extra \x60=\x60", "nothing", t.start, t.end); return; },
        CloseInline => { fail(p, "missing inline table opening", "\x60{\x60", t.start, t.start); return; },
        Close => { fail(p, "missing array opening", "\x60[\x60", t.start, t.start); return; },
        Open, OpenInline => {
            if p.depth == MAX_NESTING { fail(p, "cannot recurse further; max recursion depth met", "", t.start, t.end); return; }
            let _ = take(p);
            p.depth += 1;
            let map = t.kind == Kind.OpenInline;
            if map { value = Value.Inline; }
            if id >= 0 { p.tree.entries[id].value = value; }
            if map { read_inline(p, id); } else { read_array(p, id); }
            p.depth -= 1;
        },
        Atom, Dot => { value = read_unquoted(p, take(p)); },
        Basic, Literal, BasicBlock, LiteralBlock => {
            let start = p.tree.data.len;
            read_string(p, take(p), p.tree.data);
            value = Value.Text { span(start, p.tree.data.len) };
        },
        _ => { check_unquoted("", t.start, p); return; },
    }
    if id < 0 { return; }
    p.tree.entries[id].value = value;
    p.tree.entries[id].source = span(t.start, p.last);
}

fn read_assignment(p: Parser&, parent: i64) {
    var id = -1;
    if p.next.kind == Kind.Equals { missing_key(p, p.next.start); }
    else {
        let named = p.next.kind != Kind.Dot;
        let _, found = read_path(p, parent, Path.Assignment);
        if p.next.kind != Kind.Equals {
            fail(p, if named { "key with no value" } else { "missing value for key" }, "\x60=\x60", p.next.start, p.next.start);
            return;
        }
        id = found;
    }
    let _ = take(p);
    take_blank(p);
    read_value(p, id);
    if p.fault.start < 0 { read_line_end(p); }
}

// Adds a document to a tree and returns its root, or -1 and leaves a fault
// that explain_fault() can write out.
fn document(t: Tree&, text: const u8[:]) -> i64 {
    t.fault = Fault {};
    var p = Parser { tree: t, text: text, .. };
    let valid = text.len <= unix::document_limit()-t.data.len && hx::valid_bytes(text) == text.len;
    let root = if valid { new_entry(t, -1, "", Value.Table) } else { -1 };
    if root >= 0 { t.entries[root].source = span(0, text.len); }
    var parent = root;
    p.next = lex(text, if starts_with(text, "\xef\xbb\xbf") { 3 } else { 0 });
    while p.fault.start < 0 && p.next.kind != Kind.End {
        let t = p.next;
        match t.kind {
            Open => { parent = read_header(p, root); },
            Close => { fail(p, "missing table open", "\x60[\x60", t.start, t.start); },
            Comma, OpenInline, CloseInline => { fail(p, "invalid key-value pair", "key", t.start, t.start); },
            Blank, Comment, Newline => { let _ = take(p); },
            _ => { read_assignment(p, parent); },
        }
        // What follows this item can only break the grammar.
        if p.late.start < 0 && p.clash.start >= 0 { p.late = p.clash; }
    }
    t.fault = if p.fault.start >= 0 { p.fault } else { p.late };
    if t.fault.start < 0 { return root; }
    if t.fault.message.len == 0 { t.fault = Fault {}; }
    -1
}

// Adds a single value, such as an option which is set while the editor runs.
fn value(t: Tree&, text: const u8[:]) -> i64 {
    var p = Parser { tree: t, text: trim(text), .. };
    let id = new_entry(t, -1, "", Value.Implicit);
    p.next = lex(p.text, 0);
    read_value(p, id);
    if p.next.kind != Kind.End || p.fault.start >= 0 || !building(p) { -1 } else { id }
}
