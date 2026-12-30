import std;
import view.encoding;
import view.encoding_labels;
import view.transcode;

fn main() {
    var key: u8[>..] = [];
    var text: u8[>..] = [];
    var bytes: u8[>..] = [];
    var name: u8[>..] = [];
    var seen: bool[28] = [false;28];
    for label in encoding::LABELS {
        key.clear();
        format(key," \r\t",label.name,"\n");
        to_upper(key);
        assert(encoding::for_label(key) == label.canonical);
        let id = encoding::single_byte_index(label.canonical);
        if id < 0 || seen[id] { continue; }
        seen[id] = true;
        for i in 256 {
            let input: u8[1] = [i as u8];
            text.clear();
            bytes.clear();
            let valid = encoding::convert(input,label.canonical,"utf-8",text);
            if i >= 128 && encoding::INDEXES[id][i-128] == 0 { assert(!valid); continue; }
            assert(valid && encoding::valid_utf8(text));
            assert(encoding::encode(text,label.canonical,false,bytes));
            assert(bytes == input);
        }
        bytes.clear();
        assert(!encoding::encode("😃",label.canonical,false,bytes));
    }
    for tested in seen { assert(tested); }
    for invalid in ["","utf-7","utf-32","us ascii","utf-8//IGNORE","utf-8\0","\x0butf-8"," utf-8"] {
        assert(encoding::for_label(invalid).len == 0);
    }
    for codec in ["UTF-8","UTF-16LE","UTF-16BE","UTF-32LE","UTF-32BE"] {
        for sample in ["","A\r\n","🧑‍💻\n🌏é","山\0я","𝄞\xf4\x8f\xbf\xbf"] {
            text.clear();
            bytes.clear();
            name.clear();
            var bom = false;
            assert(encoding::encode(sample,codec,true,bytes));
            assert(encoding::decode(bytes,"",text,name,bom));
            assert(bom && text == sample);
        }
    }
    for data in ["\xff\xfe\x11","\xfe\xff\xdc\x00","\xff\xfe\x00\xd8",
                 "\xfe\xff\xd8\x00\x00A","\xff\xfe\0\0\0\xd8\0\0","\0\0\xfe\xff\0\x11\0\0"] {
        text.clear();
        name.clear();
        var bom = false;
        assert(encoding::decode(data,"",text,name,bom));
        assert(starts_with(text,"�") && bom);
    }
    print("228 encoding labels, single-byte mappings and UTF round trips passed");
}
