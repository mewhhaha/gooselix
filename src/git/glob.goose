// gix-glob 0.26: the patterns of .gitignore, .gitattributes and
// conditional configuration includes. See LICENSE-gitoxide.
namespace git;
import std;

// Limit the time spent on needlessly complex or hostile patterns.
let GLOB_DEPTH: i64 = 64;

// Component and Abort mirror WM_ABORT_TO_STARSTAR and WM_ABORT_ALL in Git.
// They stop an enclosing star from retrying a suffix that cannot match.
enum Wild { Match, Miss, Abort, Component, Deep }

struct Glob {
    start: i64 = 0,
    end: i64 = 0,
    wildcard: i64 = -1,
    negative: bool = false,
    absolute: bool = false,
    directory: bool = false,
    basename: bool = false,
    suffix: bool = false,
}

fn folded(c: u8, fold: bool) -> u8 {
    if fold && c >= 'A' && c <= 'Z' { c + 32 } else { c }
}

fn same_name(a: const u8[:], b: const u8[:], fold: bool = true) -> bool {
    if a.len != b.len { return false; }
    if !fold { return a == b; }
    for i in a.len { if folded(a[i], true) != folded(b[i], true) { return false; } }
    true
}

fn glob_special(c: u8) -> bool { c == '*' || c == '?' || c == '[' || c == '\\' }

fn ascii_blank(c: u8) -> bool { c == ' ' || c == '\t' || c == '\n' || c == 12 || c == '\r' }

