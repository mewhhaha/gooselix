// helix-term/src/args.rs
namespace cli;
import os;
import dictionary;
import core.chars;
import stdx.path;
import core.position;

// Keep paths in first-argument order and attach every requested
// selection before the file's view is created. A later split can then
// keep its own, independent selection if it switches to this document.
struct File { path: u8[..4096] = "", first: i64, last: i64, next: i64 = -1 }
struct Placement { pos: hx::Position, next: i64 = -1 }
root struct Args {
    help: bool = false,
    version: bool = false,
    health: bool = false,
    category: u8[>..] = [],
    tutor: bool = false,
    grammar: u8[>..] = [],
    strict: bool = false,
    split: tui::Split = tui::Split.Replace,
    verbose: i64 = 0,
    config_given: bool = false, log_given: bool = false,
    config_file: u8[>..] = [],
    log_file: u8[>..] = [],
    working_dir: u8[>..] = [],
    files: File[>..] = [],
    headless: bool = false,
    keys: u8[>..] = [],
    json: bool = false,
    positions: Placement[>..] = [],
    error: u8[>..] = [],
}

// The reference accepts usize, including an optional leading plus sign.
// Coordinates beyond the largest representable buffer land on the last
// line or column. A value that overflows usize remains part of the name.
fn coordinate(value: const u8[:]) -> i64, bool {
    let n,ok = parse_uint(value);
    if !ok { return 0,false; }
    if n > 0x7fffffffffffffff { return 0x7fffffffffffffff,true; }
    return max(0,(n as i64)-1),true;
}

fn parse_file(spec: const u8[:]) -> const u8[:], hx::Position {
    if !path::metadata(spec).exists {
        var end = spec.len;
        while end > 0 && spec[end-1] == ':' { end -= 1; }
        let last = path::last_separator(spec[..end],':');
        if last >= 0 {
            let number,ok = coordinate(spec[last+1..end]);
            if ok {
                let first = path::last_separator(spec[..last],':');
                if first >= 0 {
                    let row,valid = coordinate(spec[first+1..last]);
                    if valid { return spec[..first],hx::Position { row:row,col:number }; }
                }
                return spec[..last],hx::Position { row:number, .. };
            }
        }
    }
    return spec,hx::Position {};
}

fn add_file(a: Args&, paths: dictionary<u64,i64>&, name: const u8[:], pos: hx::Position) {
    var id = paths.get_or_insert(name.hash(),a.files.len);
    while id < a.files.len {
        let f .= a.files[id];
        if f.path == name {
            a.positions[f.last].next = a.positions.len;
            f.last = a.positions.len;
            a.positions.push(Placement { pos:pos, .. });
            return;
        }
        if f.next < 0 { f.next = a.files.len; }
        id = f.next;
    }
    let file .= a.files.push(File { first:a.positions.len, last:a.positions.len, .. });
    file.path.append(name);
    a.positions.push(Placement { pos:pos, .. });
}

fn missing_argument(item: const u8[:]) -> const u8[:] {
    if item == "-g" || item == "--grammar" { return "--grammar must be followed by either 'fetch' or 'build'"; }
    if item == "-c" || item == "--config" { return "--config must specify a path to read"; }
    if item == "-w" || item == "--working-dir" { return "--working-dir must specify an initial working directory"; }
    if item == "--log" { return "--log must specify a path to write"; }
    return "--keys requires an argument";
}

fn parse(a: Args&, argv: u8[:][:]) -> bool {
    var paths = dictionary<u64,i64> {};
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
                a.category.clear();
                if i < argv.len && !starts_with(argv[i],"-") { a.category.append(argv[i]); i += 1; }
                continue;
            }
            if item == "--vsplit" || item == "--hsplit" {
                if a.split != tui::Split.Replace { a.error.append("can only set a split once of a specific type"); return false; }
                a.split = if item == "--vsplit" { tui::Split.Vertical } else { tui::Split.Horizontal };
                continue;
            }
            if item == "-g" || item == "--grammar" || item == "-w" || item == "--working-dir" ||
               item == "-c" || item == "--config" || item == "--log" || item == "--keys" {
                if i == argv.len { a.error.append(missing_argument(item)); return false; }
                let value = argv[i];
                i += 1;
                if item == "--keys" { a.headless = true; a.keys.append(value); }
                else if item == "-g" || item == "--grammar" {
                    if value != "fetch" && value != "build" {
                        a.error.append("--grammar must be followed by either 'fetch' or 'build'");
                        return false;
                    }
                    if a.grammar != "fetch" { a.grammar.clear(); a.grammar.append(value); }
                } else if item == "-w" || item == "--working-dir" {
                    a.working_dir.clear();
                    if !path::directory(value) || !path::canonicalize(value,a.working_dir) {
                        a.error.append("--working-dir specified does not exist or is not a directory");
                        return false;
                    }
                } else if item == "--log" {
                    a.log_given = true;
                    a.log_file.clear();
                    a.log_file.append(value);
                } else {
                    // The initial working directory is applied before
                    // Config::load_default opens a relative path.
                    a.config_given = true;
                    a.config_file.clear();
                    a.config_file.append(value);
                }
                continue;
            }
            if starts_with(item,"--") { format(a.error,"unexpected double dash argument: ",item); return false; }
            if starts_with(item,"-") {
                for c,k in item[1..] {
                    if c == 'h' { a.help = true; }
                    else if c == 'V' { a.version = true; }
                    else if c == 'v' { a.verbose += 1; }
                    else { format(a.error,"unexpected short arg ",item[1+k..hx::next_char(item,1+k)]); return false; }
                }
                continue;
            }
            if item == "+" { row = 0x7fffffffffffffff; continue; }
            if starts_with(item,"+") {
                let number,ok = coordinate(item[1..]);
                if ok { row = number; continue; }
            }
        }
        let name,pos = parse_file(item);
        var full: u8[>..] = [];
        if !path::canonicalize(if name.len > 0 { name } else { "." },full) { format(a.error,"invalid file path: ",name); return false; }
        add_file(a,paths,full,pos);
    }
    if a.positions.len > 0 && row != 0 { a.positions[0].pos.row = row; }
    return true;
}
