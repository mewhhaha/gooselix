// tests/detect_encoding.py supplies one colon-prefixed hex record per line.
import os;
import view.detect_encoding;

fn main() {
    var input: u8[>..] = [];
    var bytes: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        bytes.clear();
        for i in ((line.len-1)/2) {
            let high = ascii::hex_value(line[i*2+1]);
            let low = ascii::hex_value(line[i*2+2]);
            bytes.push((16*high+low) as u8);
        }
        out.append(encoding::detect(bytes));
        out.push('\n');
    }
    write_stdout(out);
}
