// helix-term/src/compositor.rs stacks its layers. The editor keeps one open
// picker and one open prompt. An answer that opens another one puts the old
// one aside here until the new one closes.
namespace editor;

import std;
import core.selection;
import view.editor;
import term.commands.global_search;
import term.picker;
import term.prompt;
import term.ui.picker_match;
import lsp.last_menu;

struct Layer {
    // What a prompt needs besides its text.
    prompt: Prompt = Prompt.None, primary: i64 = 0, top: i64 = 0, left: i64 = 0, wrap: i64 = 0,
    virtual: i64 = 0, rename: i64 = -1,
    // A picker that was open above a prompt returns to it.
    over_prompt: bool = false,
    picker: Picker = Picker.None, table: pick::Table = pick::Table.Files,
    count: i64 = 0, register: i64 = -1, pos: i64 = 0, total: i64 = 0, due: i64 = -1, busy: bool = false,
    published: i64 = 0, anchor_row: i64 = -1, anchor_byte: i64 = -1, refresh: i64 = 0, preview: bool = false,
    preview_line: i64 = -1, preview_last_line: i64 = -1, preview_index: i64 = -1, preview_doc: i64 = -1,
    preview_revision: i64 = -1, file_rows: i64 = 0, split: tui::Split = tui::Split.Replace, fallback: tui::Split = tui::Split.Replace, choice: i64 = 0,
    opened: i64 = 0, dialog: bool = false, service_preview: bool = false, dynamic_symbols: bool = false,
    // Where the layer's values end in the shared arrays.
    raw: i64 = 0, ranges: i64 = 0, targets: i64 = 0, candidates: i64 = 0, selections: i64 = 0,
}

root struct Layers {
    items: Layer[>..] = [],
    bytes: u8[>..] = [], ends: i64[>..] = [],
    raw: RawPath[>..] = [], ranges: PickerRange[>..] = [], targets: Choice[>..] = [],
    candidates: i64[>..] = [], selections: hx::Range[>..] = [],
}

// The layers below the open one, and a place for that one while the layer
// beneath it is drawn.
var beneath = Layers {};
var lifted = Layers {};
var lowered_prompt = false;

fn put(layers: Layers&, value: const u8[:]) {
    layers.bytes.append(value);
    layers.ends.push(layers.bytes.len);
}

// Values come back in the reverse order.
fn take(layers: Layers&, out: u8[>..]&) {
    layers.ends.pop_n(1);
    let start = if layers.ends.len > 0 { layers.ends[layers.ends.len-1] } else { 0 };
    out.clear();
    out.append(layers.bytes[start..]);
    layers.bytes.pop_n(layers.bytes.len-start);
}

fn put_picker(layers: Layers&, e: const Editor&) {
    var layer = Layer {};
    layer.over_prompt = prompting(e);
    layer.picker = e.picker;
    layer.count = e.picker_count;
    layer.register = e.picker_reg;
    layer.pos = e.picker_pos;
    layer.total = e.picker_total;
    layer.due = e.picker_due;
    layer.busy = e.picker_busy;
    layer.published = e.picker_published;
    layer.anchor_row = e.picker_anchor_row;
    layer.anchor_byte = e.picker_anchor_byte;
    layer.refresh = e.picker_refresh;
    layer.preview = e.picker_preview;
    layer.preview_line = e.preview_line;
    layer.preview_last_line = e.preview_last_line;
    layer.preview_index = e.preview_index;
    layer.preview_doc = e.preview_doc;
    layer.preview_revision = e.preview_revision;
    layer.file_rows = e.file_rows;
    layer.split = e.picker_split;
    layer.fallback = e.picker_default;
    layer.choice = e.choice;
    layer.opened = e.picker_opened;
    layer.dialog = e.service_dialog;
    layer.service_preview = e.service_preview;
    layer.dynamic_symbols = e.dynamic_symbols;
    layer.raw = layers.raw.len;
    layer.ranges = layers.ranges.len;
    layer.targets = layers.targets.len;
    layer.candidates = layers.candidates.len;
    layers.items.push(layer);
    layers.raw.append(e.raw_paths);
    layers.ranges.append(e.picker_ranges);
    layers.targets.append(e.targets);
    layers.candidates.append(e.candidates);
    layer.table = e.table;
    put(layers, e.choices);
    put(layers, e.filtered);
    put(layers, e.choice_data);
    put(layers, e.query);
    put(layers, e.picker_pattern);
    put(layers, e.picker_fields);
    put(layers, e.picker_path);
    put(layers, e.picker_root);
    put(layers, e.preview);
    put(layers, e.preview_name);
}

