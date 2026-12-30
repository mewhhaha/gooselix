// helix-view/src/register.rs
namespace reg;
import std;
import slice_pool;
import core.selection;
import view.clipboard;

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
    let item = v.items[clamp(i,0,v.items.len-1)];
    return v.data[item.start..item.end];
}

fn join(v: const Values&, sep: const u8[:], out: u8[>..]&) {
    for _,i in v.items {
        if i > 0 { out.append(sep); }
        out.append(get(v,i));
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
}

fn release(entry: Register&) {
    if entry.data_capacity > 0 {
        free_slice(bytes,bytes.items[entry.data.start..entry.data.start+entry.data_capacity]);
    }
    if entry.item_capacity > 0 {
        free_slice(spans,spans.items[entry.items.end-entry.item_capacity..entry.items.end]);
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
        remove_at(regs.list,i);
        return;
    }
}

fn slot(regs: Registers&, name: i64) -> i64 {
    for entry,i in regs.list { if entry.name == name { return i; } }
    regs.list.push(Register { name:name, .. });
    return regs.list.len-1;
}

fn write(regs: Registers&, name: i64, v: const Values&) -> bool {
    if name == '_' { return true; }
    if name == '.' || name == '#' || name == '%' { return false; }
    if name == '*' || name == '+' {
        var joined: u8[>..] = [];
        var out: u8[>..] = [];
        join(v,"\n",joined);
        if !clipboard::transfer(name == '*',true,joined,out) { return false; }
    }
    let index = slot(regs,name);
    release(regs.list[index]);
    if v.data.len > 0 {
        let data = alloc_copy(bytes,v.data[..]);
        let start = bytes.items.range_index(data);
        regs.list[index].data = Span { start:start,end:start+data.len };
        regs.list[index].data_capacity = data.len;
    }
    if v.items.len > 0 {
        let items = alloc_copy(spans,v.items[..]);
        let start = spans.items.range_index(items);
        regs.list[index].items = Span { start:start,end:start+items.len };
        regs.list[index].item_capacity = items.len;
    }
    return true;
}

fn set(regs: Registers&, name: i64, value: const u8[:]) -> bool {
    var v = Values {};
    add(v,value);
    return write(regs,name,v);
}

fn stored(regs: const Registers&, name: i64) -> Register {
    for entry in regs.list { if entry.name == name { return entry; } }
    return Register { name:name, .. };
}

fn stored_value(entry: Register, index: i64) -> const u8[:] {
    if index < 0 || index >= entry.items.end-entry.items.start { return ""; }
    let item = spans.items[entry.items.start+index];
    return bytes.items[entry.data.start+item.start..entry.data.start+item.end];
}

fn saved(regs: const Registers&, name: i64, out: Values&, limit: i64 = -1) {
    let entry = stored(regs,name);
    let count = entry.items.end-entry.items.start;
    let end = if limit < 0 { count } else { min(limit,count) };
    for i in end { add(out,stored_value(entry,i)); }
}

// Each saved fragment and its separator must match. Helix permits trailing
// bytes from the provider, for example a final newline after the last item.
// Absent registers and registers holding zero fragments differ on empty reads.
fn contents_are_saved(regs: const Registers&, name: i64, contents: const u8[:]) -> bool {
    for entry in regs.list {
        if entry.name != name { continue; }
        if entry.items.start == entry.items.end { return contents.len == 0; }
        var p = 0;
        for span,i in spans.items[entry.items.start..entry.items.end] {
            if i > 0 {
                if p >= contents.len || contents[p] != '\n' { return false; }
                p += 1;
            }
            let value = bytes.items[entry.data.start+span.start..entry.data.start+span.end];
            if !starts_with(contents[p..],value) { return false; }
            p += value.len;
        }
        return true;
    }
    false
}

fn write_only_clipboard() -> bool {
    let provider = clipboard::provider();
    return provider == "none" || provider == "termcode";
}

fn read(regs: const Registers&, name: i64, text: const u8[:], ranges: const hx::Range[:],
        path: const u8[:], out: Values&, limit: i64 = -1) {
    if name == '_' || limit == 0 { return; }
    if name == '%' { add(out,if path.len == 0 { "[scratch]" } else { path }); return; }
    if name == '#' || name == '.' {
        var number: u8[>..] = [];
        for r,i in ranges {
            if i == limit { break; }
            if name == '.' { add(out,hx::fragment(text,r)); }
            else {
                number.clear();
                format(number,i+1);
                add(out,number);
            }
        }
        return;
    }
    if name != '*' && name != '+' { saved(regs,name,out,limit); return; }

    if write_only_clipboard() { saved(regs,name,out,limit); return; }
    var got: u8[>..] = [];
    if !clipboard::transfer(name == '*',false,"",got) { return; }
    if contents_are_saved(regs,name,got) { saved(regs,name,out,limit); }
    else { add(out,got); }
}

// Prepending history entries is amortized constant time. Grow the byte run
// towards the right and its span list towards the left. The first span
// always identifies the most recent item regardless of allocation order.
fn push_value(entry: Register&, value: const u8[:]) {
    let used = entry.data.end-entry.data.start;
    if used+value.len > entry.data_capacity {
        let capacity = max(used+value.len,max(64,entry.data_capacity*2));
        let base = entry.data.start;
        let data = realloc_slice(bytes,bytes.items[base..base+entry.data_capacity],capacity);
        let start = bytes.items.range_index(data);
        entry.data = Span { start:start,end:start+used };
        entry.data_capacity = capacity;
    }
    let count = entry.items.end-entry.items.start;
    if count == entry.item_capacity {
        let capacity = max(4,count*2);
        let items = realloc_slice(spans,spans.items[entry.items.start..entry.items.end],capacity);
        let end = spans.items.range_index(items)+capacity;
        if count > 0 { items[capacity-count..].move_from(items[..count]); }
        entry.items = Span { start:end-count,end:end };
        entry.item_capacity = capacity;
    }
    for ch,i in value { bytes.items[entry.data.end+i] = ch; }
    entry.data.end += value.len;
    entry.items.start -= 1;
    spans.items[entry.items.start] = Span { start:used,end:used+value.len };
}

fn push(regs: Registers&, name: i64, value: const u8[:], err: u8[>..]&) -> bool {
    if name == '_' { return true; }
    if name == '.' || name == '#' || name == '%' {
        err.append("Register ");
        push_utf8(err,name);
        err.append(" does not support pushing");
        return false;
    }
    if name == '*' || name == '+' {
        if write_only_clipboard() {
            err.append("This clipboard provider does not support reading");
            return false;
        }
        var got: u8[>..] = [];
        if !clipboard::transfer(name == '*',false,"",got) {
            err.append("clipboard provider command failed");
            return false;
        }
        let index = slot(regs,name);
        if !contents_are_saved(regs,name,got) {
            err.append("Failed to push to register ");
            push_utf8(err,name);
            err.append(": clipboard does not match register contents");
            return false;
        }
        var joined: u8[>..] = [];
        joined.append(value);
        if got.len > 0 { joined.push('\n'); joined.append(got); }
        // Register history is committed before the provider attempts to
        // write, even if the external process subsequently returns an error.
        push_value(regs.list[index],value);
        var out: u8[>..] = [];
        if !clipboard::transfer(name == '*',true,joined,out) {
            err.append("clipboard provider command failed");
            return false;
        }
        return true;
    }
    let index = slot(regs,name);
    push_value(regs.list[index],value);
    return true;
}

fn prepend(regs: Registers&, name: i64, value: const u8[:]) -> bool {
    var err: u8[>..] = [];
    return push(regs,name,value,err);
}
