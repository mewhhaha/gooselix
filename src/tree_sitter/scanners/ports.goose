// Which external scanners have a port in Goose next to this file. The
// compiler recognizes them by their source. A grammar with another version of
// one of them has to do without the port until someone updates it.
namespace ports;
import std;

// Values of Language.scan_port. Without a port, a scanner runs on the machine
// in vm.goose.
const MACHINE = 0;
const HTML = 1;
const YAML = 2;
const MARKDOWN = 3;
const MARKDOWN_INLINE = 4;
const COUNT = 5;

// The digests that cc::compile makes of the sources.
let SOURCES: u64[COUNT] = [0, 6802887028178450178, 6616609163864864817, 1977749366072078885, 12592192077315900796];
// How many tokens each scanner knows, which is how many flags it reads.
let TOKENS: i64[COUNT] = [0, 9, 105, 47, 15];

fn is_valid(port: i64, token_count: i64) -> bool {
    port == MACHINE || (port > 0 && port < COUNT && token_count == TOKENS[port])
}

fn port_of(digest: u64, token_count: i64) -> i64 {
    let port = position(SOURCES[..], digest);
    if port > 0 && is_valid(port, token_count) { port } else { MACHINE }
}
