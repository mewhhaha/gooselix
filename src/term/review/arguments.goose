// helix-term/src/review.rs. Parse command options before opening a file or
// taking any lock. A value such as "--help" is valid message text.
namespace review;

import os;
import std;
import json;
import stdx.path;
import view.encoding;
import term.review.options;

let MAX_SIDECAR_BYTES = 8 * 1024 * 1024;
let MAX_SOURCE_BYTES = 64 * 1024 * 1024;

struct Field { a: i64 = -1, b: i64 = -1 }
struct Option { name: Field, value: Field }

root struct Arguments {
    command: u8[>..] = [], source: u8[>..] = [],
    options: Option[>..] = [], data: u8[>..] = [],
    help: bool = false,
}

fn store(bytes: u8[>..]&, value: const u8[:]) -> Field {
    let a = bytes.len;
    bytes.append(value);
    Field { a, bytes.len }
}

fn field(bytes: const u8[:], value: Field) -> const u8[:] {
    if value.a < 0 { return ""; }
    bytes[value.a..value.b]
}

fn fail(err: u8[>..]&, message: const u8[:]) -> bool {
    if err.len == 0 { err.append(message); }
    false
}

fn is_help(arg: const u8[:]) -> bool { arg == "--help" || arg == "-h" }

fn is_subcommand(arg: const u8[:]) -> bool {
    arg == "help" || is_help(arg) || command_options(arg).len > 0
}

fn get_field(args: const Arguments&, name: const u8[:]) -> Field {
    for pair in args.options {
        if field(args.data, pair.name) == name { return pair.value; }
    }
    Field {}
}

fn option(args: const Arguments&, name: const u8[:], fallback: const u8[:] = "") -> const u8[:] {
    let item = get_field(args, name);
    if item.a < 0 { return fallback; }
    field(args.data, item)
}

fn has(args: const Arguments&, name: const u8[:]) -> bool { get_field(args, name).a >= 0 }

fn parse(argv: u8[:][:], args: Arguments&, err: u8[>..]&) -> bool {
    if argv.len == 0 || argv[0] == "help" || is_help(argv[0]) { args.help = true; return true; }
    let command = argv[0];
    let allowed = command_options(command);
    if allowed.len == 0 {
        format(err, "Unknown review command '", command, "'; use gx review --help");
        return false;
    }
    args.command.append(command);
    let directory = command == "status" || command == "clean";
    let implicit = directory && (argv.len < 2 || starts_with(argv[1], "--"));
    if !implicit && argv.len < 2 { return fail(err, "Specify the source file"); }
    let path = if implicit { "." } else { argv[1] };
    if is_help(path) { args.help = true; return true; }
    if starts_with(path, "--") { return fail(err, "Specify FILE before review options"); }
    let ok = path::canonicalize(path, args.source);
    if directory {
        if !ok || !is_dir(args.source) { return fail(err, "Review root must be an existing directory"); }
    } else if !ok || is_dir(args.source) || !is_dir(path::parent(args.source)) {
        return fail(err, "Review source must be a file with an existing parent directory");
    }
    var i = if implicit { 1 } else { 2 };
    while i < argv.len {
        let arg = argv[i];
        i++;
        if is_help(arg) { args.help = true; return true; }
        if !starts_with(arg, "--") { return fail(err, "Expected a --review-option"); }
        let name = arg[2..];
        var known = false;
        for key in split(allowed, ' ') { if name == key { known = true; break; } }
        if !known { format(err, "Unknown option ", arg, " for review ", command); return false; }
        let flag = name == "all" || name == "resolved" || name == "dry-run";
        if !flag && i == argv.len { format(err, "Missing value for ", arg); return false; }
        if has(args, name) { format(err, "Duplicate option ", arg); return false; }
        let key = store(args.data, name);
        let value = store(args.data, if flag { "" } else { argv[i] });
        args.options.push(Option { key, value });
        if !flag { i++; }
    }
    true
}

