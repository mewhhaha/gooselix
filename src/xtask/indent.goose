// xtask/src/main.rs::indentcheck
namespace xtask;
import os;
import stdx.path;
import core.chars;
import core.comment;
import core.comment.tokens;
import core.indent;
import core.indent.query;
import core.line_ending;
import core.syntax;
import core.syntax.languages;
import core.syntax.query;
import core.syntax.transport;
import core.syntax.tree_sitter;
import xtask.path;
import xtask.helpers;

struct IndentReport { errors: i64 = 0, notes: i64 = 0 }

fn content_start(text: const u8[:], start: i64, tokens: const u8[:]) -> i64 {
    let end = hx::next_line(text, start);
    let pos = hx::skip_space(text, start, end);
    if pos == end { return -1; }
    if comments::leader(text[pos..end], tokens) >= 0 { return -1; }
    return pos;
}

fn indent_file(file: const u8[:], revision: i64, report: IndentReport&) -> bool {
    let dot = path::last_separator(file, '.');
    let name = if dot > 0 { file[..dot] } else { file };
    if !selected(name) { return true; }
    let id = syntax::language_id(name);
    if id < 0 {
        print(file, ": no configured language with id '", name, "' (corpus files are named <language-id>.<ext>)");
        return false;
    }
    let lang = syntax::language(id);
    if lang.unit.len == 0 { print(file, ": language '", name, "' has no indent config"); return false; }
    let style = if lang.unit[0] == '\t' { 0 } else { lang.unit.len };
    var input: u8[>..] = [];
    path::join(INDENT, file, input);
    var text: u8[>..] = [];
    if !read_source(input, text) { return false; }
    if !ts::available(name) { print(file, ": missing grammar for ", name); return false; }
    ts::activate(name);
    var query: u8[>..] = [];
    if !ts::read_query(name, ts::Kind.Indents, query) {
        print(file, ": language '", name, "' has no indent query");
        return false;
    }

    var start = 0;
    var row = 0;
    var suggested: u8[>..] = [];
    let options = hx::IndentOptions { style: style, tab_width: 4, revision: revision, .. };
    while start < text.len {
        let line = start;
        row += 1;
        start = hx::next_line(text, line);
        let pos = content_start(text, line, lang.comment_tokens);
        if pos < 0 { continue; }
        suggested.clear();
        if !hx::treesitter_indent_for_pos(text, pos, false, options, suggested) {
            print(file, ":", row, ": failed to calculate indent ", ts::last_error);
            return false;
        }
        let actual = text[line..pos];
        if actual != suggested {
            report.errors += 1;
            print(file, ":", row, ": reindent expected ", hx::scalar_count(actual), " columns, computed ", hx::scalar_count(suggested));
        }

        // Simulate Enter before the line ending. A closing token may decrease
        // indentation once typed. Literal bodies retain their own whitespace.
        if start >= text.len { continue; }
        let next = content_start(text, start, lang.comment_tokens);
        if next < 0 || hx::is_opaque_interior(text, next, revision) { continue; }
        suggested.clear();
        if !hx::treesitter_indent_for_pos(text, hx::prev_char(text, start), true, options, suggested) {
            print(file, ":", row, ": failed to calculate typing indent ", ts::last_error);
            return false;
        }
        let typed = hx::scalar_count(suggested);
        let want = hx::scalar_count(text[start..next]);
        if typed == want { continue; }
        let content = text[next..hx::trim_space_end(text, next, hx::next_line(text, start))];
        if typed < want {
            report.errors += 1;
            print(file, ":", row+1, ": typing under-indents: computed ", typed, " columns, expected ", want, " | ", content);
        } else if !hx::is_outdent_token_at(text, next, revision) {
            report.notes += 1;
            print(file, ":", row+1, ": note: typing over-indents: computed ", typed, " columns, expected ", want,
                  " (no leading outdent; review) | ", content);
        }
    }
    true
}

fn indent_check() -> bool {
    var entries: u8[>..] = [];
    if !files(INDENT, "", entries) { print("Could not read ", INDENT); return false; }
    var names: const u8[:][>..] = [];
    for file in split(entries, 0) {
        if file.len > 0 && find(file, "/") < 0 { names.push(file); }
    }
    sort(names) { a, b => compare(a, b) < 0 };
    var report = IndentReport {};
    var revision = 0;
    for file in names {
        revision += 1;
        if !indent_file(file, revision, report) { return false; }
    }
    if report.notes > 0 {
        print("Indent check: ", report.notes, " typing over-indent note(s) (not failures; review for regressions)");
    }
    if report.errors > 0 {
        print("Indent check failed: ", report.errors, " line(s) with wrong indentation");
        return false;
    }
    print("Indent check succeeded");
    true
}
