// helix-view/src/register.rs
namespace reg;
import std;
import slice_pool;
import slice_pool_internal;
import stdx.pool;
import platform.linux;
import core.selection;
import view.clipboard;
import view.encoding;
import term.logging;

struct Span { start: i64 = 0, end: i64 = 0 }
root struct Values {
    data: u8[>..] = [],
    items: Span[>..] = [],
}

fn add(v: Values&, text: const u8[:]) {
    let start = v.data.len;
    v.data.append(text);
    v.items.push(Span { start:start, end:v.data.len });
}

// Pasting to more cursors than fragments repeats the last value.
fn get(v: const Values&, i: i64) -> const u8[:] {
    if v.items.len == 0 { return ""; }
    let item = v.items[clamp(i, 0, v.items.len-1)];
    return v.data[item.start..item.end];
}

fn join(v: const Values&, sep: const u8[:], out: u8[>..]&) {
    for _, i in v.items {
        if i > 0 { out.append(sep); }
        out.append(get(v, i));
    }
}

var bytes = slice_pool<u8> {};
var spans = slice_pool<Span> {};
struct Register {
    name: i64,
    data: Span = Span {},
    items: Span = Span {},
    data_capacity: i64 = 0,
    item_capacity: i64 = 0,
}

root struct Registers {
    list: Register[>..] = [],
    last_search: i64 = '/',
    // Why the last write failed.
    error: u8[>..] = [],
}

fn release(entry: Register&) {
    if entry.data_capacity > 0 {
        free_slice(bytes, bytes.items[entry.data.start..entry.data.start+entry.data_capacity]);
    }
    if entry.item_capacity > 0 {
        free_slice(spans, spans.items[entry.items.end-entry.item_capacity..entry.items.end]);
    }
    entry = Register { name:entry.name, .. };
}

fn clear(regs: Registers&, name: i64) {
    if name < 0 {
        for &entry in regs.list { release(entry); }
        regs.list.clear();
        return;
    }
    for i in regs.list.len {
        if regs.list[i].name != name { continue; }
        release(regs.list[i]);
        remove_at(regs.list, i);
        return;
    }
}

fn slot(regs: Registers&, name: i64) -> i64 {
    for entry, i in regs.list { if entry.name == name { return i; } }
    regs.list.push(Register { name:name, .. });
    return regs.list.len-1;
}

const SIZE_ERROR: const u8[:] = "Register exceeds the size limit for this build";

// The data run grows to the right. Fragment descriptors grow to the
// left so a prepended history entry does not move earlier items.
fn run_info(entry: Register, data: bool) -> i64, i64, i64 {
    if data { return entry.data.start, entry.data.end-entry.data.start, entry.data_capacity; }
    return entry.items.end-entry.item_capacity, entry.items.end-entry.items.start, entry.item_capacity;
}

fn set_run(entry: Register&, data: bool, base: i64, used: i64, capacity: i64) {
    if data {
        entry.data = Span { start:base, end:base+used };
        entry.data_capacity = capacity;
    } else {
        entry.items = Span { start:base+capacity-used, end:base+capacity };
        entry.item_capacity = capacity;
    }
}

// Registers from other sessions may still have live runs in the same
// pool. Simulate freeing just this owner's runs before packing any of them.
fn compact_registers<T>(pool: slice_pool<T>&, list: Register[:], index: i64, data: bool,
                        needed: i64, limit: i64) -> bool {
    var count = needed;
    for entry, i in list {
        if i != index {
            let _, used, _ = run_info(entry, data);
            count += used;
        }
    }
    if count > limit { return false; }
    var nodes: slice_pool_detail::node[>..] = [];
    nodes.append(pool.nodes);
    var tree = pool.tree;
    for entry in list {
        let start, _, capacity = run_info(entry, data);
        if capacity > 0 { slice_pool_detail::release_run(nodes, tree, start, capacity); }
    }
    if nodes.len == 0 { return false; }
    // A completely free backing region can be reused first and then
    // extended, even when appending the whole run would exceed the limit.
    let reused = min(count, pool.items.len);
    let at = slice_pool_detail::place(nodes, tree, pool.items.len, reused);
    if at < 0 || at > limit-count || (reused < count && at != 0) { return false; }

    var packed: T[>..] = [];
    for &entry, i in list {
        let start, used, old = run_info(entry, data);
        let capacity = if i == index { needed } else { used };
        let base = packed.len;
        let first = if data { start } else { start+old-used };
        if !data { packed.resize(base+capacity-used, default<T>()); }
        packed.append(pool.items[first..first+used]);
        if data { packed.resize(base+capacity, default<T>()); }
        if old > 0 { free_slice(pool, pool.items[start..start+old]); }
        set_run(entry, data, at+base, used, capacity);
    }
    let _ = alloc_copy(pool, packed[..reused]);
    if reused < count { let _ = alloc_copy(pool, packed[reused..]); }
    return true;
}

