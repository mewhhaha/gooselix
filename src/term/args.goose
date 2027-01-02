// helix-term/src/args.rs
namespace cli;
import os;
import dictionary;
import core.chars;
import stdx.named;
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
    let n, ok = parse_uint(value);
    if !ok { return 0, false; }
    if n > 0x7fffffffffffffff { return 0x7fffffffffffffff, true; }
    return max(0, (n as i64)-1), true;
}

fn parse_file(spec: const u8[:]) -> const u8[:], hx::Position {
    if !path::metadata(spec).exists {
        var end = spec.len;
        while end > 0 && spec[end-1] == ':' { end -= 1; }
        let last = path::last_separator(spec[..end], ':');
        if last >= 0 {
            let number, ok = coordinate(spec[last+1..end]);
            if ok {
                let first = path::last_separator(spec[..last], ':');
                if first >= 0 {
                    let row, valid = coordinate(spec[first+1..last]);
                    if valid { return spec[..first], hx::Position { row: row, col: number }; }
                }
                return spec[..last], hx::Position { row: number, .. };
            }
        }
    }
    return spec, hx::Position {};
}

fn add_file(a: Args&, paths: dictionary<u64, i64>&, name: const u8[:], pos: hx::Position) {
    var id = paths.get_or_insert(name.hash(), a.files.len);
    while id < a.files.len {
        let f .= a.files[id];
        if f.path == name {
            a.positions[f.last].next = a.positions.len;
            f.last = a.positions.len;
            a.positions.push(Placement { pos: pos, .. });
            return;
        }
        if f.next < 0 { f.next = a.files.len; }
        id = f.next;
    }
    let file .= a.files.push(File { first: a.positions.len, last: a.positions.len, .. });
    file.path.append(name);
    a.positions.push(Placement { pos: pos, .. });
}

enum Flag {
    EndOfFlags, Help, Version, Strict, Tutor, Headless, Json, Health,
    Split { split: tui::Split }, Grammar, Config, WorkingDir, Log, Keys,
}

let FLAGS: Named<Flag>[18] = [
    Named { "--", Flag.EndOfFlags },
    Named { "--help", Flag.Help },
    Named { "--version", Flag.Version },
    Named { "--strict", Flag.Strict },
    Named { "--tutor", Flag.Tutor },
    Named { "--headless", Flag.Headless },
    Named { "--json", Flag.Json },
    Named { "--health", Flag.Health },
    Named { "--vsplit", Flag.Split { tui::Split.Vertical } },
    Named { "--hsplit", Flag.Split { tui::Split.Horizontal } },
    Named { "-g", Flag.Grammar },
    Named { "--grammar", Flag.Grammar },
    Named { "-c", Flag.Config },
    Named { "--config", Flag.Config },
    Named { "-w", Flag.WorkingDir },
    Named { "--working-dir", Flag.WorkingDir },
    Named { "--log", Flag.Log },
    Named { "--keys", Flag.Keys },
];

const GRAMMAR_USAGE = "--grammar must be followed by either 'fetch' or 'build'";

// The value of a flag, the argument behind it.
fn flag_value(a: Args&, argv: u8[:][:], i: i64&, missing: const u8[:]) -> const u8[:], bool {
    if i == argv.len { a.error.append(missing); return "", false; }
    i += 1;
    return argv[i-1], true;
}

// Reads the flag in front of argument `i` and the value behind it, if any.
fn read_flag(a: Args&, flag: Flag, argv: u8[:][:], i: i64&) -> bool {
    match flag {
        EndOfFlags => {},
        Help => { a.help = true; },
        Version => { a.version = true; },
        Strict => { a.strict = true; },
        Tutor => { a.tutor = true; },
        Headless => { a.headless = true; },
        Json => { a.json = true; a.headless = true; },
        Health => {
            a.health = true;
            a.category.clear();
            if i < argv.len && !starts_with(argv[i], "-") { a.category.append(argv[i]); i += 1; }
        },
        Split s => {
            if a.split != tui::Split.Replace {
                a.error.append("can only set a split once of a specific type");
                return false;
            }
            a.split = s.split;
        },
        Grammar => {
            let value, given = flag_value(a, argv, i, GRAMMAR_USAGE);
            if !given { return false; }
            if value != "fetch" && value != "build" { a.error.append(GRAMMAR_USAGE); return false; }
            if a.grammar != "fetch" { a.grammar.clear(); a.grammar.append(value); }
        },
        // The initial working directory is applied before the config is
        // opened with a relative path.
        Config => {
            let value, given = flag_value(a, argv, i, "--config must specify a path to read");
            if !given { return false; }
            a.config_given = true;
            a.config_file.clear();
            a.config_file.append(value);
        },
        WorkingDir => {
            let value, given = flag_value(a, argv, i, "--working-dir must specify an initial working directory");
            if !given { return false; }
            a.working_dir.clear();
            if !path::directory(value) || !path::canonicalize(value, a.working_dir) {
                a.error.append("--working-dir specified does not exist or is not a directory");
                return false;
            }
        },
        Log => {
            let value, given = flag_value(a, argv, i, "--log must specify a path to write");
            if !given { return false; }
            a.log_given = true;
            a.log_file.clear();
            a.log_file.append(value);
        },
        Keys => {
            let value, given = flag_value(a, argv, i, "--keys requires an argument");
            if !given { return false; }
            a.headless = true;
            a.keys.append(value);
        },
    }
    true
}

fn read_short_flags(a: Args&, item: const u8[:]) -> bool {
    for c, k in item {
        match c {
            'h' => { a.help = true; },
            'V' => { a.version = true; },
            'v' => { a.verbose += 1; },
            _ => {
                format(a.error, "unexpected short arg ", item[k..hx::next_char(item, k)]);
                return false;
            },
        }
    }
    true
}

fn parse(a: Args&, argv: u8[:][:]) -> bool {
    var paths = dictionary<u64, i64> {};
    var flags = true;
    var row = 0;
    var i = 1;
    while i < argv.len {
        let item = argv[i];
        i += 1;
        if flags {
            let flag, known = FLAGS.named(item);
            if known {
                if !read_flag(a, flag, argv, i) { return false; }
                if flag == Flag.EndOfFlags { flags = false; }
                continue;
            }
            if starts_with(item, "--") { format(a.error, "unexpected double dash argument: ", item); return false; }
            if starts_with(item, "-") {
                if !read_short_flags(a, item[1..]) { return false; }
                continue;
            }
            if item == "+" { row = 0x7fffffffffffffff; continue; }
            if starts_with(item, "+") {
                let number, ok = coordinate(item[1..]);
                if ok { row = number; continue; }
            }
        }
        let name, pos = parse_file(item);
        var full: u8[>..] = [];
        if !path::canonicalize(if name.len > 0 { name } else { "." }, full) {
            format(a.error, "invalid file path: ", name);
            return false;
        }
        add_file(a, paths, full, pos);
    }
    if a.positions.len > 0 && row != 0 { a.positions[0].pos.row = row; }
    true
}
