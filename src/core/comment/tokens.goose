// The same compact list representation is used by generated language
// definitions and overlays. Every token (including "") ends in a byte
// that cannot occur in UTF-8. Both LF and NUL are valid TOML string data.
namespace comments;

let END: u8 = 255;
let DEFAULT_BLOCKS = "/*\xff*/\xff";

fn add(data: u8[>..]&, value: const u8[:]) {
    data.append(value);
    data.push(END);
}

fn next(data: const u8[:], at: i64&) -> const u8[:] {
    let start = at;
    while at < data.len && data[at] != END { at += 1; }
    let end = at;
    if at < data.len { at += 1; }
    return data[start..end];
}

// Return -1 for no match. A match of length zero still takes precedence
// over falling back to the primary token when toggling line comments.
fn leader(line: const u8[:], data: const u8[:]) -> i64 {
    var longest = -1;
    var at = 0;
    while at < data.len {
        let token = next(data,at);
        if token.len > longest && starts_with(line,token) { longest = token.len; }
    }
    return longest;
}
