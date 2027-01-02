// Compare byte records with the copy of encoding_rs used by Helix.
// Records are length-prefixed. The output byte 255 denotes an error.
import os;
import view.encoding;

fn main() {
    var data: u8[>..] = [];
    read_stdin(data);
    let replace = data[0] == 1;
    let document = data[0] == 2;
    let first = 1+find(data[1..], "\0");
    assert(first > 0);
    let name = data[1..first];
    var p = first+1;
    var answer: u8[>..] = [];
    var result: u8[>..] = [];
    while p < data.len {
        let n: i64 = data[p];
        let encode = n >= 128;
        p += 1;
        let end = p+(n&127);
        result.clear();
        let item = data[p..end];
        let ok = if document { encoding::encode(item, name, false, result, true) }
                 else if encode { encoding::convert(item, "utf-8", name, result) }
                 else { encoding::decode_text(item, name, result, replace) };
        if !ok { answer.push(255); }
        else {
            assert(result.len < 255);
            answer.push(result.len as u8);
            answer.append(result);
        }
        p = end;
    }
    write_stdout(answer);
}
