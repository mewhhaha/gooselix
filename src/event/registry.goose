// helix-event/src/registry.rs
namespace event;

import event.hook;

struct Name { a: i64, b: i64 }

root struct Registry {
    bytes: u8[>..] = [],
    names: Name[>..] = [],
    hooks: Hook[>..] = [],
}

fn event_id(reg: const Registry&, name: const u8[:]) -> i64 {
    for s, i in reg.names {
        if reg.bytes[s.a..s.b] == name { return i; }
    }
    -1
}

fn register_event(reg: Registry&, name: const u8[:]) -> bool {
    if event_id(reg, name) >= 0 { return false; }
    let a = reg.bytes.len;
    reg.bytes.append(name);
    reg.names.push(Name { a: a, b: reg.bytes.len });
    true
}

fn register_dynamic_hook(reg: Registry&, name: const u8[:], listener: i64) -> bool {
    let id = event_id(reg, name);
    if id < 0 { return false; }
    reg.hooks.push(Hook { event_id: id, listener: listener });
    true
}

fn dispatch<T, F>(reg: const Registry&, name: const u8[:], value: T&) -> bool {
    let id = event_id(reg, name);
    if id < 0 { return false; }
    for h in reg.hooks {
        if h.event_id == id { F(h.listener, value); }
    }
    true
}
