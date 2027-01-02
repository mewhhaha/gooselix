// The grammar of toml_parser 1.1.2 (MIT, see LICENSE-toml_parser), which
// Helix uses for config.toml and languages.toml. The reader accepts what
// this pass accepts. Its first fault explains a rejected document in the
// words of the toml crate, with the span that the message underlines.
namespace toml;
import std;
import loader.toml_number;

struct Fault {
    start: i64 = -1,
    end: i64 = -1,
    message: u8[..256] = "",
}

const END = 0;
const LITERAL_BLOCK = 1;
const BASIC_BLOCK = 2;
const ATOM = 3;
struct Token { kind: i64 = END, start: i64 = 0, end: i64 = 0 }

const MAX_NESTING = 80;
struct Grammar {
    next: Token = Token {},
    // The end of the last token which is not blank or a comment.
    last: i64 = 0,
    depth: i64 = 0,
    fault: Fault = Fault {},
    // Keys and scalars are decoded after the grammar. Their first fault
    // is reported only if the grammar has none.
    late: Fault = Fault {},
}

fn set_fault(f: Fault&, message: const u8[:], expected: const u8[:], start: i64, end: i64) {
    if f.start >= 0 { return; }
    f.start = start;
    f.end = end;
    f.message.append(message);
    if expected.len > 0 { format(f.message, ", expected ", expected); }
}

fn fail(g: Grammar&, message: const u8[:], expected: const u8[:], start: i64, end: i64) {
    set_fault(g.fault, message, expected, start, end);
}

fn late(g: Grammar&, message: const u8[:], expected: const u8[:], start: i64, end: i64) {
    set_fault(g.late, message, expected, start, end);
}

fn blank(c: u8) -> bool { c == ' ' || c == '\t' }

