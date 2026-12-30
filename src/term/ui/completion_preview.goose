// Port of helix-term/src/ui/completion.rs::PromptEvent::Update.
// Temporary changes are applied to a render-only snapshot. The editor,
// language server, history and committed viewport keep the old revision.
namespace tui;
import std;
import core.transaction;
import core.line_ending;
import lsp.result;
import term.ui.editor;

struct PreviewEdit {
    start: i64, end: i64, from: i64, past: i64,
    row: i64, last: i64, shifted: i64, final_row: i64,
}

fn preview_map(changes: const PreviewEdit[:], pos: i64, inverse: bool,
               line: bool = false, after: bool = false) -> i64 {
    var low = 0;
    var high = changes.len;
    while low < high {
        let half = (low+high)/2;
        let c = changes[half];
        let first = if line { c.row } else if inverse { c.from } else { c.start };
        if first > pos { high = half; } else { low = half+1; }
    }
    if low == 0 { return pos; }
    let c = changes[low-1];
    if line {
        if pos <= c.last { return c.shifted; }
        return pos + c.final_row-c.last;
    }
    if inverse {
        if pos < c.past { return c.start; }
        return pos + c.end-c.past;
    }
    if pos < c.end { return if after { c.past } else { c.from }; }
    if pos == c.start && !after { return c.from; }
    pos + c.past-c.end
}

fn preview_decorations(f: Frame&, changes: const PreviewEdit[:]) {
    for &d in f.diagnostics {
        d.line = preview_map(changes,d.line,false,true);
        d.start = preview_map(changes,d.start,false);
        d.end = preview_map(changes,d.end,false,false,true);
    }
    for &h in f.highlights {
        h.start = preview_map(changes,h.start,false);
        h.end = preview_map(changes,h.end,false,false,true);
    }
    for &c in f.colors {
        c.start = preview_map(changes,c.start,false);
        c.end = preview_map(changes,c.end,false,false,true);
    }
    for &h in f.hunks {
        h.first = preview_map(changes,h.first,false,true);
        h.past = preview_map(changes,h.past,false,true);
    }
    for &b in f.breakpoints { b.line = preview_map(changes,b.line,false,true); }
    for &hint in f.inlays { hint.pos = preview_map(changes,hint.pos,false,false,true); }
}

fn preview_boundary(text: const u8[:], at: i64) -> bool {
    at >= 0 && at <= text.len && (at == text.len || (text[at] & 0xc0) != 0x80)
}

fn draw_completion_view(f: Frame&, pane: Rect, vp: Viewport&, text: const u8[:],
                         ranges: const hx::Range[:], primary: i64, path: const u8[:],
                         mode: const u8[:], modified: bool, focused: bool, opts: const Options&,
                         edits: const svc::Edit[:], replacement: const u8[:],
                         selections: const hx::Range[:] = [], selected: i64 = -1,
                         absolute_path: const u8[:] = "") {
    var transaction = hx::Transaction {};
    var prev = 0;
    for op in edits {
        if op.start < prev || op.end < op.start || op.b < op.a ||
           !preview_boundary(text,op.start) || !preview_boundary(text,op.end) ||
           !preview_boundary(replacement,op.a) || !preview_boundary(replacement,op.b) {
            hx::reset(transaction);
            break;
        }
        hx::change(transaction,op.start,op.end,replacement[op.a..op.b]);
        prev = op.end;
    }
    if transaction.edits.len == 0 {
        draw_view(f,pane,vp,text,ranges,primary,path,mode,modified,focused,opts,absolute_path);
        return;
    }
    var changes: PreviewEdit[>..] = [];
    let displayed .= f.provisional_text;
    displayed.clear();
    prev = 0;
    var row = 0;
    var shift = 0;
    for op in transaction.edits {
        let before = text[prev..op.start];
        displayed.append(before);
        row += hx::line_count(before)-1;
        let old_rows = hx::line_count(text[op.start..op.end])-1;
        let added = transaction.data[op.a..op.b];
        let new_rows = hx::line_count(added)-1;
        changes.push(PreviewEdit { start: op.start, end: op.end,
                         from: displayed.len, past: displayed.len+added.len, row: row,
                         last: row+old_rows, shifted: row+shift, final_row: row+shift+new_rows });
        displayed.append(added);
        prev = op.end;
        row += old_rows;
        shift += new_rows-old_rows;
    }
    displayed.append(text[prev..]);
    var active = primary;
    var mapped: hx::Range[>..] = [];
    if selections.len > 0 {
        mapped.append(selections);
        active = clamp(selected,0,mapped.len-1);
        let forward = primary < 0 || primary >= ranges.len || ranges[primary].anchor <= ranges[primary].head;
        for &r in mapped { r = hx::with_direction(r,forward); }
    } else {
        mapped.append(ranges);
        hx::map_ranges(text,transaction,mapped[..]);
    }
    hx::ensure_invariants(displayed,mapped,active);
    preview_decorations(f,changes);
    var transient = vp;
    transient.top = preview_map(changes,vp.top,false,true);
    var options = opts;
    options.revision = preview_revision(f,displayed);
    options.cursor_smear = false;
    if f.provisional_mouse && f.provisional_revision == opts.revision && f.provisional_ranges.len > 0 {
        transient = f.provisional_view;
        mapped.clear();
        mapped.append(f.provisional_ranges);
        active = f.provisional_primary;
        hx::ensure_invariants(displayed,mapped,active);
    } else {
        f.provisional_mouse = false;
        f.provisional_ranges.clear();
        f.provisional_ranges.append(mapped);
        f.provisional_primary = active;
    }
    draw_view(f,pane,transient,displayed,mapped,active,path,mode,modified,focused,options,absolute_path);
    // The savepoint restores text and selection. Its horizontal viewport
    // still tracks the preview cursor, including between a long suggestion
    // and a short one. Explicit mouse scrolling stays in the virtual view.
    if !f.provisional_mouse && options.follow_cursor { vp.left = transient.left; }
    f.provisional = true;
    f.provisional_view = transient;
    f.provisional_revision = opts.revision;
    // Hit testing, labels and any callbacks still address the real buffer.
    let a = intersection(f.bounds,clip_bottom(pane,1));
    for y in a.y..bottom(a) {
        let line = y*f.bounds.width;
        for &cell in f.cells[line+a.x..line+right(a)] {
            if cell.source >= 0 { cell.source = preview_map(changes,cell.source,true); }
            else if cell.source < -1 {
                cell.source = virtual_source(preview_map(changes,source_offset(cell.source),true));
            }
        }
    }
}
