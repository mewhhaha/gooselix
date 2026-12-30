// Variable length status text and lists live outside the copyable Options
// used in render keys. Values up to 64 entries still fit inline. Longer
// entries share one buffer, copied to the frame only on a layout change.
namespace tui;
import std;
import loader.toml;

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
    let size = layout_size(layout,slot);
    if size > 0 && end <= data.len { return data[end-size..end]; }
    return small;
}

fn replace_layout(layout: Layout&, data: u8[>..]&, slot: i64, value: const u8[:]) {
    let end = layout.ends[slot];
    let old = layout_size(layout,slot);
    if old == 0 && value.len == 0 { return; }
    var tail: u8[>..] = [];
    tail.append(data[end..]);
    data.resize(end-old,0);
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
        replace_layout(layout,data,slot,"");
    } else { replace_layout(layout,data,slot,value); }
    if slot == LAYOUT_GUTTERS {
        layout.gutter_numbers = 0;
        for id in value { if id == 2 { layout.gutter_numbers += 1; } }
    }
}

fn list_entry(item: const u8[:], names: const u8[:][:], ids: u8[>..]&) -> bool {
    for name,i in names {
        if item == name { ids.push(i as u8); return true; }
    }
    false
}

fn status_list(layout: Layout&, data: u8[>..]&, slot: i64, dst: u8[..64]&,
               names: const u8[:][:], op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" {
        out.push('[');
        for id,i in layout_value(layout,data,slot,dst) {
            if i > 0 { out.append(", "); }
            format(out,"\"",names[id],"\"");
        }
        out.push(']');
        return true;
    }
    if op != "set" { return false; }
    var items: u8[>..] = [];
    if starts_with(trim(value),"[") {
        var text: u8[>..] = [];
        for part in toml::elements(value) {
            text.clear();
            if !toml::decode(part,text) || !list_entry(text,names,items) { return false; }
        }
    } else if value.len > 0 {
        var first = 0;
        for at in value.len+1 {
            if at < value.len && value[at] != ',' { continue; }
            if !list_entry(trim(value[first..at]),names,items) { return false; }
            first = at+1;
        }
    }
    save_layout(layout,data,slot,dst,items);
    true
}

fn layout_text(layout: Layout&, data: u8[>..]&, slot: i64, dst: u8[..64]&,
               op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" { out.append(layout_value(layout,data,slot,dst)); return true; }
    if op != "set" { return false; }
    save_layout(layout,data,slot,dst,value);
    true
}

// Rulers are the last field, so a per-language ruler list can replace
// the global list locally without moving any of the earlier fields.
fn ruler_values(value: const u8[:], columns: u16[>..]&) -> bool {
    var decoded: u8[>..] = [];
    if starts_with(trim(value),"[") {
        if !toml::array(value,decoded,',') { return false; }
    } else { decoded.append(value); }
    var first = 0;
    for at in decoded.len+1 {
        if at < decoded.len && decoded[at] != ',' { continue; }
        let item = trim(decoded[first..at]);
        first = at+1;
        if item.len == 0 { continue; }
        let n,ok = toml::integer(item);
        if !ok || n < 0 || n > 65535 { return false; }
        columns.push(n as u16);
    }
    true
}
