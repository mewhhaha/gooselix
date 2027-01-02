// The same compact list representation is used by generated language
// definitions and overlays. Every token (including "") ends in a byte
// that cannot occur in UTF-8. Both LF and NUL are valid TOML string data.
namespace token_list;

let END: u8 = 255;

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

fn includes(data: const u8[:], value: const u8[:]) -> bool {
    var at = 0;
    while at < data.len {
        if next(data, at) == value { return true; }
    }
    false
}
