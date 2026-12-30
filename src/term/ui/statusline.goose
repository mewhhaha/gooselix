// Port of helix-term/src/ui/statusline.rs. Build independently styled
// left, center and right buffers. Keep right-side priority in a narrow pane.
namespace tui;
import std;
import binary;
import stdx.path;
import core.syntax;
import tui.text;
import view.gutter;
import term.ui.spinner;

struct StatusContext {
    path: const u8[:], absolute_path: const u8[:], mode: const u8[:], modified: bool, focused: bool,
    row: i64, column: i64, count: i64, primary: i64, lines: i64,
    text: const u8[:], first: i64, past: i64, base: Style, diagnostics: i64[4] = [0;4],
}

struct StatusSpan { start: i64, end: i64, style: Style }
root struct StatusParts {
    text: u8[>..] = [],
    spans: StatusSpan[>..] = [],
    width: i64 = 0,
}

fn mode_style(f: const Frame&, base: Style, mode: const u8[:]) -> Style {
    let scope: const u8[:] = if mode == "insert" { "ui.statusline.insert" }
        else if mode == "select" { "ui.statusline.select" } else { "ui.statusline.normal" };
    patch(base,get_style(f.theme,scope))
}

fn status_span(parts: StatusParts&, start: i64, style: Style) -> i64 {
    let end = parts.text.len;
    if end > start {
        parts.width += text_width(parts.text[start..end]);
        parts.spans.push(StatusSpan { start: start, end: end, style: style });
    }
    end
}

fn status_diagnostics(f: const Frame&, parts: StatusParts&, base: Style,
                      counts: i64[4], show: const u8[:], workspace: bool) {
    var start = parts.text.len;
    var heading = workspace;
    for id in show {
        if parts.width >= f.bounds.width { break; }
        if counts[id] <= 0 { continue; }
        if heading {
            parts.text.append(" W ");
            start = status_span(parts,start,base);
            heading = false;
        }
        parts.text.append("●");
        start = status_span(parts,start,patch(base,get_style(f.theme,STATUS_SEVERITIES[id])));
        format(parts.text," ",counts[id]," ");
        start = status_span(parts,start,base);
    }
}

// Editor selections use UTF-8 byte offsets while Helix reports Unicode
// scalar counts. A continuation byte has high bits 10. Identify all eight
// lanes independently and subtract their count from the byte length.
inline fn continuations(word: u64) -> u64 {
    ((word & ~(word << 1)) >> 7) & 0x0101010101010101
}

fn count_selected(text: const u8[:]) -> i64 {
    var count = text.len;
    var at = 0;
    while at+8 <= text.len {
        // Sum up to 248 bytes per batch so the horizontal sum fits
        // in one byte even on a run of all continuation bytes.
        let end = min(text.len,at+248);
        var lanes: u64 = 0;
        while at+32 <= end {
            lanes += continuations(binary::u64le(text,at)) + continuations(binary::u64le(text,at+8));
            lanes += continuations(binary::u64le(text,at+16)) + continuations(binary::u64le(text,at+24));
            at += 32;
        }
        while at+8 <= end {
            lanes += continuations(binary::u64le(text,at));
            at += 8;
        }
        count -= ((lanes * 0x0101010101010101) >> 56) as i64;
    }
    while at < text.len {
        if (text[at]&192) == 128 { count -= 1; }
        at += 1;
    }
    count
}

// The enclosing LineCache is fresh on any change of revision. For a
// moving selection read its two changed edges, unless the new selection
// itself is shorter. Repeated elements can share this result.
fn selected_length(m: SelectionLength&, text: const u8[:], first: i64, past: i64) -> i64 {
    let a = min(m.first,first);
    let b = max(m.first,first);
    let c = min(m.past,past);
    let d = max(m.past,past);
    if b-a+d-c >= past-first {
        m.count = count_selected(text[first..past]);
    } else {
        let left = count_selected(text[a..b]);
        let right = count_selected(text[c..d]);
        m.count += if first < m.first { left } else { -left };
        m.count += if past > m.past { right } else { -right };
    }
    m.first = first;
    m.past = past;
    m.count
}

