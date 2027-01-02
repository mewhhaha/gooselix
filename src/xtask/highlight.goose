// xtask/src/main.rs::highlightcheck
namespace xtask;
import os;
import std;
import core.chars;
import core.comment;
import core.syntax;
import core.syntax.highlighter;
import core.syntax.highlight_events;
import platform.linux;
import core.syntax.transport;
import stdx.debug;
import stdx.path;
import xtask.path;
import xtask.helpers;

struct Winning { start: i64, end: i64, mark: i64 }
struct HighlightReport { errors: i64 = 0, checks: i64 = 0 }

// xtask uses every public capture name as its own style. A winning
// span ends at the next event, even when the same scope stays on top.
fn winning_spans(query: ts::HighlightQuery&, result: Winning[>..]&) -> bool {
    for &m, i in query.marks {
        let hidden = starts_with(m.name, "_") || starts_with(m.name, "local.") || m.name == "local";
        query.scopes.push(if hidden { -1 } else { i });
    }
    let item = [Winning { .. }];
    let capacity = unix::document_limit()/bytes_of(item).len;
    var event = ts::next_highlight(query);
    var start = 0;
    while query.active.len > 0 || event.kind != ts::HighlightKind.Done {
        let off = ts::highlight_offset(query, event);
        if start < off && query.active.len > 0 {
            if result.len >= capacity { return false; }
            result.push(Winning { start: start, end: off, mark: query.active[query.active.len-1] });
        }
        event = ts::advance_highlights(query, event);
        start = off;
    }
    true
}

fn winning_at(spans: const Winning[:], byte: i64) -> i64 {
    // When a combined injection resumes, a saved capture can end
    // inside an earlier range. The first matching span takes priority.
    for span in spans {
        if span.start <= byte && byte < span.end { return span.mark; }
    }
    -1
}

fn check_assertions(report: HighlightReport&, file: const u8[:], text: const u8[:],
                    spans: const Winning[:], marks: const ts::Mark[:]) {
    var base = -1;
    var base_end = 0;
    var row = 0;
    var start = 0;
    for raw, li in split(text, '\n') {
        let offset = start;
        start += raw.len+1;
        let line = if ends_with(raw, "\r") { raw[..raw.len-1] } else { raw };
        var col = find(line, "^");
        if col >= 0 {
            for b in line[..col] {
                if ascii::is_alnum(b) { col = -1; break; }
            }
        }
        if col < 0 {
            if hx::skip_space(line, 0, line.len) < line.len {
                base = offset;
                base_end = offset+line.len;
                row = li+1;
            }
            continue;
        }
        if base < 0 { continue; }
        var end = col+1;
        while end < line.len && line[end] == '^' { end += 1; }
        var p = hx::skip_space(line, end, line.len);
        let negate = p < line.len && line[p] == '!';
        if negate { p = hx::skip_space(line, p+1, line.len); }
        while p < line.len && line[p] == '@' { p += 1; }
        let first = p;
        while p < line.len && !hx::char_is_space(hx::char_at(line, p)) { p = hx::next_char(line, p); }
        let expected = line[first..p];
        if expected.len == 0 { continue; }
        for c in col..end {
            if base+c >= base_end { break; }
            let b = text[base+c];
            if b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == 12 { continue; }
            report.checks += 1;
            let index = winning_at(spans, base+c);
            let got = if index < 0 { "<unhighlighted>" } else { marks[index].name[..] };
            if (index >= 0 && got == expected) != negate { continue; }
            report.errors += 1;
            print(file, ":", row, ":", c+1, ": expected ", if negate { "not " } else { "" }, expected, " but got ", got);
        }
    }
}

fn highlight_file(file: const u8[:], language: const u8[:], dump: bool,
                  revision: i64, report: HighlightReport&) -> bool {
    var path: u8[>..] = [];
    if dump { path.append(file); } else { path::join(HIGHLIGHTS, file, path); }
    if syntax::language_id(language) < 0 {
        if dump { print("unknown language '", language, "'"); }
        else { print(path, ": no configured language '", language, "'"); }
        return false;
    }
    var text: u8[>..] = [];
    if !read_source(path, text) { return false; }
    if !ts::available(language) {
        if dump { print("could not highlight (grammar for '", language, "' not built?)"); return false; }
        print(path, ": skipped ('", language, "' grammar not built)");
        return true;
    }
    var query = ts::HighlightQuery {};
    var spans: Winning[>..] = [];
    if !ts::highlight_query(query, language, text, 0, text.len, revision, true) {
        print(file, ": could not highlight ", ts::last_error);
        return false;
    }
    if !winning_spans(query, spans) {
        print(file, ": highlight spans exceed available memory");
        return false;
    }
    if dump {
        var escaped: u8[>..] = [];
        for span in spans {
            let content = text[span.start..span.end];
            if hx::skip_space(content, 0, content.len) == content.len { continue; }
            escaped.clear();
            debug::quoted(escaped, content);
            print(query.marks[span.mark].name, "\t", escaped);
        }
    } else {
        check_assertions(report, file, text, spans, query.marks);
    }
    true
}

fn highlight_check(dump: bool) -> bool {
    var report = HighlightReport {};
    if dump {
        if arg_count() < 5 { print("usage: highlight-check --dump <language> <file>"); return false; }
        var language: u8[>..] = [];
        var file: u8[>..] = [];
        arg(3, language);
        arg(4, file);
        return highlight_file(file, language, true, 1, report);
    }
    var entries: u8[>..] = [];
    if !files(HIGHLIGHTS, "", entries) { print("Could not read ", HIGHLIGHTS); return false; }
    var names: const u8[:][>..] = [];
    for file in split(entries, 0) {
        let slash = find(file, "/");
        if slash > 0 && find(file[slash+1..], "/") < 0 && selected(file[..slash]) { names.push(file); }
    }
    sort(names) { a, b => compare(a, b) < 0 };
    for file, i in names {
        if !highlight_file(file, file[..find(file, "/")], false, i+1, report) { return false; }
    }
    if report.errors > 0 {
        print("Highlight check failed: ", report.errors, " of ", report.checks, " assertion(s) wrong");
        return false;
    }
    print("Highlight check succeeded (", report.checks, " assertions)");
    true
}
