// Canonical key names used by mappings, recordings and dot-repeat.
import term.keymap;
import os;

fn main() {
    var data: u8[>..] = [];
    read_stdin(data);
    var key: u8[>..] = [];
    var err: u8[>..] = [];
    var out: u8[>..] = [];
    for line in split(data, '\n') {
        if line.len == 0 { continue; }
        var p = 0;
        out.clear();
        err.clear();
        while p < line.len {
            p = keys::parse_key(line, p, key, err, false);
            if p < 0 {
                out.clear();
                out.push('!');
                out.append(err);
                break;
            }
            keys::encode(key, out);
        }
        out.push('\n');
        write_stdout(out);
    }
}
