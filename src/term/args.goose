// helix-term/src/args.rs
namespace cli;
import os;
import stdx.path;
import core.position;

struct File { path: u8[..4096] = "", pos: hx::Position = hx::Position {} }
root struct Args {
    help: bool = false,
    version: bool = false,
    health: bool = false,
    category: u8[>..] = [],
    tutor: bool = false,
    grammar: u8[>..] = [],
    strict: bool = false,
    split: i64 = 0,
    verbose: i64 = 0,
    config_file: u8[>..] = [],
    log_file: u8[>..] = [],
    working_dir: u8[>..] = [],
    files: File[>..] = [],
    headless: bool = false,
    keys: u8[>..] = [],
    json: bool = false,
    stdin: bool = false,
    error: u8[>..] = [],
}

fn parse_file(spec: const u8[:]) -> const u8[:], hx::Position {
    if !path::metadata(spec).exists {
        var end = spec.len;
        while end > 0 && spec[end-1] == ':' { end -= 1; }
        let last = path::last_separator(spec[..end],':');
        if last > 0 {
            let number,ok = parse_int(spec[last+1..end]);
            if ok && number >= 0 {
                let first = path::last_separator(spec[..last],':');
                if first > 0 {
                    let row,valid = parse_int(spec[first+1..last]);
                    if valid && row >= 0 { return spec[..first],hx::Position { row:max(0,row-1),col:max(0,number-1) }; }
                }
                return spec[..last],hx::Position { row:max(0,number-1), .. };
            }
        }
    }
    return spec,hx::Position {};
}

fn parse(a: Args&, argv: u8[:][:]) -> bool {
    var positional = false;
    var row = 0;
    var i = 1;
    while i < argv.len {
        let item = argv[i];
        i += 1;
        if !positional {
            if item == "--" { positional = true; continue; }
            if item == "--help" { a.help = true; continue; }
            if item == "--version" { a.version = true; continue; }
            if item == "--strict" { a.strict = true; continue; }
            if item == "--tutor" { a.tutor = true; continue; }
            if item == "--headless" { a.headless = true; continue; }
            if item == "--json" { a.json = true; a.headless = true; continue; }
            if item == "--health" {
                a.health = true;
                if i < argv.len && !starts_with(argv[i],"-") { a.category.append(argv[i]); i += 1; }
                continue;
            }
            if item == "--vsplit" || item == "--hsplit" {
                if a.split != 0 { a.error.append("can only set a split once of a specific type"); return false; }
                a.split = if item == "--vsplit" { 1 } else { 2 };
                continue;
            }
            if item == "-g" || item == "--grammar" || item == "-w" || item == "--working-dir" ||
               item == "-c" || item == "--config" || item == "--log" || item == "--keys" {
                if i == argv.len { format(a.error,item," requires an argument"); return false; }
                let value = argv[i];
                i += 1;
                if item == "--keys" { a.headless = true; a.keys.append(value); }
                else if item == "-g" || item == "--grammar" {
                    if value != "fetch" && value != "build" {
                        a.error.append("--grammar must be followed by either 'fetch' or 'build'");
                        return false;
                    }
                    a.grammar.append(value);
                } else if item == "-w" || item == "--working-dir" {
                    if !path::directory(value) || !path::canonicalize(value,a.working_dir) {
                        a.error.append("--working-dir specified does not exist or is not a directory");
                        return false;
                    }
                } else if item == "--log" { let _ = path::canonicalize(value,a.log_file); }
                else { let _ = path::canonicalize(value,a.config_file); }
                continue;
            }
            if starts_with(item,"--") { format(a.error,"unexpected double dash argument: ",item); return false; }
            if item == "-" { a.stdin = true; continue; }
            if starts_with(item,"-") {
                for c in item[1..] {
                    if c == 'h' { a.help = true; }
                    else if c == 'V' { a.version = true; }
                    else if c == 'v' { a.verbose += 1; }
                    else { format(a.error,"unexpected short arg ",item); return false; }
                }
                continue;
            }
            if item == "+" { row = 0x7fffffff; continue; }
            if starts_with(item,"+") {
                let number,ok = parse_int(item[1..]);
                if ok && number >= 0 { row = max(0,number-1); continue; }
            }
        }
        let name,pos = parse_file(item);
        var full: u8[>..] = [];
        if !path::canonicalize(name,full) { format(a.error,"invalid file path: ",name); return false; }
        let file .= a.files.push(File { pos:pos, .. });
        file.path.append(full);
    }
    if a.files.len > 0 && row != 0 { a.files[0].pos.row = row; }
    return true;
}
