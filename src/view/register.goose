// helix-view/src/register.rs
namespace reg;
import std;
import slice_pool;
import core.selection;
import view.clipboard;

struct Span { start: i64, end: i64 }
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
    data: Span = Span { start:0,end:0 },
    items: Span = Span { start:0,end:0 },
}

root struct Registers {
    list: Register[>..] = [],
    last_search: i64 = '/',
}

fn clear(regs: Registers&, name: i64) {
    for &entry in regs.list {
        if entry.name != name && name >= 0 { continue; }
        if entry.data.start < entry.data.end { free_slice(bytes,bytes.items[entry.data.start..entry.data.end]); }
        if entry.items.start < entry.items.end { free_slice(spans,spans.items[entry.items.start..entry.items.end]); }
        entry = Register { name:entry.name, .. };
    }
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
    clear(regs,name);
    var index = -1;
    for entry,i in regs.list { if entry.name == name { index = i; break; } }
    if index < 0 {
        index = regs.list.len;
        regs.list.push(Register { name:name, .. });
    }
    if v.data.len > 0 {
        let data = alloc_copy(bytes,v.data[..]);
        let start = bytes.items.range_index(data);
        regs.list[index].data = Span { start:start,end:start+data.len };
    }
    if v.items.len > 0 {
        let items = alloc_copy(spans,v.items[..]);
        let start = spans.items.range_index(items);
        regs.list[index].items = Span { start:start,end:start+items.len };
    }
    return true;
}

fn set(regs: Registers&, name: i64, value: const u8[:]) -> bool {
    var v = Values {};
    add(v,value);
    return write(regs,name,v);
}

fn saved(regs: const Registers&, name: i64, out: Values&, limit: i64 = -1) {
    for entry in regs.list {
        if entry.name == name {
            let end = if limit < 0 { entry.items.end }
                      else { entry.items.start+min(limit,entry.items.end-entry.items.start) };
            for s in spans.items[entry.items.start..end] {
                add(out,bytes.items[entry.data.start+s.start..entry.data.start+s.end]);
            }
            break;
        }
    }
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

    // The clipboard represents all fragments joined into a single string.
    // Verify that full value before returning a bounded prefix.
    var got: u8[>..] = [];
    if !clipboard::transfer(name == '*',false,"",got) { saved(regs,name,out,limit); return; }
    var joined: u8[>..] = [];
    var stored = Values {};
    saved(regs,name,stored);
    join(stored,"\n",joined);
    if got == joined { saved(regs,name,out,limit); }
    else { add(out,got); }
}

fn prepend(regs: Registers&, name: i64, value: const u8[:]) -> bool {
    var v = Values {};
    add(v,value);
    saved(regs,name,v);
    return write(regs,name,v);
}