fn identifier(args: const Arguments&, key: const u8[:], err: u8[>..]&, fallback: i64 = -1) -> u64 {
    if !has(args, key) {
        if fallback >= 0 { return fallback as u64; }
        format(err, "Missing --", key);
        return 0;
    }
    let text = option(args, key);
    let digits = if starts_with(text, "+") { text[1..] } else { text };
    var invalid = digits.len == 0;
    var too_large = false;
    var value: u64 = 0;
    for digit in digits {
        if digit < '0' || digit > '9' { invalid = true; break; }
        if value > 1844674407370955161 || (value == 1844674407370955161 && digit > '5') {
            too_large = true;
            break;
        }
        value = value * 10 + (digit - '0') as u64;
    }
    if invalid || too_large {
        if fallback < 0 { format(err, "Invalid --", key, ": "); }
        if text.len == 0 { err.append("cannot parse integer from empty string"); }
        else if too_large { err.append("number too large to fit in target type"); }
        else { err.append("invalid digit found in string"); }
        return 0;
    }
    value
}

// File positions beyond our address space are rejected by line_range.
fn number(args: const Arguments&, key: const u8[:], err: u8[>..]&, fallback: i64 = -1) -> i64 {
    let value = identifier(args, key, err, fallback);
    if err.len > 0 { return -1; }
    if value > 9223372036854775807 { return 9223372036854775807; }
    value as i64
}

fn read_limited(file: const u8[:], stdin: bool, missing: bool, limit: i64, data: u8[>..]&, err: u8[>..]&) -> bool {
    let fd = if stdin { 0 } else { unix::hx_open(file, 0, 0) };
    if fd < 0 {
        if fd == -2 && missing { return true; }
        if fd == -2 { return fail(err, "No such file or directory (os error 2)"); }
        if fd == -13 { return fail(err, "Permission denied (os error 13)"); }
        format(err, "Cannot read ", file, " (os error ", -fd, ")");
        return false;
    }
    var chunk: u8[65536] = [0; 65536];
    var ok = true;
    while data.len <= limit {
        let n = unix::hx_read(chunk[..min(chunk.len, limit - data.len + 1)], fd);
        if n == 0 { break; }
        if n == -4 { continue; }
        if n < 0 { format(err, "Cannot read ", file); ok = false; break; }
        data.append(chunk[..n]);
    }
    if !stdin { let _ = unix::hx_close(fd); }
    ok
}

fn author(args: const Arguments&, out: u8[>..]&) {
    if has(args, "author") { out.append(option(args, "author")); return; }
    for key in ["HELIX_REVIEW_AUTHOR", "USER", "USERNAME"] {
        if env(key, out) { return; }
    }
    out.append("user");
}

fn body(args: const Arguments&, text: u8[>..]&, err: u8[>..]&) -> bool {
    if has(args, "body") == has(args, "body-file") {
        return fail(err, "Specify exactly one of --body or --body-file");
    }
    if has(args, "body") { text.append(option(args, "body")); return true; }
    let name = option(args, "body-file");
    if !read_limited(name, name == "-", false, MAX_SIDECAR_BYTES, text, err) { return false; }
    if text.len > MAX_SIDECAR_BYTES { return fail(err, "Review message is too large"); }
    if !encoding::valid_utf8(text) { return fail(err, "stream did not contain valid UTF-8"); }
    true
}

fn source_text(file: const u8[:], text: u8[>..]&, name: u8[>..]&, err: u8[>..]&) -> bool {
    if path::metadata(file).size > MAX_SOURCE_BYTES { return fail(err, "Review source is too large"); }
    var data: u8[>..] = [];
    if !read_limited(file, false, true, MAX_SOURCE_BYTES, data, err) { return false; }
    if data.len > MAX_SOURCE_BYTES { return fail(err, "Review source is too large"); }
    var bom = false;
    if !encoding::decode(data, "", text, name, bom) { return fail(err, "Cannot decode review source"); }
    if find(text, "\x00") >= 0 { return fail(err, "Review source is binary"); }
    true
}
