// helix-term/src/commands/typed.rs::debug_remote parses a SocketAddr.
// IP addresses here are numeric. The debugger never needs resolver I/O.
namespace net;
import std;

fn unsigned(text: const u8[:], limit: i64) -> i64 {
    if text.len == 0 { return -1; }
    var value = 0;
    for digit in text {
        if digit < '0' || digit > '9' { return -1; }
        value = value*10+digit-'0';
        if value > limit { return -1; }
    }
    value
}

fn ipv4(text: const u8[:], bytes: u8[..16]&) -> bool {
    if bytes.len > 12 || text.len == 0 || ends_with(text, ".") { return false; }
    var count = 0;
    for part in split(text, '.') {
        if count >= 4 || part.len > 3 || (part.len > 1 && part[0] == '0') { return false; }
        let value = unsigned(part, 255);
        if value < 0 { return false; }
        bytes.push(value as u8);
        count++;
    }
    count == 4
}

fn groups(text: const u8[:], allow_v4: bool, bytes: u8[..16]&) -> bool {
    if text.len == 0 { return true; }
    if text[0] == ':' || ends_with(text, ":") { return false; }
    var dotted = false;
    for item in split(text, ':') {
        if bytes.len >= 16 || item.len == 0 || dotted { return false; }
        if allow_v4 && find(item, ".") >= 0 {
            if !ipv4(item, bytes) { return false; }
            dotted = true;
            continue;
        }
        if item.len > 4 { return false; }
        var value = 0;
        for ch in item {
            value *= 16;
            if ch >= '0' && ch <= '9' { value += ch-'0'; }
            else if ch >= 'a' && ch <= 'f' { value += ch-'a'+10; }
            else if ch >= 'A' && ch <= 'F' { value += ch-'A'+10; }
            else { return false; }
        }
        bytes.push((value >> 8) as u8);
        bytes.push((value & 255) as u8);
    }
    true
}

fn ipv6(text: const u8[:], bytes: u8[..16]&) -> bool {
    let at = find(text, "::");
    if at < 0 { return groups(text, true, bytes) && bytes.len == 16; }
    var suffix: u8[..16] = [];
    if !groups(text[..at], false, bytes) || !groups(text[at+2..], true, suffix) ||
       bytes.len + suffix.len >= 16 { return false; }
    while bytes.len + suffix.len < 16 { bytes.push(0); }
    bytes.append(suffix);
    true
}

// Return the numeric IPv6 scope ID, zero for an unscoped address, or
// -1 on malformed input. Bytes are in network order for sockaddr_in[6].
fn numeric_address(host: const u8[:], bytes: u8[..16]&) -> i64 {
    bytes.clear();
    if host.len < 4 || host[0] != '[' || host[host.len-1] != ']' {
        return if ipv4(host, bytes) { 0 } else { -1 };
    }
    let inside = host[1..host.len-1];
    let at = find(inside, "%");
    if at < 0 { return if ipv6(inside, bytes) { 0 } else { -1 }; }
    if !ipv6(inside[..at], bytes) { return -1; }
    unsigned(inside[at+1..], 4294967295)
}

// The process API also accepts the loopback alias. The typed debugger
// command uses numeric_address to match Rust's SocketAddr directly.
fn address(host: const u8[:], bytes: u8[..16]&) -> i64 {
    if host != "localhost" { return numeric_address(host, bytes); }
    bytes.clear();
    bytes.append([127, 0, 0, 1]);
    0
}
