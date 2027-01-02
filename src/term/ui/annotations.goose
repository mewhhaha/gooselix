// helix-view/src/view.rs, View::text_annotations. Layout and mouse
// operations can target a split other than the one drawn last. Keep the
// input to each pane's formatter alive between terminal frames.
namespace tui;
import std;
import core.transaction;
import tui.buffer;

struct AnnotationEntry {
    id: i64,
    view: i64,
    revision: i64,
    used: i64,
    cursor: i64,
    expanded: bool,
    hint_layout: i64,
    hint: i64, hints: i64,
    note: i64, notes: i64,
    label: i64, labels: i64,
}

struct ViewAnnotations {
    cursor: i64,
    expanded: bool,
    hint_layout: i64,
    hints: const Inlay[:],
    notes: const Diagnostic[:],
    labels: const u8[:],
}

root struct AnnotationCache {
    clock: i64 = 0,
    entries: AnnotationEntry[>..] = [],
    hints: Inlay[>..] = [],
    notes: Diagnostic[>..] = [],
    labels: u8[>..] = [],
}
var pane_notes = AnnotationCache {};

fn annotation_index(id: i64) -> i64 {
    if id > 0 {
        for &entry, i in pane_notes.entries {
            if entry.id == id { return i; }
        }
    }
    -1
}

fn has_annotations(vp: const Viewport&, opts: const Options&) -> bool {
    let i = annotation_index(vp.annotation_id);
    i >= 0 && pane_notes.entries[i].revision == opts.revision &&
        (opts.diagnostic_view < 0 || pane_notes.entries[i].view == opts.diagnostic_view)
}

fn view_annotations(vp: const Viewport&) -> ViewAnnotations {
    let i = annotation_index(vp.annotation_id);
    if i < 0 {
        return ViewAnnotations { cursor: 0, expanded: false, hint_layout: 0,
            hints: pane_notes.hints[..0], notes: pane_notes.notes[..0], labels: pane_notes.labels[..0] };
    }
    let entry = pane_notes.entries[i];
    ViewAnnotations {
        cursor: entry.cursor, expanded: entry.expanded, hint_layout: entry.hint_layout,
        hints: pane_notes.hints[entry.hint..entry.hint+entry.hints],
        notes: pane_notes.notes[entry.note..entry.note+entry.notes],
        labels: pane_notes.labels[entry.label..entry.label+entry.labels]
    }
}

// Long wrapped lines can reuse checkpoints across selections and views,
// but only for the exact sequence of widths, grapheme positions and breaks.
fn annotation_layout(revision: i64, hints: const Inlay[:]) -> i64 {
    for &entry in pane_notes.entries {
        if entry.revision == revision && entry.hints == hints.len &&
           bytes_of(pane_notes.hints[entry.hint..entry.hint+entry.hints]) == bytes_of(hints) {
            return entry.hint_layout;
        }
    }
    -1
}

fn touch_annotations(vp: const Viewport&, cursor: i64, expanded: bool) {
    let i = annotation_index(vp.annotation_id);
    if i < 0 { return; }
    pane_notes.clock += 1;
    let entry .= pane_notes.entries[i];
    entry.used = pane_notes.clock;
    entry.cursor = cursor;
    entry.expanded = expanded;
}

// Past every filter, so a diagnostic with this severity shows no message.
const REMOVED = 5;

// Document::apply moves diagnostics and hints with the text, and the view
// follows the cursor before the services send them for the next frame.
fn map_annotations(doc: i64, revision: i64, old: const hx::Replaced&, t: const hx::Transaction&) {
    for &entry in pane_notes.entries {
        if (entry.view & 0xffffffff) != doc || entry.revision != revision { continue; }
        var mapping = hx::Mapping {};
        entry.cursor = hx::map_endpoint(old, t, mapping, entry.cursor, hx::Assoc.After);
        for &hint in pane_notes.hints[entry.hint..entry.hint+entry.hints] {
            hint.pos = hx::map_endpoint(old, t, mapping, hint.pos, hx::Assoc.After);
        }
        for &note in pane_notes.notes[entry.note..entry.note+entry.notes] {
            let empty = note.start == note.end;
            var right = mapping;
            note.start = hx::map_endpoint(old, t, mapping, note.start, hx::Assoc.After);
            note.end = hx::map_endpoint(old, t, right, note.end, hx::Assoc.Before);
            // Deleting the whole range also removes its message.
            if empty { note.end = note.start; }
            else if note.start >= note.end { note.severity = REMOVED; }
        }
        if entry.hints > 0 {
            pane_notes.clock += 1;
            entry.hint_layout = pane_notes.clock;
        }
    }
}

fn advance_annotations(doc: i64, before: i64, after: i64) {
    for &entry in pane_notes.entries {
        if (entry.view & 0xffffffff) == doc && entry.revision == before { entry.revision = after; }
    }
}

