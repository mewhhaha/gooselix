// helix-core/src/snippets/render.rs
namespace snippet;

import std;
import core.selection;
import core.snippets.elaborate;

struct Context {
    path: const u8[:] = "", workspace: const u8[:] = "",
    selected: const u8[:] = "", current_word: const u8[:] = "", current_line: const u8[:] = "",
    line_index: i64 = 0, cursor_index: i64 = 0,
    indent: const u8[:] = "", newline: const u8[:] = "\n",
    spaces: bool = true, tab_width: i64 = 4, at_newline: bool = false,
}

struct Stop {
    id: i64, start: i64, end: i64, parent: i64 = -1,
    choice_start: i64 = 0, choice_end: i64 = 0,
}

root struct Rendered {
    text: u8[>..] = [],
    choices: u8[>..] = [],
    stops: Stop[>..] = [],
    ancestors: i64[>..] = [],
    at_newline: bool = false,
    steps: i64 = 0,
}

fn filename(s: const u8[:]) -> const u8[:] {
    var p = s.len;
    while p > 0 && s[p - 1] != '/' { p--; }
    s[p..]
}

fn resolve(name: const u8[:], ctx: Context, out: u8[>..]&) -> bool {
    if name == "TM_SELECTED_TEXT" { out.append(ctx.selected); }
    else if name == "TM_CURRENT_WORD" { out.append(ctx.current_word); }
    else if name == "TM_CURRENT_LINE" { out.append(ctx.current_line); }
    else if name == "TM_LINE_INDEX" { format(out, ctx.line_index); }
    else if name == "TM_LINE_NUMBER" { format(out, ctx.line_index + 1); }
    else if name == "CURSOR_INDEX" { format(out, ctx.cursor_index); }
    else if name == "CURSOR_NUMBER" { format(out, ctx.cursor_index + 1); }
    else if name == "TM_FILEPATH" { out.append(ctx.path); }
    else if name == "WORKSPACE_FOLDER" { out.append(ctx.workspace); }
    else if name == "WORKSPACE_NAME" { out.append(filename(ctx.workspace)); }
    else if name == "RELATIVE_FILEPATH" {
        if starts_with(ctx.path, ctx.workspace) && ctx.workspace.len < ctx.path.len &&
           ctx.path[ctx.workspace.len] == '/' { out.append(ctx.path[ctx.workspace.len + 1..]); }
        else { out.append(ctx.path); }
    } else if name == "TM_DIRECTORY" {
        let dir = ctx.path.len - filename(ctx.path).len;
        if dir > 0 { out.append(ctx.path[..max(dir - 1, 1)]); }
    } else if name == "TM_FILENAME" { out.append(filename(ctx.path)); }
    else if name == "TM_FILENAME_BASE" {
        let file = filename(ctx.path);
        var end = file.len;
        while end > 0 && file[end - 1] != '.' { end--; }
        out.append(if end <= 1 { file } else { file[..end - 1] });
    } else { return false; }
    true
}

fn multiline(dst: Rendered&, ctx: Context, text: const u8[:]) {
    let width = clamp(ctx.tab_width, 1, 256);
    var p = 0;
    while p < text.len {
        if dst.at_newline {
            var col = 0;
            while p < text.len && (text[p] == '\t' || text[p] == ' ') {
                col += if text[p] == '\t' { width - col % width } else { 1 };
                p++;
            }
            if !ctx.spaces {
                for i in col / width { dst.text.push('\t'); }
                col %= width;
            }
            for i in col { dst.text.push(' '); }
            if p == text.len { break; }
        }
        let start = p;
        while p < text.len && text[p] != '\n' { p++; }
        let end = if p > start && text[p - 1] == '\r' { p - 1 } else { p };
        dst.text.append(text[start..end]);
        dst.at_newline = p < text.len;
        if dst.at_newline {
            dst.text.append(ctx.newline);
            dst.text.append(ctx.indent);
            p++;
        }
    }
}

fn render_variable(dst: Rendered&, ctx: Context, src: const u8[:], e: Element) -> bool {
    var value: u8[>..] = [];
    if resolve(src[e.a..e.b], ctx, value) {
        if e.kind == Kind.Transform {
            var expanded: u8[>..] = [];
            transform(expanded, src, e, value);
            multiline(dst, ctx, expanded);
        } else { multiline(dst, ctx, value); }
        return true;
    }
    false
}

recursive fn render_elements(dst: Rendered&, ctx: Context, src: const u8[:], elements: const Element[:],
                             start: i64, end: i64, parent: i64, depth: i64) -> bool {
    if depth > 64 { return false; }
    var i = start;
    while i < end {
        dst.steps++;
        if dst.steps > 100000 || dst.text.len > 4 * 1024 * 1024 { return false; }
        let e = elements[i];
        if e.kind == Kind.Text {
            var unescaped: u8[>..] = [];
            literal(unescaped, src[e.a..e.b]);
            multiline(dst, ctx, unescaped);
        } else if e.id < 0 {
            if !render_variable(dst, ctx, src, e) && i + 1 < e.past {
                if !render_elements(dst, ctx, src, elements, i + 1, e.past, parent, depth + 1) { return false; }
            }
        } else {
            // The final cursor $0 is always empty, including old clangd
            // completions that supplied placeholder text for it.
            var stop = Stop { id: e.id, start: dst.text.len, end: dst.text.len, parent: parent, .. };
            if e.id > 0 && e.definition >= 0 {
                for ancestor in dst.ancestors {
                    if ancestor == e.id { return false; }
                }
                let def = elements[e.definition];
                if def.kind == Kind.Choice {
                    stop.choice_start = dst.choices.len;
                    dst.choices.append(src[def.first..def.last]);
                    stop.choice_end = dst.choices.len;
                } else {
                    dst.ancestors.push(e.id);
                    if !render_elements(dst, ctx, src, elements, e.definition + 1, def.past, e.id, depth + 1) {
                        return false;
                    }
                    dst.ancestors.pop_n(1);
                }
            }
            stop.end = dst.text.len;
            dst.stops.push(stop);
        }
        i = e.past;
    }
    true
}

fn earlier(a: Stop, b: Stop) -> bool {
    if a.id == b.id { return a.start < b.start; }
    if a.id == 0 { return false; }
    if b.id == 0 { return true; }
    a.id < b.id
}

fn render(source: const u8[:], ctx: Context, dst: Rendered&) -> bool {
    var nodes: Element[>..] = [];
    if source.len > 1024 * 1024 || !parse(source, nodes) { return false; }
    elaborate(nodes);
    dst.at_newline = ctx.at_newline;
    if !render_elements(dst, ctx, source, nodes, 0, nodes.len, -1, 0) { return false; }
    // A final tabstop nested under an unused variable default can be skipped.
    sort(dst.stops) { a, b => earlier(a, b) };
    if dst.stops.len == 0 || dst.stops[dst.stops.len - 1].id != 0 {
        dst.stops.push(Stop { id: 0, start: dst.text.len, end: dst.text.len, .. });
    }
    true
}