fn status_parts(f: const Frame&, ctx: const StatusContext&, length: SelectionLength&, opts: const Options&,
                elements: const u8[:], parts: StatusParts&) {
    let c .= opts.status;
    for id in elements {
        // Only a prefix of each part can be visible, even when the editor
        // configuration repeats an element thousands of times.
        if parts.width >= f.bounds.width { break; }
        let start = parts.text.len;
        let name = STATUS_ELEMENTS[id];
        var style = ctx.base;
        if name == "mode" {
            let mode = if ctx.mode == "insert" { layout_value(opts.layout,f.layout_bytes,LAYOUT_INSERT,c.insert) }
                       else if ctx.mode == "select" { layout_value(opts.layout,f.layout_bytes,LAYOUT_SELECT,c.select) }
                       else { layout_value(opts.layout,f.layout_bytes,LAYOUT_NORMAL,c.normal) };
            if ctx.focused {
                format(parts.text," ",mode," ");
                if opts.color_modes { style = mode_style(f,ctx.base,ctx.mode); }
            } else { parts.text.resize(start+text_width(mode)+2,' '); }
        } else if name == "spinner" { parts.text.append(spinner(opts.spinner_ms)); }
        else if name == "file-name" || name == "file-base-name" || name == "file-absolute-path" {
            parts.text.push(' ');
            if ctx.path.len == 0 { parts.text.append("[scratch]"); }
            else if name == "file-base-name" { parts.text.append(path::basename(ctx.path)); }
            // A displayed ~/name may also denote a literal subdirectory
            // called "~". Only the document retains its unambiguous path.
            else if name == "file-absolute-path" && ctx.absolute_path.len > 0 {
                parts.text.append(ctx.absolute_path);
            }
            else if name == "file-absolute-path" {
                var full: u8[>..] = [];
                if path::canonicalize(ctx.path,full) { parts.text.append(full); }
                else { parts.text.append(ctx.path); }
            } else { parts.text.append(ctx.path); }
            parts.text.push(' ');
        } else if name == "file-modification-indicator" {
            parts.text.append(if ctx.modified { "[+]" } else { "   " });
        } else if name == "read-only-indicator" {
            if opts.read_only { parts.text.append(" [readonly] "); }
        } else if name == "file-encoding" {
            if opts.encoding != "utf-8" && opts.encoding != "UTF-8" && opts.encoding.len > 0 {
                format(parts.text," ",opts.encoding," ");
                // BOM detection stores lower-case UTF labels. Display the
                // canonical spelling used by an explicit :encoding command.
                if starts_with(opts.encoding,"utf-") { to_upper(parts.text[start..]); }
            }
        } else if name == "file-line-ending" { parts.text.append(if opts.crlf { " CRLF " } else { " LF " }); }
        else if name == "file-indent-style" {
            if opts.tabs { parts.text.append(" tabs "); }
            else {
                let indent = if opts.indent_width > 0 { opts.indent_width } else { opts.tab_width };
                format(parts.text," ",indent,if indent == 1 { " space " } else { " spaces " });
            }
        } else if name == "file-type" {
            format(parts.text," ",if opts.language == GOOSE_LANGUAGE { "goose" } else { syntax::language_name(opts.language) }," ");
        } else if name == "diagnostics" {
            status_diagnostics(f,parts,style,ctx.diagnostics,
                layout_value(opts.layout,f.layout_bytes,LAYOUT_DIAGNOSTICS,c.diagnostics),false);
            continue;
        } else if name == "workspace-diagnostics" {
            status_diagnostics(f,parts,style,opts.workspace_diagnostics,
                layout_value(opts.layout,f.layout_bytes,LAYOUT_WORKSPACE,c.workspace_diagnostics),true);
            continue;
        } else if name == "selections" {
            if ctx.count <= 1 { parts.text.append(" 1 sel "); }
            else { format(parts.text," ",ctx.primary+1,"/",ctx.count," sels "); }
        } else if name == "primary-selection-length" {
            let n = selected_length(length,ctx.text,ctx.first,ctx.past);
            format(parts.text," ",n,if n == 1 { " char " } else { " chars " });
        } else if name == "position" { format(parts.text," ",ctx.row+1,":",ctx.column+1," "); }
        else if name == "separator" {
            parts.text.append(layout_value(opts.layout,f.layout_bytes,LAYOUT_SEPARATOR,c.separator));
            style = patch(ctx.base,get_style(f.theme,"ui.statusline.separator"));
        } else if name == "position-percentage" {
            format(parts.text,(ctx.row+1)*100/max(1,ctx.lines),"%");
        } else if name == "total-line-numbers" { format(parts.text," ",ctx.lines," "); }
        else if name == "spacer" { parts.text.push(' '); }
        else if name == "version-control" { parts.text.append(opts.branch); }
        else if name == "register" {
            if opts.register > 0 {
                parts.text.append(" reg=");
                push_utf8(parts.text,opts.register);
                parts.text.push(' ');
            }
        } else if name == "current-working-directory" {
            var cwd: u8[>..] = [];
            if path::working_dir(cwd) { parts.text.append(path::basename(cwd)); }
        } else if name == "code-action-hint" && opts.code_action_hint { parts.text.append(" ⋮ "); }
        let _ = status_span(parts,start,style);
    }
}