// On a completed or cancelled jump, ensure_cursor runs before the next
// frame. Keep the pane's hints and diagnostics, but measure the destination
// using the original text again. A new layout ID invalidates wrap points.
fn remove_jump_labels(vp: Viewport&) {
    let i = annotation_index(vp.annotation_id);
    if i < 0 { return; }
    let e = pane_notes.entries[i];
    let past = e.hint+e.hints;
    var at = e.hint;
    for j in e.hint..past {
        let hint = pane_notes.hints[j];
        if hint.kind != InlayKind.JumpLabel {
            if j != at { pane_notes.hints[at] = hint; }
            at += 1;
        }
    }
    if at == past { return; }
    if at == e.hint && e.notes == 0 {
        discard_annotations(i);
        vp.annotation_id = 0;
        vp.virtual_offset = 0;
        return;
    }
    let count = past-at;
    let hints .= pane_notes.hints;
    hints[at..hints.len-count].move_from(hints[past..]);
    hints.pop_n(count);
    for j in i+1..pane_notes.entries.len { pane_notes.entries[j].hint -= count; }
    pane_notes.clock += 1;
    pane_notes.entries[i].hint_layout = if at == e.hint { 0 } else { pane_notes.clock };
    pane_notes.entries[i].hints -= count;
}

fn discard_annotations(i: i64) {
    let e = pane_notes.entries[i];
    let hints .= pane_notes.hints;
    let notes .= pane_notes.notes;
    let labels .= pane_notes.labels;
    if e.hints > 0 {
        hints[e.hint..hints.len-e.hints].move_from(hints[e.hint+e.hints..]);
        hints.pop_n(e.hints);
    }
    if e.notes > 0 {
        notes[e.note..notes.len-e.notes].move_from(notes[e.note+e.notes..]);
        notes.pop_n(e.notes);
    }
    if e.labels > 0 {
        labels[e.label..labels.len-e.labels].move_from(labels[e.label+e.labels..]);
        labels.pop_n(e.labels);
    }
    let entries .= pane_notes.entries;
    for j in i+1..entries.len {
        var next = entries[j];
        next.hint -= e.hints;
        next.note -= e.notes;
        next.label -= e.labels;
        entries[j-1] = next;
    }
    entries.pop_n(1);
}

fn bind_annotations(f: const Frame&, vp: Viewport&, opts: const Options&, cursor: i64, expanded: bool) {
    let c = opts.diagnostics;
    let inline = f.diagnostics.len > 0 && (c.cursor_line > 0 || c.other_lines > 0) &&
                 vp.width >= c.min_diagnostic_width+c.prefix_len;
    let slot = annotation_index(vp.annotation_id);
    let same = slot >= 0 && pane_notes.entries[slot].view == opts.diagnostic_view;
    if opts.revision < 0 || (!inline && f.inlays.len == 0) {
        if same { discard_annotations(slot); }
        vp.virtual_offset = 0;
        vp.annotation_id = 0;
        return;
    }
    let notes = f.diagnostics[..(if inline { f.diagnostics.len } else { 0 })];
    let labels = f.labels[..(if inline { f.labels.len } else { 0 })];
    let layout = if f.inlays.len > 0 { annotation_layout(opts.revision, f.inlays) } else { 0 };
    if same {
        let old = view_annotations(vp);
        if pane_notes.entries[slot].revision == opts.revision && old.hint_layout == layout &&
           bytes_of(old.notes) == bytes_of(notes) && old.labels == labels {
            touch_annotations(vp, cursor, expanded);
            return;
        }
        discard_annotations(slot);
    }
    // Limit retention across splits to eight MiB and sixteen panes. As
    // with an unsplit viewport, one oversized current pane still works.
    let bytes = bytes_of(f.inlays).len+bytes_of(notes).len+labels.len;
    while pane_notes.entries.len > 0 &&
          (pane_notes.entries.len >= 16 || bytes_of(pane_notes.hints).len+
           bytes_of(pane_notes.notes).len+pane_notes.labels.len+bytes > 8*1024*1024) {
        var oldest = 0;
        for &entry, i in pane_notes.entries {
            if entry.used < pane_notes.entries[oldest].used { oldest = i; }
        }
        discard_annotations(oldest);
    }
    pane_notes.clock += 1;
    vp.annotation_id = pane_notes.clock;
    pane_notes.entries.push(AnnotationEntry {
        id: vp.annotation_id, view: opts.diagnostic_view, revision: opts.revision,
        used: pane_notes.clock, cursor: cursor, expanded: expanded,
        hint_layout: if layout < 0 { vp.annotation_id } else { layout },
        hint: pane_notes.hints.len, hints: f.inlays.len,
        note: pane_notes.notes.len, notes: notes.len,
        label: pane_notes.labels.len, labels: labels.len
    });
    pane_notes.hints.append(f.inlays);
    pane_notes.notes.append(notes);
    pane_notes.labels.append(labels);
}