fn in_class(name: const u8[:], c: u8, fold: bool) -> bool, bool {
    let lower = c >= 'a' && c <= 'z';
    let upper = c >= 'A' && c <= 'Z';
    let digit = c >= '0' && c <= '9';
    let graph = c > 32 && c < 127;
    if name == "alnum" { return lower || upper || digit, true; }
    if name == "alpha" { return lower || upper, true; }
    if name == "blank" { return ascii_blank(c), true; }
    if name == "cntrl" { return c < 32 || c == 127, true; }
    if name == "digit" { return digit, true; }
    if name == "graph" { return graph, true; }
    if name == "lower" { return lower, true; }
    if name == "print" { return graph || c == ' ', true; }
    if name == "punct" { return graph && !lower && !upper && !digit, true; }
    if name == "space" { return c == ' ', true; }
    if name == "upper" { return upper || (fold && lower), true; }
    if name == "xdigit" { return digit || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'), true; }
    return false, false;
}

fn in_range(c: u8, low: u8, high: u8, fold: bool) -> bool {
    if c >= low && c <= high { return true; }
    if !fold || c < 'a' || c > 'z' { return false; }
    let up = c - 32;
    let a = if low >= 'a' && low <= 'z' { low - 32 } else { low };
    let b = if high >= 'a' && high <= 'z' { high - 32 } else { high };
    return (up <= b && up >= a) || (up <= a && up >= b);
}

// A malformed [: restarts the pattern iterator at the bracket. Later
// positions count from there, just like the enumerated slice in gix-glob.
struct GlobCursor { base: i64 = 0, at: i64 = 0 }

fn match_bracket(pattern: const u8[:], p: GlobCursor&, text: u8, path: bool, fold: bool) -> Wild {
    if p.at == pattern.len { return Wild.Abort; }
    var at = p.at - p.base;
    var c = folded(pattern[p.at], fold);
    p.at++;
    let negated = c == '!' || c == '^';
    if negated {
        if p.at == pattern.len { return Wild.Abort; }
        at = p.at - p.base;
        c = folded(pattern[p.at], fold);
        p.at++;
    }
    var before: u8 = 0;
    var matched = false;
    var skipped = 0;
    loop {
        let start = at + skipped;
        let more = p.at < pattern.len;
        if c == '\\' {
            if !more { return Wild.Abort; }
            let escaped = folded(pattern[p.at], fold);
            p.at++;
            if escaped == text { matched = true; } else { before = escaped; }
        } else if c == '-' && before != 0 && more && pattern[p.at] != ']' {
            var high = folded(pattern[p.at], fold);
            p.at++;
            if high == '\\' {
                if p.at == pattern.len { return Wild.Abort; }
                high = folded(pattern[p.at], fold);
                p.at++;
            }
            if in_range(text, before, high, fold) { matched = true; }
            before = 0;
        } else if c == '[' && more && pattern[p.at] == ':' {
            p.at++;
            while p.at < pattern.len && pattern[p.at] != ']' { p.at++; }
            if p.at == pattern.len { return Wild.Abort; }
            let close = p.at - p.base;
            p.at++;
            if close - start < 3 || pattern[close-1] != ':' {
                if text == '[' { matched = true; }
                if start > pattern.len { return Wild.Abort; }
                p.base = start;
                p.at = start;
                skipped += start;
            } else {
                var class: u8[..8] = "";
                for b in pattern[start+2..close-1] {
                    if class.len == 8 { return Wild.Abort; }
                    class.push(b);
                }
                let hit, known = in_class(class, text, fold);
                if !known { return Wild.Abort; }
                if hit { matched = true; }
                before = 0;
            }
        } else {
            before = c;
            if c == text { matched = true; }
        }
        if p.at == pattern.len { return Wild.Abort; }
        at = p.at - p.base;
        c = folded(pattern[p.at], fold);
        p.at++;
        if c == ']' { break; }
    }
    return if matched == negated || (path && text == '/') { Wild.Miss } else { Wild.Match };
}

fn trailing_star(rest: const u8[:], cross: bool) -> Wild {
    return if !cross && rest.index('/') >= 0 { Wild.Component } else { Wild.Match };
}

fn index(text: const u8[:], c: u8) -> i64 {
    for b, i in text { if b == c { return i; } }
    -1
}

recursive fn wild(pattern: const u8[:], text: const u8[:], path: bool, fold: bool, depth: i64) -> Wild {
    if depth == GLOB_DEPTH { return Wild.Deep; }
    var p = GlobCursor {};
    var t = 0;
    while p.at < pattern.len {
        var at = p.at - p.base;
        var c = folded(pattern[p.at], fold);
        p.at++;
        var here = text.len;
        var b: u8 = 0;
        if t < text.len { here = t; b = folded(text[t], fold); t++; }
        else if c != '*' { return Wild.Abort; }
        if c == '\\' {
            if p.at == pattern.len || folded(pattern[p.at], fold) != b { return Wild.Miss; }
            p.at++;
            continue;
        }
        if c == '?' {
            if path && b == '/' { return Wild.Miss; }
            continue;
        }
        if c == '[' {
            let hit = match_bracket(pattern, p, b, path, fold);
            if hit != Wild.Match { return hit; }
            continue;
        }
        if c != '*' {
            if c != b { return Wild.Miss; }
            continue;
        }

        var cross = !path;
        let star = at;
        var more = p.at < pattern.len;
        if more { at = p.at - p.base; c = folded(pattern[p.at], fold); p.at++; }
        if more && c == '*' {
            while p.at < pattern.len && pattern[p.at] == '*' { p.at++; }
            more = p.at < pattern.len;
            if more { at = p.at - p.base; c = folded(pattern[p.at], fold); p.at++; }
            let opens = star == 0 || pattern[star-1] == '/';
            let closes = !more || c == '/' || (c == '\\' && p.at < pattern.len && pattern[p.at] == '/');
            if path && opens && closes {
                if more && wild(pattern[at+1..], text[here..], path, fold, depth+1) == Wild.Match { return Wild.Match; }
                cross = true;
            }
        }
        if !more { return trailing_star(text[here..], cross); }
        if !cross && c == '/' {
            let slash = index(text[here..], '/');
            if slash < 0 { return Wild.Abort; }
            t = here + slash + 1;
            continue;
        }
        loop {
            if !glob_special(c) {
                while b != c && (cross || b != '/') && t < text.len {
                    here = t;
                    b = folded(text[t], fold);
                    t++;
                }
                if b != c { return if cross { Wild.Abort } else { Wild.Component }; }
            }
            let rest = wild(pattern[at..], text[here..], path, fold, depth+1);
            if rest != Wild.Miss {
                if !cross || rest != Wild.Component { return rest; }
            } else if !cross && b == '/' { return Wild.Component; }
            if t == text.len { return Wild.Abort; }
            here = t;
            b = folded(text[t], fold);
            t++;
        }
    }
    return if t < text.len { Wild.Miss } else { Wild.Match };
}

// path: stars and question marks stay within one path component.
fn wildmatch(pattern: const u8[:], text: const u8[:], path: bool, fold: bool = false) -> bool {
    wild(pattern, text, path, fold, 0) == Wild.Match
}

fn first_wildcard(text: const u8[:]) -> i64 {
    for c, i in text { if glob_special(c) { return i; } }
    -1
}

// The span is relative to line. Patterns of only blanks select nothing.
fn parse_glob(line: const u8[:], negatable: bool = true) -> Glob, bool {
    var g = Glob { end: line.len };
    if line.len == 0 { return g, false; }
    if negatable {
        if line[0] == '!' { g.negative = true; g.start = 1; }
        else if line[0] == '\\' && line.len > 1 && (line[1] == '!' || line[1] == '#') { g.start = 1; }
    }
    var blank = true;
    for c in line[g.start..] { if !ascii_blank(c) { blank = false; } }
    if blank { return g, false; }
    if line[g.start] == '/' { g.absolute = true; g.start++; }
    if g.start < g.end && line[g.end-1] == '/' { g.directory = true; g.end--; }
    let text = line[g.start..g.end];
    g.basename = index(text, '/') < 0;
    g.suffix = text.len > 0 && text[0] == '*' && first_wildcard(text[1..]) < 0;
    g.wildcard = first_wildcard(text);
    return g, true;
}

// text is the pattern without its markers. The path is relative to the
// directory of the list and base is the offset of its last component.
fn glob_matches(g: Glob, text: const u8[:], file: const u8[:], base: i64, directory: bool, fold: bool) -> bool {
    if g.directory && !directory { return false; }
    let value = if g.basename && !g.absolute { file[base..] } else { file };
    if g.wildcard < 0 { return same_name(text, value, fold); }
    if g.suffix && index(value, '/') < 0 {
        let tail = text[g.wildcard+1..];
        return value.len >= tail.len && same_name(tail, value[value.len-tail.len..], fold);
    }
    if value.len < g.wildcard || !same_name(text[..g.wildcard], value[..g.wildcard], fold) { return false; }
    return wildmatch(text, value, true, fold);
}
