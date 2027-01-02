// The texts of serde_json::from_value for a value that codec.goose rejects,
// and Rust's Debug form of a JSON value, which the fork shows for the body of
// a failed request.
namespace dap_wire;

import dap_types.codec;
import stdx.debug;
import stdx.serde;

fn scalar_name(tag: Tag) -> const u8[:] {
    match tag {
        Boolean => { return "a boolean"; },
        Byte => { return "u8"; },
        Environment => { return "a map"; },
        Path => { return "path string"; },
        Signed32 => { return "i32"; },
        ThreadId => { return "isize"; },
        Unit => { return "unit"; },
        Unsigned => { return "usize"; },
        Unsigned64 => { return "u64"; },
        Unsigned32 => { return "u32"; },
        _ => { return "a string"; },
    }
}

fn connection_error(n: json::WireNode?, err: u8[>..]&) {
    let text, named = json::as_string(n);
    if named { format(err, "unknown variant \x60", text, "\x60, expected \x60launch\x60 or \x60attach\x60"); return; }
    let child .= rpc::first(n);
    guard child else {
        if rpc::object(n) { err.append("invalid value: map, expected map with a single key"); }
        else { serde::unexpected(n, "string or map", err); }
        return;
    }
    if !rpc::object(n) { serde::unexpected(n, "string or map", err); return; }
    if child.next { err.append("invalid value: map, expected map with a single key"); return; }
    if child.key == "launch" || child.key == "attach" { serde::unexpected(child, "unit", err); return; }
    format(err, "unknown variant \x60", child.key, "\x60, expected \x60launch\x60 or \x60attach\x60");
}

fn scalar_error(tag: Tag, n: json::WireNode?, err: u8[>..]&) {
    if tag == Tag.ConnectionType { connection_error(n, err); return; }
    if tag == Tag.ModuleId { err.append("data did not match any variant of untagged enum NumberOrString"); return; }
    if tag == Tag.Environment && rpc::object(n) {
        var entry .= rpc::first(n);
        while entry {
            if !rpc::string_field(entry) { serde::unexpected(entry, "a string", err); return; }
            entry .= entry.next;
        }
    }
    let integral = tag == Tag.Byte || tag == Tag.Signed32 || tag == Tag.ThreadId || tag == Tag.Unsigned ||
                   tag == Tag.Unsigned64 || tag == Tag.Unsigned32;
    guard n else { return; }
    var whole = false;
    match n.val { Int => { whole = true; }, UInt => { whole = true; }, _ => {}, }
    serde::unexpected(n, scalar_name(tag), err, integral && whole);
}

fn length_error(spec: const Record&, found: i64, err: u8[>..]&) {
    let count = spec.fields.len;
    format(err, "invalid length ", found, ", expected struct ", spec.name, " with ", count,
           if count == 1 { " element" } else { " elements" });
}

// Report the first value that fails, in serde_json's order: the members of
// an object as they are sorted, then those that are absent. The caller has
// sorted the members. Elements of a list come in their own order.
recursive fn explain(tag: Tag, n: json::WireNode?, err: u8[>..]&, optional: bool = false, many: bool = false) -> bool {
    if optional && !rpc::nonnull(n) { return true; }
    if many {
        if !rpc::array(n) { serde::unexpected(n, "a sequence", err); return false; }
        var item .= rpc::first(n);
        while item {
            if !explain(tag, item, err) { return false; }
            item .= item.next;
        }
        return true;
    }
    let spec .= record(tag);
    guard spec else {
        if scalar(tag, n) { return true; }
        scalar_error(tag, n, err);
        return false;
    }
    var child .= rpc::first(n);
    if rpc::array(n) {
        for f, i in spec.fields {
            guard child else { length_error(spec, i, err); return false; }
            if !explain(f.tag, child, err, f.presence != Presence.Required, f.many) { return false; }
            child .= child.next;
        }
        if !child { return true; }
        var count = spec.fields.len;
        while child { count++; child .= child.next; }
        format(err, "invalid length ", count, ", expected fewer elements in array");
        return false;
    }
    if !rpc::object(n) {
        var name: u8[>..] = [];
        format(name, "struct ", spec.name);
        serde::unexpected(n, name, err);
        return false;
    }
    while child {
        for f in spec.fields {
            if f.key == child.key && !explain(f.tag, child, err, f.presence != Presence.Required, f.many) { return false; }
        }
        child .= child.next;
    }
    for f in spec.fields {
        if f.presence != Presence.Required || json::member(n, f.key) { continue; }
        format(err, "missing field \x60", f.key, "\x60");
        return false;
    }
    true
}

recursive fn debug_value(out: u8[>..]&, n: json::WireNode?) {
    guard n else { out.append("Null"); return; }
    match n.val {
        Null => { out.append("Null"); },
        Bool b => { format(out, "Bool(", if b.v { "true" } else { "false" }, ")"); },
        Str s => { out.append("String("); debug::quoted(out, s.s); out.push(')'); },
        Arr => { debug_members(out, n, "Array [", "]"); },
        Obj => { debug_members(out, n, "Object {", "}"); },
        _ => { out.append("Number("); rpc::value(out, n); out.push(')'); },
    }
}

recursive fn debug_members(out: u8[>..]&, n: json::WireNode?, open: const u8[:], close: const u8[:]) {
    out.append(open);
    var child .= rpc::first(n);
    while child {
        if rpc::object(n) { debug::quoted(out, child.key); out.append(": "); }
        debug_value(out, child);
        child .= child.next;
        if child { out.append(", "); }
    }
    out.append(close);
}
