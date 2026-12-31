// The C library as scanners see it. headers.txt has the declarations of
// each header after a line with its name. Functions that need the scanner
// machine are natives. The others are C functions in the header itself and
// compile only where a scanner calls them.
namespace cc;
import std;

let HEADERS: const u8[:] = embed_file("headers.txt");

fn section(all: const u8[:], name: const u8[:]) -> const u8[:], bool {
    var rest = all;
    while rest.len > 0 {
        // Each section starts right after an @.
        let line = find(rest,"\n");
        let next = find(rest,"\n@");
        let body = if next < 0 { rest[line+1..] } else { rest[line+1..next+1] };
        if rest[1..line] == name { return body, true; }
        if next < 0 { break; }
        rest = rest[next+1..];
    }
    return all[..0], false;
}

fn system_header(name: const u8[:]) -> const u8[:], bool {
    let text, known = section(HEADERS,name);
    return text, known;
}