fn take_picker(layers: Layers&, e: Editor&) {
    let layer = layers.items[layers.items.len-1];
    layers.items.pop_n(1);
    take(layers, e.preview_name);
    take(layers, e.preview);
    take(layers, e.picker_root);
    take(layers, e.picker_path);
    take(layers, e.picker_fields);
    take(layers, e.picker_pattern);
    take(layers, e.query);
    take(layers, e.choice_data);
    take(layers, e.filtered);
    take(layers, e.choices);
    e.table = layer.table;
    e.picker = layer.picker;
    e.picker_count = layer.count;
    e.picker_reg = layer.register;
    e.picker_pos = layer.pos;
    e.picker_total = layer.total;
    e.picker_due = layer.due;
    e.picker_busy = layer.busy;
    e.picker_published = layer.published;
    e.picker_anchor_row = layer.anchor_row;
    e.picker_anchor_byte = layer.anchor_byte;
    e.picker_refresh = layer.refresh;
    e.picker_preview = layer.preview;
    e.preview_line = layer.preview_line;
    e.preview_last_line = layer.preview_last_line;
    e.preview_index = layer.preview_index;
    e.preview_doc = layer.preview_doc;
    e.preview_revision = layer.preview_revision;
    e.file_rows = layer.file_rows;
    e.picker_split = layer.split;
    e.picker_default = layer.fallback;
    e.choice = layer.choice;
    e.picker_opened = layer.opened;
    e.service_dialog = layer.dialog;
    e.service_preview = layer.service_preview;
    e.dynamic_symbols = layer.dynamic_symbols;
    e.raw_paths.clear();
    e.raw_paths.append(layers.raw[layer.raw..]);
    layers.raw.pop_n(layers.raw.len-layer.raw);
    e.picker_ranges.clear();
    e.picker_ranges.append(layers.ranges[layer.ranges..]);
    layers.ranges.pop_n(layers.ranges.len-layer.ranges);
    e.targets.clear();
    e.targets.append(layers.targets[layer.targets..]);
    layers.targets.pop_n(layers.targets.len-layer.targets);
    e.candidates.clear();
    e.candidates.append(layers.candidates[layer.candidates..]);
    layers.candidates.pop_n(layers.candidates.len-layer.candidates);
}

fn put_prompt(layers: Layers&, e: const Editor&) {
    var layer = Layer { prompt: e.prompt_kind, .. };
    layer.primary = e.prompt_primary;
    layer.top = e.prompt_top;
    layer.left = e.prompt_left;
    layer.wrap = e.prompt_wrap;
    layer.virtual = e.prompt_virtual;
    layer.rename = e.rename_register;
    layer.pos = e.prompt_pos;
    layer.selections = layers.selections.len;
    layers.items.push(layer);
    layers.selections.append(e.prompt_ranges);
    put(layers, e.prompt_label);
    put(layers, e.prompt);
}

fn take_prompt(layers: Layers&, e: Editor&) {
    let layer = layers.items[layers.items.len-1];
    layers.items.pop_n(1);
    var text: u8[>..] = [];
    var title: u8[>..] = [];
    take(layers, text);
    take(layers, title);
    start_prompt(e, layer.prompt);
    e.prompt_label.clear();
    e.prompt_label.append(title);
    e.prompt.append(text);
    e.prompt_pos = layer.pos;
    e.rename_register = layer.rename;
    e.prompt_ranges.clear();
    e.prompt_ranges.append(layers.selections[layer.selections..]);
    layers.selections.pop_n(layers.selections.len-layer.selections);
    e.prompt_primary = layer.primary;
    e.prompt_top = layer.top;
    e.prompt_left = layer.left;
    e.prompt_wrap = layer.wrap;
    e.prompt_virtual = layer.virtual;
    if text.len > 0 { update_prompt(e); }
}

// Put the open picker aside for another picker, menu or prompt. Its scan
// goes on when it returns. By now the services have a new menu, and kept
// the old one.
fn cover_picker(e: Editor&) {
    if !picking(e) { return; }
    put_picker(beneath, e);
    svc::put_menu(svc::beneath, svc::spare_menu);
    pick::cancel_preview();
    pick::cancel_filter();
    e.picker_busy = false;
    e.service_dialog = false;
    e.picker = Picker.None;
}

fn cover_prompt(e: Editor&) {
    if !prompting(e) { return; }
    put_prompt(beneath, e);
    cancel_regex_preview(e);
    e.prompt_kind = Prompt.None;
}

// Return to the layer that the closed one had covered.
fn uncover(e: Editor&) {
    if beneath.items.len == 0 || picking(e) { return; }
    let last = beneath.items[beneath.items.len-1];
    if prompting(e) && !last.over_prompt { return; }
    if last.prompt != Prompt.None { take_prompt(beneath, e); return; }
    take_picker(beneath, e);
    svc::take_menu(svc::beneath);
    if e.service_dialog { return; }
    pick::cancel_filter();
    let choice = e.choice;
    let busy = e.picker_busy;
    if lists_files(e) { e.picker_path.clear(); }
    publish_rows(e, true);
    e.choice = choice;
    e.picker_busy = e.picker_busy || busy;
}

// A menu or a prompt is drawn over the picker beneath it.
fn lower_layer(e: Editor&) -> bool {
    if beneath.items.len == 0 || beneath.items[beneath.items.len-1].prompt != Prompt.None { return false; }
    lowered_prompt = beneath.items[beneath.items.len-1].over_prompt;
    put_picker(lifted, e);
    svc::put_menu(svc::lifted, svc::menu);
    take_picker(beneath, e);
    svc::take_menu(svc::beneath);
    true
}

fn raise_layer(e: Editor&) {
    put_picker(beneath, e);
    beneath.items[beneath.items.len-1].over_prompt = lowered_prompt;
    svc::put_menu(svc::beneath, svc::menu);
    take_picker(lifted, e);
    svc::take_menu(svc::lifted);
}

fn scan_waits() -> bool {
    for layer in beneath.items { if layer.busy { return true; } }
    false
}