fn reserve_run<T>(pool: slice_pool<T>&, list: Register[:], index: i64, data: bool,
                  needed: i64, limit: i64, grow: bool) -> bool {
    let base, used, old = run_info(list[index], data);
    if needed <= old { return true; }
    if needed > limit { return false; }
    var capacity = if grow { max(needed, max(2*old, if data { 64 } else { 4 })) } else { needed };
    if !pooled::fits(pool, capacity, limit, base, old) {
        if capacity == needed || !pooled::fits(pool, needed, limit, base, old) {
            return compact_registers(pool, list, index, data, needed, limit);
        }
        capacity = needed;
    }
    let run = realloc_slice(pool, pool.items[base..base+old], capacity);
    if !data && used > 0 { run[capacity-used..].move_from(run[old-used..old]); }
    set_run(list[index], data, pool.items.range_index(run), used, capacity);
    return true;
}

fn reserve_register(regs: Registers&, index: i64, size: i64, count: i64, grow: bool) -> bool {
    let limit = unix::document_limit();
    return reserve_run(bytes, regs.list, index, true, size, limit, grow) &&
           reserve_run(spans, regs.list, index, false, count, limit/16, grow);
}

fn drop_new_slot(regs: Registers&, previous: i64) {
    if previous < regs.list.len {
        release(regs.list[previous]);
        regs.list.pop_n(1);
    }
}

fn write(regs: Registers&, name: i64, v: const Values&) -> bool {
    regs.error.clear();
    if name == '_' { return true; }
    if name == '.' || name == '#' || name == '%' {
        regs.error.append("Register ");
        push_utf8(regs.error, name);
        regs.error.append(" does not support writing");
        return false;
    }
    let external = name == '*' || name == '+';
    let previous = regs.list.len;
    let index = slot(regs, name);
    if (external && v.data.len+max(0, v.items.len-1) > unix::document_limit()) ||
       !reserve_register(regs, index, v.data.len, v.items.len, false) {
        regs.error.append(SIZE_ERROR);
        drop_new_slot(regs, previous);
        return false;
    }
    if external {
        var joined: u8[>..] = [];
        join(v, "\n", joined);
        if !clipboard::write(name == '*', joined, regs.error) {
            drop_new_slot(regs, previous);
            return false;
        }
    }
    let entry .= regs.list[index];
    let start = entry.data.start;
    let end = entry.items.end;
    bytes.items[start..start+v.data.len].move_from(v.data[..]);
    spans.items[end-v.items.len..end].move_from(v.items[..]);
    entry.data.end = start+v.data.len;
    entry.items.start = end-v.items.len;
    return true;
}

fn set(regs: Registers&, name: i64, value: const u8[:]) -> bool {
    var v = Values {};
    add(v, value);
    return write(regs, name, v);
}

fn stored(regs: const Registers&, name: i64) -> Register {
    for entry in regs.list { if entry.name == name { return entry; } }
    return Register { name:name, .. };
}

// A register written with an empty list of values is stored too.
fn stores(regs: const Registers&, name: i64) -> bool {
    for entry in regs.list { if entry.name == name { return true; } }
    false
}

// Registers::read returns None only for an ordinary register that was never
// written. Special registers always have a value, even if it is empty.
fn exists(regs: const Registers&, name: i64) -> bool {
    name == '_' || name == '#' || name == '.' || name == '%' || name == '*' || name == '+' ||
        stores(regs, name)
}

fn stored_value(entry: Register, index: i64) -> const u8[:] {
    if index < 0 || index >= entry.items.end-entry.items.start { return ""; }
    let item = spans.items[entry.items.start+index];
    return bytes.items[entry.data.start+item.start..entry.data.start+item.end];
}

