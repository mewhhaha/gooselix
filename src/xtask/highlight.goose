// xtask/src/main.rs::highlightcheck
namespace xtask;
import os;
import std;
import core.chars;
import core.comment;
import core.syntax;
import core.syntax.highlighter;
import core.syntax.layers;
import core.syntax.query_result;
import core.syntax.transport;
import core.unicode_tables;
import stdx.path;
import xtask.path;
import xtask.helpers;

struct Winning { start: i64, end: i64, mark: i64 }
struct HighlightReport { errors: i64 = 0, checks: i64 = 0 }

// The renderer paints outer marks first, then locals and embedded
// languages. Sweep their start and end events with the last painted mark
// on top, without a cell per source byte. Keep boundaries for --dump.
fn winning_spans(marks: const ts::Mark[:], edges: const i64[:], result: Winning[>..]&) {
    var events: ts::Ordered[>..] = [];
    for &m,i in marks {
        events.push(ts::Ordered { start: m.start, end: m.end, pattern: 0, index: i });
    }
    sort(events) { a,b => ts::ordered(a,b) };
    var active: i64[>..] = [];
    var pos = 0;
    var event = 0;
    var edge = 0;
    while event < events.len || active.len > 0 {
        while active.len > 0 && marks[active[0]].end <= pos {
            let item = active.pop();
            if active.len == 0 { break; }
            var hole = 0;
            while 2*hole+1 < active.len {
                var child = 2*hole+1;
                if child+1 < active.len && active[child+1] > active[child] { child += 1; }
                if item >= active[child] { break; }
                active[hole] = active[child];
                hole = child;
            }
            active[hole] = item;
        }
        if event >= events.len && active.len == 0 { break; }
        if active.len == 0 { pos = events[event].start; }
        while event < events.len && events[event].start == pos {
            let item = events[event].index;
            var hole = active.len;
            active.push(item);
            while hole > 0 && item > active[(hole-1)/2] {
                active[hole] = active[(hole-1)/2];
                hole = (hole-1)/2;
            }
            active[hole] = item;
            event += 1;
        }
        let top = active[0];
        var end = marks[top].end;
        if event < events.len { end = min(end,events[event].start); }
        while edge < edges.len && edges[edge] <= pos { edge += 1; }
        if edge < edges.len { end = min(end,edges[edge]); }
        if end > pos { result.push(Winning { start: pos, end: end, mark: top }); }
        pos = end;
    }
}

fn winning_at(spans: const Winning[:], byte: i64) -> i64 {
    var lo = 0;
    var hi = spans.len;
    while lo < hi {
        let mid = (hi+lo)/2;
        if spans[mid].end <= byte { lo = mid+1; } else { hi = mid; }
    }
    if lo < spans.len && spans[lo].start <= byte { return spans[lo].mark; }
    return -1;
}

fn debug_text(src: const u8[:], out: u8[>..]&) {
    let digits = "0123456789abcdef";
    out.push('"');
    var p = 0;
    while p < src.len {
        let ch = hx::char_at(src,p);
        let next = hx::next_char(src,p);
        let kind = hx::char_category_id(ch);
        if ch == 0 { out.append("\\0"); }
        else if ch == '\t' { out.append("\\t"); }
        else if ch == '\n' { out.append("\\n"); }
        else if ch == '\r' { out.append("\\r"); }
        else if ch == '"' || ch == '\\' { out.push('\\'); out.push(src[p]); }
        else if ch != ' ' && (kind == 0 || kind >= 23 || (hx::unicode_attrs(ch) & 15) == ucd::GCB_EXTEND) {
            out.append("\\u{");
            var bits = 20;
            while bits > 0 && ch >> bits == 0 { bits -= 4; }
            while bits >= 0 { out.push(digits[(ch >> bits) & 15]); bits -= 4; }
            out.push('}');
        } else { out.append(src[p..next]); }
        p = next;
    }
    out.push('"');
}

