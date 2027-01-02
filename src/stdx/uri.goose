// helix-stdx/src/uri.rs. Preserve a URI's original spelling. Decode
// percent escapes only when a local file path is required.
namespace uri;
import std;

fn scheme(input: const u8[:]) -> const u8[:] {
    if input.len < 2 || !ascii::is_alpha(input[0]) { return ""; }
    for i in 1..input.len {
        let c = input[i];
        if c == ':' { return input[..i]; }
        if !ascii::is_alpha(c) && !ascii::is_digit(c) && !contains("+-.", c) { return ""; }
    }
    return "";
}

fn path_part(input: const u8[:]) -> const u8[:] {
    let colon = find(input, ":");
    var start = colon+1;
    if starts_with(input[start..], "//") {
        start += 2;
        while start < input.len && input[start] != '/' { start += 1; }
    }
    var end = start;
    while end < input.len && input[end] != '?' && input[end] != '#' { end += 1; }
    return input[start..end];
}

fn from_file_path(path: const u8[:], out: u8[>..]&, directory: bool = false) -> bool {
    if path.len == 0 || path[0] != '/' || contains(path, 0) { return false; }
    out.append("file://");
    let digits = "0123456789ABCDEF";
    for c in path {
        if ascii::is_alpha(c) || ascii::is_digit(c) || contains("-._~!$&'()*+,;=:@/", c) {
            out.push(c);
        } else {
            out.push('%');
            out.push(digits[c >> 4]);
            out.push(digits[c & 15]);
        }
    }
    if directory && path[path.len-1] != '/' { out.push('/'); }
    return true;
}

fn hex(c: u8) -> i64 {
    if ascii::is_digit(c) { return c-'0'; }
    if c >= 'A' && c <= 'F' { return c-'A'+10; }
    if c >= 'a' && c <= 'f' { return c-'a'+10; }
    return -1;
}

fn to_file_path(input: const u8[:], out: u8[>..]&) -> bool {
    if !starts_with(input, "file://") { return false; }
    var i = 7;
    while i < input.len && input[i] != '/' && input[i] != '#' && input[i] != '?' { i += 1; }
    if i == input.len || input[i] != '/' { return false; }
    if i != 7 {
        if i != 16 { return false; }
        var host: u8[..9] = [];
        host.append(input[7..i]);
        to_lower(host);
        if host != "localhost" { return false; }
    }
    var decoded: u8[>..] = [];
    while i < input.len {
        let c = input[i];
        if c == '#' || c == '?' { break; }
        if c == 0 { return false; }
        if c == '%' && i+2 < input.len {
            let a = hex(input[i+1]);
            let b = hex(input[i+2]);
            // Linux paths cannot contain NUL. Keep malformed percent
            // escapes literally, as percent_decode does.
            if a == 0 && b == 0 { return false; }
            if a >= 0 && b >= 0 {
                decoded.push((a*16+b) as u8);
                i += 3;
                continue;
            }
        }
        decoded.push(c);
        i += 1;
    }
    out.append(decoded);
    return true;
}