fn saved(regs: const Registers&, name: i64, out: Values&, limit: i64 = -1) {
    let entry = stored(regs, name);
    let count = entry.items.end-entry.items.start;
    let end = if limit < 0 { count } else { min(limit, count) };
    for i in end { add(out, stored_value(entry, i)); }
}

// Each saved fragment and its separator must match. Helix permits trailing
// bytes from the provider, for example a final newline after the last item.
// Absent registers and registers holding zero fragments differ on empty reads.
fn contents_are_saved(regs: const Registers&, name: i64, contents: const u8[:]) -> bool {
    for entry in regs.list {
        if entry.name != name { continue; }
        if entry.items.start == entry.items.end { return contents.len == 0; }
        var p = 0;
        for span, i in spans.items[entry.items.start..entry.items.end] {
            if i > 0 {
                if p >= contents.len || contents[p] != '\n' { return false; }
                p += 1;
            }
            let value = bytes.items[entry.data.start+span.start..entry.data.start+span.end];
            if !starts_with(contents[p..], value) { return false; }
            p += value.len;
        }
        return true;
    }
    false
}

fn read(regs: const Registers&, name: i64, text: const u8[:], ranges: const hx::Range[:],
        path: const u8[:], out: Values&, limit: i64 = -1) {
    if name == '_' || limit == 0 { return; }
    if name == '%' {
        var label: u8[>..] = [];
        encoding::append_lossy(if path.len == 0 { "[scratch]" } else { path }, label);
        add(out, label);
        return;
    }
    if name == '#' || name == '.' {
        var number: u8[>..] = [];
        for r, i in ranges {
            if i == limit { break; }
            if name == '.' { add(out, hx::fragment(text, r)); }
            else {
                number.clear();
                format(number, i+1);
                add(out, number);
            }
        }
        return;
    }
    if name != '*' && name != '+' { saved(regs, name, out, limit); return; }

    if clipboard::write_only() { saved(regs, name, out, limit); return; }
    var got: u8[>..] = [];
    var err: u8[>..] = [];
    if !clipboard::read(name == '*', got, err) {
        hxlog::record(hxlog::ERROR, "helix_view::register", if name == '*' { "Failed to read primary clipboard: " }
                      else { "Failed to read system clipboard: " }, err);
        return;
    }
    if contents_are_saved(regs, name, got) { saved(regs, name, out, limit); }
    else { add(out, got); }
}

// Reserve both arrays before changing the visible contents.
fn push_value(regs: Registers&, index: i64, value: const u8[:], err: u8[>..]&) -> bool {
    let before = regs.list[index];
    let used = before.data.end-before.data.start;
    let count = before.items.end-before.items.start;
    if !reserve_register(regs, index, used+value.len, count+1, true) {
        err.append(SIZE_ERROR);
        return false;
    }
    let entry .= regs.list[index];
    bytes.items[entry.data.end..entry.data.end+value.len].move_from(value);
    entry.data.end += value.len;
    entry.items.start -= 1;
    spans.items[entry.items.start] = Span { start:used, end:used+value.len };
    return true;
}

fn push(regs: Registers&, name: i64, value: const u8[:], err: u8[>..]&) -> bool {
    if name == '_' { return true; }
    if name == '.' || name == '#' || name == '%' {
        err.append("Register ");
        push_utf8(err, name);
        err.append(" does not support pushing");
        return false;
    }
    if name == '*' || name == '+' {
        var got: u8[>..] = [];
        if !clipboard::read(name == '*', got, err) { return false; }
        let index = slot(regs, name);
        if !contents_are_saved(regs, name, got) {
            err.append("Failed to push to register ");
            push_utf8(err, name);
            err.append(": clipboard does not match register contents");
            return false;
        }
        if got.len > 0 && value.len+1+got.len > unix::document_limit() {
            err.append(SIZE_ERROR);
            return false;
        }
        var joined: u8[>..] = [];
        joined.append(value);
        if got.len > 0 { joined.push('\n'); joined.append(got); }
        // Register history is committed before the provider attempts to
        // write, even if the external process subsequently returns an error.
        if !push_value(regs, index, value, err) { return false; }
        return clipboard::write(name == '*', joined, err);
    }
    let previous = regs.list.len;
    let index = slot(regs, name);
    if push_value(regs, index, value, err) { return true; }
    drop_new_slot(regs, previous);
    return false;
}

fn prepend(regs: Registers&, name: i64, value: const u8[:]) -> bool {
    var err: u8[>..] = [];
    return push(regs, name, value, err);
}
