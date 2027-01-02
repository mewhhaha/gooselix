// Variable length status text and lists live outside the copyable Options
// used in render keys. Values up to 64 entries still fit inline. Longer
// entries share one buffer, copied to the frame only on a layout change.
namespace tui;
import std;
import loader.toml_grammar;
import loader.toml_tree;
import loader.toml_value;
import view.settings;

let LAYOUT_LEFT = 0;
let LAYOUT_CENTER = 1;
let LAYOUT_RIGHT = 2;
let LAYOUT_DIAGNOSTICS = 3;
let LAYOUT_WORKSPACE = 4;
let LAYOUT_SEPARATOR = 5;
let LAYOUT_NORMAL = 6;
let LAYOUT_INSERT = 7;
let LAYOUT_SELECT = 8;
let LAYOUT_GUTTERS = 9;
let LAYOUT_MARKER = 10;
let LAYOUT_RULERS = 11;

struct Layout {
    ends: i64[12] = [0;12],
    revision: i64 = 0,
    gutter_numbers: i64 = 0,
}

var layout_revision: i64 = 0;

fn layout_size(layout: const Layout&, slot: i64) -> i64 {
    layout.ends[slot] - (if slot == 0 { 0 } else { layout.ends[slot-1] })
}

fn layout_value(layout: const Layout&, data: const u8[:], slot: i64,
                small: const u8[:]) -> const u8[:] {
    let end = layout.ends[slot];
    let size = layout_size(layout, slot);
    if size > 0 && end <= data.len { return data[end-size..end]; }
    small
}

fn replace_layout(layout: Layout&, data: u8[>..]&, slot: i64, value: const u8[:]) {
    let end = layout.ends[slot];
    let old = layout_size(layout, slot);
    if old == 0 && value.len == 0 { return; }
    var tail: u8[>..] = [];
    tail.append(data[end..]);
    data.resize(end-old, 0);
    data.append(value);
    data.append(tail);
    for i in slot..layout.ends.len { layout.ends[i] += value.len-old; }
    layout_revision += 1;
    layout.revision = layout_revision;
}

fn save_layout(layout: Layout&, data: u8[>..]&, slot: i64, small: u8[..64]&, value: const u8[:]) {
    small.clear();
    if value.len <= small.cap {
        small.append(value);
        replace_layout(layout, data, slot, "");
    } else { replace_layout(layout, data, slot, value); }
    if slot == LAYOUT_GUTTERS {
        layout.gutter_numbers = 0;
        for id in value { if GUTTERS[id].value == Gutter.LineNumbers { layout.gutter_numbers += 1; } }
    }
}

fn list_entry<T>(name: const u8[:], known: const Named<T>[:], ids: u8[>..]&) -> bool {
    for item, i in known {
        if item.name == name { ids.push(i as u8); return true; }
    }
    false
}

// Whether the gutters or a part of the statusline show the code action hint.
fn lists_hint<T>(ids: const u8[:], known: const Named<T>[:]) -> bool {
    for id in ids { if known[id].name == "code-action-hint" { return true; } }
    false
}

fn layout_list<T>(layout: Layout&, data: u8[>..]&, slot: i64, small: u8[..64]&,
               known: const Named<T>[:], access: Access) -> bool {
    match access {
        Get to => {
            to.out.push('[');
            for id, i in layout_value(layout, data, slot, small) {
                if i > 0 { to.out.append(", "); }
                format(to.out, "\"", known[id].name, "\"");
            }
            to.out.push(']');
        },
        Set from => {
            var t = toml::Tree {};
            var items: u8[>..] = [];
            toml::each(t, toml::value(t, from.value)) { item =>
                if !list_entry(toml::text(t, item), known, items) { return false; }
            };
            save_layout(layout, data, slot, small, items);
        },
    }
    true
}

fn layout_text(layout: Layout&, data: u8[>..]&, slot: i64, small: u8[..64]&, access: Access) -> bool {
    match access {
        Get to => { to.out.append(layout_value(layout, data, slot, small)); },
        Set from => {
            var text: u8[>..] = [];
            text.append(from.value);
            save_layout(layout, data, slot, small, text);
        },
    }
    true
}

fn ruler_values(value: const u8[:], columns: u16[>..]&) -> bool {
    var t = toml::Tree {};
    let root = toml::value(t, value);
    if !toml::is_array(t, root) { return false; }
    toml::each(t, root) { item =>
        let column = toml::unsigned(t, item, 65535);
        if column < 0 { return false; }
        columns.push(column as! u16);
    };
    true
}