fn check_assertions(report: HighlightReport&, file: const u8[:], text: const u8[:],
                    spans: const Winning[:], marks: const ts::Mark[:]) {
    var base = -1;
    var base_end = 0;
    var row = 0;
    var start = 0;
    for raw,li in split(text,'\n') {
        let offset = start;
        start += raw.len+1;
        let line = if ends_with(raw,"\r") { raw[..raw.len-1] } else { raw };
        var col = find(line,"^");
        if col >= 0 {
            for b in line[..col] {
                if ascii::is_alnum(b) { col = -1; break; }
            }
        }
        if col < 0 {
            if hx::skip_space(line,0,line.len) < line.len {
                base = offset;
                base_end = offset+line.len;
                row = li+1;
            }
            continue;
        }
        if base < 0 { continue; }
        var end = col+1;
        while end < line.len && line[end] == '^' { end += 1; }
        var p = hx::skip_space(line,end,line.len);
        let negate = p < line.len && line[p] == '!';
        if negate { p = hx::skip_space(line,p+1,line.len); }
        while p < line.len && line[p] == '@' { p += 1; }
        let first = p;
        while p < line.len && !hx::char_is_space(hx::char_at(line,p)) { p = hx::next_char(line,p); }
        let expected = line[first..p];
        if expected.len == 0 { continue; }
        for c in col..end {
            if base+c >= base_end { break; }
            let b = text[base+c];
            if b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == 12 { continue; }
            report.checks += 1;
            let index = winning_at(spans,base+c);
            let got = if index < 0 { "<unhighlighted>" } else { marks[index].name[..] };
            if (index >= 0 && got == expected) != negate { continue; }
            report.errors += 1;
            print(file,":",row,":",c+1,": expected ",if negate { "not " } else { "" },expected," but got ",got);
        }
    }
}

fn highlight_file(file: const u8[:], language: const u8[:], dump: bool,
                  revision: i64, report: HighlightReport&) -> bool {
    var path: u8[>..] = [];
    if dump { path.append(file); } else { path::join(HIGHLIGHTS,file,path); }
    if syntax::language_id(language) < 0 {
        if dump { print("unknown language '",language,"'"); }
        else { print(path,": no configured language '",language,"'"); }
        return false;
    }
    var text: u8[>..] = [];
    if !read_file(path,text) { print("Could not read ",path); return false; }
    var marks: ts::Mark[>..] = [];
    if !ts::available(language) {
        if dump { print("could not highlight (grammar for '",language,"' not built?)"); return false; }
        print(path,": skipped ('",language,"' grammar not built)");
        return true;
    }
    if !ts::highlights(language,text,0,text.len,revision,0,marks) && ts::last_error.len > 0 {
        print(file,": ",ts::last_error);
        return false;
    }
    var spans: Winning[>..] = [];
    var edges: i64[>..] = [];
    if dump {
        // Entering an injection splits a highlight even when the child
        // language has no matching capture or its parser is unavailable.
        var stack: ts::Layer[>..] = [];
        var ranges: ts::Span[>..] = [];
        if ts::layers(language,text,0,text.len,revision,stack,ranges,true) {
            for layer in stack {
                var caps: ts::Capture[>..] = [];
                if ts::layer_query(layer,ranges,text,"highlights",0,text.len,revision,caps) {
                    for &c in caps {
                        if starts_with(c.name,"_") { edges.push(c.start); }
                    }
                }
                for span in ranges[layer.first..layer.past] {
                    edges.push(span.start);
                    edges.push(span.end);
                }
            }
        }
        sort(edges) { a,b => a < b };
    }
    winning_spans(marks,edges,spans);
    if dump {
        var escaped: u8[>..] = [];
        for span in spans {
            let content = text[span.start..span.end];
            if hx::skip_space(content,0,content.len) == content.len { continue; }
            escaped.clear();
            debug_text(content,escaped);
            print(marks[span.mark].name,"\t",escaped);
        }
    } else {
        check_assertions(report,file,text,spans,marks);
    }
    true
}

fn highlight_check(dump: bool) -> bool {
    var report = HighlightReport {};
    if dump {
        if arg_count() < 5 { print("usage: highlight-check --dump <language> <file>"); return false; }
        var language: u8[>..] = [];
        var file: u8[>..] = [];
        arg(3,language);
        arg(4,file);
        return highlight_file(file,language,true,1,report);
    }
    var entries: u8[>..] = [];
    if !files(HIGHLIGHTS,"",entries) { print("Could not read ",HIGHLIGHTS); return false; }
    var names: const u8[:][>..] = [];
    for file in split(entries,0) {
        let slash = find(file,"/");
        if slash > 0 && find(file[slash+1..],"/") < 0 && selected(file[..slash]) { names.push(file); }
    }
    sort(names) { a,b => compare(a,b) < 0 };
    for file,i in names {
        if !highlight_file(file,file[..find(file,"/")],false,i+1,report) { return false; }
    }
    if report.errors > 0 {
        print("Highlight check failed: ",report.errors," of ",report.checks," assertion(s) wrong");
        return false;
    }
    print("Highlight check succeeded (",report.checks," assertions)");
    true
}
