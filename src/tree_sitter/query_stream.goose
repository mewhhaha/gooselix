// The Stream part of tree-sitter/lib/src/query.c. The original decodes code
// points, but its character classes only accept ASCII in the C locale. No
// byte of a multibyte character equals an ASCII one, so bytes give the
// same tokens and offsets.
namespace query;
import std;

struct QueryStream { source: const u8[:], at: i64 = 0, next: u8 = 0 }

fn stream_new(source: const u8[:]) -> QueryStream {
    QueryStream { source: source, at: 0, next: if source.len > 0 { source[0] } else { 0 } }
}

// Report whether there is another character. The end reads as NUL.
fn advance(s: QueryStream&) -> bool {
    if s.at < s.source.len { s.at += 1; }
    s.next = if s.at < s.source.len { s.source[s.at] } else { 0 };
    s.at < s.source.len
}

fn rewind(s: QueryStream&, at: i64) {
    s.at = at;
    s.next = if at < s.source.len { s.source[at] } else { 0 };
}

fn is_space(ch: u8) -> bool { ch == ' ' || (ch >= '\t' && ch <= '\r') }

fn skip_whitespace(s: QueryStream&) {
    loop {
        if is_space(s.next) { advance(s); continue; }
        if s.next != ';' { return; }
        // A NUL byte also ends a comment.
        advance(s);
        while s.next != 0 && s.next != '\n' { if !advance(s) { break; } }
    }
}

fn at_identifier(s: const QueryStream&) -> bool {
    ascii::is_alnum(s.next) || s.next == '_' || s.next == '-'
}

fn scan_identifier(s: QueryStream&) -> const u8[:] {
    let start = s.at;
    advance(s);
    while at_identifier(s) || s.next == '.' { advance(s); }
    s.source[start..s.at]
}

// The caller has seen the opening quote. A failure returns to it.
fn string_literal(s: QueryStream&, out: u8[>..]&) -> bool {
    let start = s.at;
    out.clear();
    while advance(s) {
        if s.next == '"' { advance(s); return true; }
        if s.next == '\n' { break; }
        if s.next != '\\' { out.push(s.next); continue; }
        if !advance(s) { break; }
        out.push(match s.next {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '0' => 0,
            _ => s.next,
        });
    }
    rewind(s, start);
    false
}
