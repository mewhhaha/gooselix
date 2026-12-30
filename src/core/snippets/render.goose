// helix-core/src/snippets/render.rs
namespace snippet;

import std;
import core.selection;
import core.snippets.elaborate;

struct Context {
    // The fork's Document::snippet_ctx supplies no variable resolver.
    // Custom callers may opt in to file, workspace and cursor variables.
    resolve_variables: bool = false,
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
    ancestors: i64[65] = [-1; 65],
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
    var off = 0;
    for c in ctx.indent { off += if c == '\t' { width - off % width } else { 1 }; }
    var p = 0;
    loop {
        var i = p;
        while p < text.len && text[p] != '\n' { p++; }
        let end = if p > i && text[p - 1] == '\r' { p - 1 } else { p };
        let first = i == 0;
        if !first {
            dst.text.append(ctx.newline);
            dst.text.append(ctx.indent);
        }
        if !first || dst.at_newline {
            // Tabs in the supplied text start at the visual column of
            // the enclosing line's indentation, including partial tabs.
            var col = 0;
            while i < end && (text[i] == '\t' || text[i] == ' ') {
                col += if text[i] == '\t' { width - (off + col) % width } else { 1 };
                i++;
            }
            if !ctx.spaces {
                for _ in col / width { dst.text.push('\t'); }
                col %= width;
            }
            for _ in col { dst.text.push(' '); }
            if i == end { dst.at_newline = true; }
        }
        dst.text.append(text[i..end]);
        if p == text.len { break; }
        p++;
    }
}

fn render_variable(dst: Rendered&, ctx: Context, src: const u8[:], e: Element) -> bool {
    var value: u8[>..] = [];
    if ctx.resolve_variables && resolve(src[e.a..e.b], ctx, value) {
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
    if depth >= dst.ancestors.len { return false; }
    dst.ancestors[depth] = parent;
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
                for ancestor in dst.ancestors[..depth + 1] {
                    if ancestor == e.id { return false; }
                }
                let def = elements[e.definition];
                if def.kind == Kind.Choice {
                    stop.choice_start = dst.choices.len;
                    dst.choices.append(src[def.first..def.last]);
                    stop.choice_end = dst.choices.len;
                } else if def.past > e.definition + 1 {
                    if !render_elements(dst, ctx, src, elements, e.definition + 1, def.past, e.id, depth + 1) {
                        return false;
                    }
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
    sort(dst.stops) { a, b => earlier(a, b) };
    true
}
