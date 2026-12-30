// helix-term/src/commands/typed.rs parses :toggle values back through
// editor::Config. Report the first failing field, including its Rust type
// and declared enum order. :set uses a shorter, command-specific message.
namespace config;
import stdx.serde;
import lsp.jsonrpc;
import term.config.validation;

fn field_type(name: const u8[:]) -> const u8[:] {
    var p = name.len;
    while p > 0 && name[p-1] != '.' { p -= 1; }
    let group = group_index(name[..max(0,p-1)]);
    if group < 0 { return ""; }
    let i = member_index(GROUPS[group].fields,name[p..]);
    let ty = member_at(GROUPS[group].types,i);
    if starts_with(ty,"Option<") { return ty[7..ty.len-1]; }
    return ty;
}

fn unknown(kind: const u8[:], key: const u8[:], list: const u8[:], err: u8[>..]&) {
    var count = 0;
    for _ in split(list,' ') { count += 1; }
    format(err,"unknown ",kind," \x60",key,"\x60, expected ");
    if count > 2 { err.append("one of "); }
    var first = true;
    for variant in split(list,' ') {
        if !first { err.append(if count == 2 { " or " } else { ", " }); }
        format(err,"\x60",variant,"\x60");
        first = false;
    }
}

fn untagged(name: const u8[:], err: u8[>..]&) -> bool {
    if name == "auto-save" || starts_with(name,"auto-save.") {
        err.append("data did not match any variant of untagged enum AutoSaveToml");
        return true;
    }
    if name == "whitespace.render" || starts_with(name,"whitespace.render.") {
        err.append("data did not match any variant of untagged enum WhitespaceRender");
        return true;
    }
    return false;
}

fn check_member(group: i64, name: const u8[:], key: const u8[:], err: u8[>..]&) -> bool {
    if group >= 0 && GROUPS[group].strict && member_index(GROUPS[group].fields,key) < 0 {
        if !untagged(name,err) { unknown("field",key,GROUPS[group].fields,err); }
        return false;
    }
    if name == "cursor-shape" && key != "normal" && key != "insert" && key != "select" {
        format(err,"Invalid mode '",key,"'");
        return false;
    }
    return true;
}

// serde also accepts an externally tagged unit variant, e.g. {"bar":null}.
fn unit_variant(node: json::WireNode?, list: const u8[:], err: u8[>..]&) -> const u8[:], bool {
    let text,is_text = json::as_string(node);
    if is_text {
        if member_index(list,text) >= 0 { return text,true; }
        unknown("variant",text,list,err);
    } else if rpc::object(node) {
        let field .= rpc::first(node);
        if field && !field.next {
            if member_index(list,field.key) < 0 { unknown("variant",field.key,list,err); }
            else if rpc::nonnull(field) { serde::unexpected(field,"unit",err); }
            else { return field.key,true; }
        } else { serde::unexpected(node,"map with a single key",err,true); }
    } else { serde::unexpected(node,"string or map",err); }
    return "",false;
}

fn setting_error(name: const u8[:], node: json::WireNode?, err: u8[>..]&) {
    guard node else { return; }
    if err.len > 0 || untagged(name,err) { return; }
    if name == "buffer-picker" && (rpc::object(node) || rpc::array(node)) {
        err.append("missing field \x60start-position\x60");
        return;
    }
    if name == "jump-label-alphabet" {
        err.append("jump-label-alphabet must contain unique characters");
        return;
    }
    let ty = field_type(name);
    let list = variants(name);
    if list.len > 0 {
        let text,is_text = json::as_string(node);
        if is_text { unknown("variant",text,list,err); }
        else { serde::unexpected(node,if ty == "DiagnosticFilter" { "a string" } else { "string or map" },err); }
        return;
    }
    let integer = match node.val { Int => true, UInt => true, _ => false, };
    if ty == "usize" || ty == "isize" || ty == "u64" || ty == "u16" || ty == "u8" {
        serde::unexpected(node,ty,err,integer);
    } else if ty == "Duration" { serde::unexpected(node,"u64",err,integer); }
    else if ty == "NonZeroU8" { serde::unexpected(node,"a nonzero u8",err,integer); }
    else if ty == "String" { serde::unexpected(node,"a string",err); }
    else if ty == "bool" { serde::unexpected(node,"a boolean",err); }
    else if ty == "char" {
        let _,is_text = json::as_string(node);
        serde::unexpected(node,"a character",err,is_text);
    } else if starts_with(ty,"Vec<") && !rpc::array(node) {
        serde::unexpected(node,"a sequence",err);
    } else if group_index(name) >= 0 {
        var label: u8[>..] = [];
        format(label,"struct ",ty);
        serde::unexpected(node,label,err);
    }
}