fn display_status(f: Frame&, x: i64, y: i64, width: i64, parts: const StatusParts&) {
    var used = 0;
    for span in parts.spans {
        if used >= width { break; }
        let text = parts.text[span.start..span.end];
        let count = set_string(f,x+used,y,text,width-used,span.style,true);
        if count < text_width(text) { break; }
        used += count;
    }
}

fn statusline(f: Frame&, length: SelectionLength&, a: Rect, path: const u8[:], mode: const u8[:],
              modified: bool, focused: bool, row: i64, column: i64,
              count: i64, primary: i64, opts: const Options&,
              lines: i64 = 1, text: const u8[:] = "", absolute_path: const u8[:] = "",
              first: i64 = 0, past: i64 = -1) {
    if area(a) == 0 { return; }
    let base = get_style(f.theme,if focused { "ui.statusline" } else { "ui.statusline.inactive" });
    if focused && opts.cursorcolumn { set_style(f,a,base); }
    else { fill(f,a,patch(f.background,base)); }
    var context = StatusContext {
        path: path, absolute_path: absolute_path, mode: mode, modified: modified,
        focused: focused, row: row, column: column,
        count: count, primary: primary, lines: lines, base: base,
        text: text, first: first, past: if past < 0 { text.len } else { past }, ..
    };
    if f.document_diagnostics[0] >= 0 { context.diagnostics = f.document_diagnostics; }
    else {
        for d in f.diagnostics { context.diagnostics[if d.level_present { d.severity-1 } else { 3 }] += 1; }
    }
    var lhs = StatusParts {};
    var rhs = StatusParts {};
    var middle = StatusParts {};
    status_parts(f,context,length,opts,layout_value(opts.layout,f.layout_bytes,LAYOUT_LEFT,opts.status.left),lhs);
    status_parts(f,context,length,opts,layout_value(opts.layout,f.layout_bytes,LAYOUT_RIGHT,opts.status.right),rhs);
    status_parts(f,context,length,opts,layout_value(opts.layout,f.layout_bytes,LAYOUT_CENTER,opts.status.center),middle);
    let rw = min(rhs.width,a.width);
    let lw = min(lhs.width,a.width-rw);
    let mw = min(middle.width,max(0,a.width-2*max(lw,rw)-2));
    display_status(f,a.x,a.y,lw,lhs);
    display_status(f,right(a)-rw,a.y,rw,rhs);
    display_status(f,a.x+a.width/2-mw/2,a.y,mw,middle);
}