// A quoted string stops at the end of its line when the quote is missing.
fn quoted_token(text: const u8[:], at: i64) -> Token {
    let quote = text[at];
    let multiline = at+2 < text.len && text[at+1] == quote && text[at+2] == quote;
    let kind = if !multiline { quote as i64 } else if quote == '"' { BASIC_BLOCK } else { LITERAL_BLOCK };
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

fn lex(text: const u8[:], at: i64) -> Token {
    if at >= text.len { return Token { END, text.len, text.len }; }
    let c = text[at];
    if c == '"' || c == '\'' { return quoted_token(text, at); }
    var p = at+1;
    if contains(".=,[]{}\n", c) { return Token { c, at, p }; }
    if blank(c) {
        while p < text.len && blank(text[p]) { p += 1; }
        return Token { ' ', at, p };
    }
    if c == '\r' { return Token { '\n', at, if p < text.len && text[p] == '\n' { p+1 } else { p } }; }
    if c == '#' {
        while p < text.len && text[p] != '\r' && text[p] != '\n' { p += 1; }
        return Token { c, at, p };
    }
    while p < text.len && !contains(".=,[]{} \t#\r\n", text[p]) { p += 1; }
    Token { ATOM, at, p }
}

fn check_trivia(text: const u8[:], g: Grammar&, t: Token) {
    if t.kind == '#' {
        for i in t.start..t.end {
            if (text[i] < 32 && text[i] != '\t') || text[i] == 127 {
                fail(g, "invalid comment character", "printable characters", i, i);
            }
        }
    } else if t.kind == '\n' && text[t.end-1] == '\r' {
        fail(g, "carriage return must be followed by newline", "newline", t.end, t.end);
    }
}

fn take(text: const u8[:], g: Grammar&) -> Token {
    let t = g.next;
    g.next = lex(text, t.end);
    if t.kind == ' ' || t.kind == '#' || t.kind == '\n' { check_trivia(text, g, t); }
    else if t.kind != END { g.last = t.end; }
    t
}

fn take_blank(text: const u8[:], g: Grammar&) {
    if g.next.kind == ' ' { let _ = take(text, g); }
}

fn block_newline(raw: const u8[:]) -> i64 {
    if raw.len > 3 && raw[3] == '\n' { return 4; }
    if raw.len > 4 && raw[3] == '\r' && raw[4] == '\n' { return 5; }
    3
}

fn check_literal(raw: const u8[:], at: i64, g: Grammar&, multiline: bool) {
    let name = if multiline { "invalid multi-line literal string" } else { "invalid literal string" };
    let end = raw.len-(if multiline { 3 } else { 1 });
    let first = if multiline { block_newline(raw) } else { 1 };
    if end < first || !ends_with(raw, if multiline { "'''" } else { "'" }) {
        late(g, name, "\x60'\x60", at+raw.len, at+raw.len);
        return;
    }
    for p in first..end {
        let c = raw[p];
        if multiline && c == '\r' {
            if p+1 == end || raw[p+1] != '\n' {
                late(g, "carriage return must be followed by newline", "newline", at+p+1, at+p+1);
            }
        } else if c == 127 || (c < 32 && c != '\t' && !(multiline && c == '\n')) {
            late(g, name, if multiline { "non-single-quote characters" } else { "non-single-quote visible characters" }, at+p, at+p);
        }
    }
}

fn plain_basic(c: u8, multiline: bool) -> bool {
    if c == '"' || c == '\n' { return multiline; }
    c == '\t' || (c >= 32 && c != '\\' && c != 127)
}

fn check_escape(raw: const u8[:], at: i64, start: i64, end: i64, g: Grammar&) -> i64 {
    let id = if start < end { raw[start] } else { 0 };
    let count = if id == 'x' { 2 } else if id == 'u' { 4 } else if id == 'U' { 8 } else { 0 };
    if count == 0 {
        if id != 0 && contains("befnrt\\\"", id) { return start+1; }
        late(g, "missing escaped value",
             "\x60b\x60, \x60e\x60, \x60f\x60, \x60n\x60, \x60r\x60, \x60\\\x60, \x60\"\x60, \x60x\x60, \x60u\x60, \x60U\x60",
             at+start, at+start);
        return end;
    }
    var p = start+1;
    while p < end && p < start+1+count && parse_digit(raw[p], 16) >= 0 { p += 1; }
    if p != start+1+count {
        late(g, "too few unicode value digits", "unicode hexadecimal value", at+p, at+p);
    } else {
        let ch, _ = parse_int(raw[start+1..p], 16);
        if ch > 0x10ffff || (ch >= 0xd800 && ch <= 0xdfff) {
            late(g, "invalid value", "unicode hexadecimal value", at+start+1, at+start+1);
        }
    }
    p
}

// A backslash can hide a line break and all blanks after it.
fn check_continuation(raw: const u8[:], at: i64, start: i64, end: i64, g: Grammar&) -> i64 {
    var p = start;
    while p < end && blank(raw[p]) { p += 1; }
    if p == end || (raw[p] != '\n' && raw[p] != '\r') {
        late(g, "invalid multi-line basic string", "newline", at+p, at+p);
        return end;
    }
    while p < end && (blank(raw[p]) || raw[p] == '\n' || raw[p] == '\r') {
        if raw[p] == '\r' && (p+1 == end || raw[p+1] != '\n') {
            late(g, "carriage return must be followed by newline", "newline", at+p+1, at+p+1);
        }
        p += 1;
    }
    p
}

fn check_basic(raw: const u8[:], at: i64, g: Grammar&, multiline: bool) {
    let name = if multiline { "invalid multi-line basic string" } else { "invalid basic string" };
    let end = raw.len-(if multiline { 3 } else { 1 });
    var p = if multiline { block_newline(raw) } else { 1 };
    if end < p || !ends_with(raw, if multiline { "\"\"\"" } else { "\"" }) {
        late(g, name, "\x60\"\x60", at+raw.len, at+raw.len);
        return;
    }
    while p < end {
        let c = raw[p];
        if plain_basic(c, multiline) { p += 1; }
        else if c == '\\' {
            p += 1;
            let hidden = multiline && p < end && (blank(raw[p]) || raw[p] == '\r' || raw[p] == '\n');
            p = if hidden { check_continuation(raw, at, p, end, g) } else { check_escape(raw, at, p, end, g) };
        } else if multiline && c == '\r' {
            p += 1;
            if p == end || raw[p] != '\n' {
                late(g, "carriage return must be followed by newline", "newline", at+p, at+p);
            }
        } else {
            let start = p;
            while p < end && !plain_basic(raw[p], multiline) && raw[p] != '\\' && !(multiline && raw[p] == '\r') { p += 1; }
            late(g, name, if multiline { "\x60\\\x60, characters" } else { "non-double-quote visible characters, \x60\\\x60" },
                 at+start, at+p);
        }
    }
}

fn check_string(raw: const u8[:], at: i64, kind: i64, g: Grammar&) {
    if kind == '"' || kind == BASIC_BLOCK { check_basic(raw, at, g, kind == BASIC_BLOCK); }
    else { check_literal(raw, at, g, kind == LITERAL_BLOCK); }
}

fn missing_key(g: Grammar&, at: i64) {
    late(g, "unquoted keys cannot be empty", "letters, numbers, \x60-\x60, \x60_\x60", at, at);
}

fn check_key(text: const u8[:], g: Grammar&, t: Token) {
    let raw = text[t.start..t.end];
    if t.kind == BASIC_BLOCK {
        late(g, "keys cannot be multi-line basic strings", "basic string, literal string", t.start, t.end);
    } else if t.kind == LITERAL_BLOCK {
        late(g, "keys cannot be multi-line literal strings", "basic string, literal string", t.start, t.end);
    } else if t.kind != ATOM { check_string(raw, t.start, t.kind, g); }
    else {
        for c, i in raw {
            if ascii::is_alnum(c) || c == '-' || c == '_' { continue; }
            var end = i+1;
            while end < raw.len && !ascii::is_alnum(raw[end]) && raw[end] != '-' && raw[end] != '_' { end += 1; }
            late(g, "invalid unquoted key", "letters, numbers, \x60-\x60, \x60_\x60", t.start+i, t.start+end);
            return;
        }
    }
}

fn text_token(kind: i64) -> bool {
    kind == '"' || kind == '\'' || kind == ATOM || kind == BASIC_BLOCK || kind == LITERAL_BLOCK
}

// simple-key *( ws "." ws simple-key ). An absent component is an empty
// key. Return false if the last component is absent.
fn check_keys(text: const u8[:], g: Grammar&) -> bool {
    loop {
        take_blank(text, g);
        let found = text_token(g.next.kind);
        if found {
            check_key(text, g, take(text, g));
            take_blank(text, g);
        } else { missing_key(g, g.next.start); }
        if g.next.kind != '.' { return found; }
        let _ = take(text, g);
    }
}

fn check_line_end(text: const u8[:], g: Grammar&) {
    take_blank(text, g);
    let t = take(text, g);
    if t.kind == '#' { let _ = take(text, g); }
    else if t.kind != '\n' && t.kind != END {
        fail(g, "unexpected key or value", "newline, \x60#\x60", t.start, t.start);
    }
}

fn check_header(text: const u8[:], g: Grammar&) {
    let _ = take(text, g);
    let list = g.next.kind == '[';
    if list { let _ = take(text, g); }
    let named = check_keys(text, g);
    if g.next.kind != ']' {
        // An absent key already explains the header.
        if named {
            fail(g, if list { "unclosed array table" } else { "unclosed table" },
                 if list { "\x60]]\x60" } else { "\x60]\x60" }, g.last, g.last);
        }
        while g.next.kind != '\n' && g.next.kind != END { let _ = take(text, g); }
        return;
    }
    let close = take(text, g);
    if list {
        if g.next.kind != ']' { fail(g, "unclosed array table", "\x60]\x60", close.end, close.end); return; }
        let _ = take(text, g);
    }
    check_line_end(text, g);
}

fn check_scalar(text: const u8[:], g: Grammar&) {
    let t = take(text, g);
    if t.kind != ATOM && t.kind != '.' {
        check_string(text[t.start..t.end], t.start, t.kind, g);
        return;
    }
    var end = t.end;
    loop {
        // Only a date and its time can be separated by blanks.
        if g.next.kind == ' ' {
            if lex(text, g.next.end).kind != ATOM { break; }
            let _ = take(text, g);
        } else if g.next.kind != ATOM && g.next.kind != '.' { break; }
        end = take(text, g).end;
    }
    check_unquoted(text[t.start..end], t.start, g);
}

recursive fn check_array(text: const u8[:], g: Grammar&) {
    var separated = true;
    while g.fault.start < 0 {
        let kind = g.next.kind;
        if kind == END { fail(g, "unclosed array", "\x60]\x60", g.last, g.last); }
        else if kind == ' ' || kind == '#' || kind == '\n' { let _ = take(text, g); }
        else if kind == ']' { let _ = take(text, g); return; }
        else if kind == '=' {
            fail(g, "unexpected \x60=\x60 in array", "value, \x60]\x60", g.next.start, g.next.end);
        } else if kind == ',' {
            if separated { fail(g, "extra comma in array", "value", g.next.start, g.next.end); }
            separated = true;
            let _ = take(text, g);
        } else {
            if !separated {
                fail(g, "missing comma between array elements", "\x60,\x60", g.next.start, g.next.start);
            }
            check_value(text, g);
            separated = false;
        }
    }
}

enum Need { Key, Equals, Value, Comma }

fn needed(n: Need) -> const u8[:] {
    match n { Key => "key", Equals => "\x60=\x60", Value => "value", Comma => "\x60,\x60", }
}

fn misplaced(kind: i64, need: Need) -> const u8[:] {
    if kind == ',' { return if need != Need.Comma { "extra comma in inline table" } else { "" }; }
    if kind == '=' {
        return if need == Need.Value || need == Need.Comma { "extra assignment between key-value pairs" } else { "" };
    }
    if kind == ']' { return if need != Need.Value { "invalid inline table element" } else { "" }; }
    if need == Need.Equals { return "missing assignment between key-value pairs"; }
    if kind == '{' || kind == '[' {
        return if need != Need.Value { "missing key for inline table element" } else { "" };
    }
    if need == Need.Comma { "missing comma between key-value pairs" } else { "" }
}

recursive fn check_inline(text: const u8[:], g: Grammar&) {
    var need = Need.Key;
    while g.fault.start < 0 {
        let t = g.next;
        if t.kind == ' ' || t.kind == '#' || t.kind == '\n' { let _ = take(text, g); continue; }
        if t.kind == '}' || t.kind == END {
            // The value of a key without one is an empty string.
            let at = if t.kind == END { g.last } else { t.start };
            if need == Need.Equals || need == Need.Value { check_literal("", at, g, false); }
            if t.kind == END { fail(g, "unclosed inline table", "\x60}\x60", at, at); }
            let _ = take(text, g);
            return;
        }
        let problem = misplaced(t.kind, need);
        if problem.len > 0 { fail(g, problem, needed(need), t.start, t.start); return; }
        if need == Need.Value { check_value(text, g); need = Need.Comma; }
        else if t.kind == ',' { let _ = take(text, g); need = Need.Key; }
        else if t.kind == '=' {
            if need == Need.Key { missing_key(g, t.start); }
            let _ = take(text, g);
            need = Need.Value;
        } else { let _ = check_keys(text, g); need = Need.Equals; }
    }
}

recursive fn check_value(text: const u8[:], g: Grammar&) {
    let t = g.next;
    if t.kind == '=' { fail(g, "extra \x60=\x60", "nothing", t.start, t.end); }
    else if t.kind == '}' { fail(g, "missing inline table opening", "\x60{\x60", t.start, t.start); }
    else if t.kind == ']' { fail(g, "missing array opening", "\x60[\x60", t.start, t.start); }
    else if t.kind == '{' || t.kind == '[' {
        if g.depth == MAX_NESTING { fail(g, "cannot recurse further; max recursion depth met", "", t.start, t.end); return; }
        let _ = take(text, g);
        g.depth += 1;
        if t.kind == '{' { check_inline(text, g); } else { check_array(text, g); }
        g.depth -= 1;
    } else if text_token(t.kind) || t.kind == '.' { check_scalar(text, g); }
    else { check_unquoted("", t.start, g); }
}

fn check_assignment(text: const u8[:], g: Grammar&) {
    if g.next.kind == '=' { missing_key(g, g.next.start); }
    else {
        let named = g.next.kind != '.';
        let _ = check_keys(text, g);
        if g.next.kind != '=' {
            fail(g, if named { "key with no value" } else { "missing value for key" }, "\x60=\x60", g.next.start, g.next.start);
            return;
        }
    }
    let _ = take(text, g);
    take_blank(text, g);
    check_value(text, g);
    if g.fault.start < 0 { check_line_end(text, g); }
}

fn check_grammar(text: const u8[:]) -> Fault, bool {
    var g = Grammar {};
    g.next = lex(text, if starts_with(text, "\xef\xbb\xbf") { 3 } else { 0 });
    while g.fault.start < 0 && g.next.kind != END {
        let t = g.next;
        if t.kind == '[' { check_header(text, g); }
        else if t.kind == ']' { fail(g, "missing table open", "\x60[\x60", t.start, t.start); }
        else if t.kind == ',' || t.kind == '{' || t.kind == '}' {
            fail(g, "invalid key-value pair", "key", t.start, t.start);
        } else if t.kind == ' ' || t.kind == '#' || t.kind == '\n' { let _ = take(text, g); }
        else { check_assignment(text, g); }
    }
    if g.fault.start >= 0 { return g.fault, true; }
    return g.late, false;
}
