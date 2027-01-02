// Runs the external scanners in tests/tree_sitter_scanner for
// tests/tree_sitter_scanner.py, which knows what a C compiler makes of them.
//
//   run FILE TESTS SCANS   print what each test writes as its state, then
//                          what each scan finds in the text
//   faults FILE TESTS      print whether each test stops the scanner
//   compile FILE           print the message for a scanner that has errors
//   grammar DIR            print the message for a grammar that has errors, or
//                          run its scanner
//   port FILE HEADERS LANG TOKENS STEPS
//                          compare the port of a scanner with its source, which
//                          runs on the machine, or print the digest of a
//                          source without one
//   damage DIR             load damaged forms of a compiled grammar and run
//                          a scanner whose code was changed
import std;
import os;
import stdx.path;
import tree_sitter.language;
import tree_sitter.lexer;
import tree_sitter.length;
import tree_sitter.opcodes;
import tree_sitter.vm;
import tree_sitter.external;
import tree_sitter.scanners.ports;
import tree_sitter.cc.compile;
import tree_sitter.cc.grammar;

const ENTRIES = "tree_sitter_features_external_scanner_create\0tree_sitter_features_external_scanner_destroy\0tree_sitter_features_external_scanner_scan\0tree_sitter_features_external_scanner_serialize\0tree_sitter_features_external_scanner_deserialize";
const TEXT = "  word42 and more\n\tif\nwhile é€ until";

fn text_arg(i: i64, out: u8[>..]&) { out.clear(); arg(i, out); }

fn number_arg(i: i64) -> i64 {
    var text: u8[>..] = [];
    text_arg(i, text);
    let value, ok = parse_int(text, 10);
    assert(ok);
    value
}

fn scanner_language(lang: language::Language&) -> bool {
    var file: u8[>..] = [];
    var headers: u8[>..] = [];
    text_arg(2, file);
    text_arg(3, headers);
    lang.external_token_count = 2;
    lang.external_states.append([0, 0, 1, 1]);
    var u = cc::Unit {};
    if cc::compile(u, file, headers, ENTRIES, lang) { return true; }
    print(u.error);
    false
}

// Starts a scanner whose state is the number of a test.
fn start(lang: const language::Language&, s: scanner::Scanner&, test: i64) {
    scanner::create(lang, s);
    scanner::deserialize(lang, s, [test as! u8]);
}

fn scan_from(lang: const language::Language&, s: scanner::Scanner&, at: i64) {
    let none: const u8[:] = "";
    let text: const u8[:] = TEXT;
    let source = sitter::Source { head: text, tail: none, .. };
    let ranges = [sitter::Range { start_byte: 0, end_byte: 0xffffffff, .. }];
    var l = sitter::Lexer { source: source, ranges: ranges[..], chunk: none, .. };
    var from = sitter::Length { bytes: at as u32, .. };
    for ch in text[..at] {
        from.column += 1;
        if ch == '\n' { from.row += 1; from.column = 0; }
    }
    sitter::lexer_reset(l, from);
    sitter::lexer_start(l);
    let found = scanner::scan(lang, s, l, 1);
    let end: i64 = if sitter::is_undefined(l.token_end) { -1 } else { l.token_end.bytes };
    print("scan ", at, ": ", found, " at ", l.position.bytes, " from ", l.token_start.bytes, " to ", end);
}

fn run() {
    var lang = language::Language {};
    if !scanner_language(lang) { return; }
    var out: u8[code::BUFFER_SIZE] = [0; code::BUFFER_SIZE];
    for test in number_arg(4) {
        var s = scanner::Scanner {};
        start(lang, s, test);
        let length = scanner::serialize(lang, s, out[..]);
        print("test ", test, if s.failed { " failed" } else { "" });
        write_stdout(out[..length]);
        scanner::destroy(lang, s);
    }
    for test in number_arg(5) {
        var s = scanner::Scanner {};
        start(lang, s, test);
        print("scanner ", test);
        for at in [0, 8, 19, 22, 33] { scan_from(lang, s, at); }
        scanner::destroy(lang, s);
    }
}

fn faults() {
    var lang = language::Language {};
    if !scanner_language(lang) { return; }
    var out: u8[code::BUFFER_SIZE] = [0; code::BUFFER_SIZE];
    for test in number_arg(4) {
        var s = scanner::Scanner {};
        start(lang, s, test);
        let _ = scanner::serialize(lang, s, out[..]);
        print("test ", test, if s.failed { " stopped" } else { " went on" });
    }
    var s = scanner::Scanner {};
    start(lang, s, 0);
    scan_from(lang, s, 0);
    print("scan", if s.failed { " stopped" } else { " went on" });
}

// ---- ports ---------------------------------------------------------------

const ROWS = 200;
const MOST_STATES = 300;
// Random texts consist of these and what the scanner looks for.
let COMMON: const u8[:][] = ["\n", "\n", "\n", "\r\n", "\r", " ", " ", "  ", "    ", "\t", "a", "Word9", "1", "-", ":", "'", "\"", ">", "é", "😀", "\xff", "\0"];
let HTML: const u8[:][] = [
    "<", "</", "/>", "/", "<!--", "--", "<div>", "</div>", "<p>", "</p>", "<li>", "<br>", "<tr>", "<td>", "<script>", "</script>", "<my-tag>", "</my-tag>",
    "td>", "tr>", "td>", "tr>", "p>", "div>", "li>", "dt>", "dd>", "script>", "STYLE>", "my-tag>", "colgroup>", "col>", "rt>", "rb>", "optgroup>", "html>", "body>", "br>", "table>"
];
let YAML: const u8[:][] = [
    ": ", "? ", "- ", "---", "...", "#", "[", "]", "{", "}", ", ", "!", "!<a>", "!!b", "%20", "%", "%YAML 1.2", "%TAG", "&", "*", "@", "|", "|2-", ">+", "\\", "\\x4f", "\\u12ab", "\\U0001F600", "\xef\xbb\xbf", "\xc2\x85", "''",
    "null", "true", "~", "0x1F", "-.inf", "1e+3", "0o7", "07"
];
let MARKDOWN: const u8[:][] = [
    "- ", "-", "---", "+", "+ ", "+++", "* ", "***", "_", "___", "`", "```", "~", "~~~", "~~", "$", "$$", "|", "|-|", "|:-:|", "\\", "\\|", "> ", "#", "## ", "#######", "=", "===",
    ".", ")", "1.", "123456789)", "<div>", "</p ", "<script>", "</pre>", "<!--", "<?", "<!A", "<![CDATA[", "<b a='c'>", "<x-y z=1 />", "<td/", "</b >", "<i _a : = \"b\">"
];

struct Trial {
    lang: const language::Language&,
    machine: scanner::Scanner&,
    text: const u8[:],
    at: i64,
    row: i64,
    state: const u8[:],
    end: i64,                   // of the token
}

// What one scan does: the lexer after it and, if it found a token, the state.
fn outcome(t: Trial&, on_machine: bool, out: u8[>..]&, saved: u8[>..]&) -> bool {
    let none: const u8[:] = "";
    let source = sitter::Source { head: t.text, tail: none, .. };
    let ranges = [sitter::Range { start_byte: 0, end_byte: 0xffffffff, .. }];
    var l = sitter::Lexer { source: source, ranges: ranges[..], chunk: none, .. };
    let from = sitter::Length { bytes: t.at as u32, .. };
    sitter::lexer_reset(l, from);
    sitter::lexer_start(l);
    saved.clear();
    saved.resize(code::BUFFER_SIZE, 0);
    if on_machine { scanner::deserialize(t.lang, t.machine, t.state); } else { external::deserialize(t.lang.scan_port, t.state); }
    let count = t.lang.external_token_count;
    let found = if on_machine { scanner::scan(t.lang, t.machine, l, t.row) } else { external::scan(t.lang.scan_port, l, t.lang.external_states[t.row*count..][..count]) };
    out.clear();
    for number in [l.position.bytes as i64, l.token_start.bytes, if found { l.token_end.bytes } else { 0 }, if found { l.result_symbol } else { -1 }] {
        format_int(out, number);
        out.push(' ');
    }
    if !found { return false; }
    t.end = if sitter::is_undefined(l.token_end) { l.position.bytes } else { l.token_end.bytes };
    let length = if on_machine { scanner::serialize(t.lang, t.machine, saved[..]) } else { max(external::serialize(t.lang.scan_port, saved[..]), 0) };
    saved.resize(length, 0);
    for b in saved { format_int(out, b); out.push(','); }
    true
}

fn random_rows(r: Random&, lang: language::Language&) {
    for row in ROWS {
        let rarity = [2, 8, 8, 24][row%4];
        for _ in lang.external_token_count { lang.external_states.push(if below(r, rarity) == 0 { 1 } else { 0 }); }
    }
}

fn random_text(r: Random&, pieces: const u8[:][:], text: u8[>..]&, starts: i64[>..]&) {
    text.clear();
    starts.clear();
    for _ in 16 {
        starts.push(text.len);
        text.append(if below(r, 2) == 0 { COMMON[below(r, COMMON.len)] } else { pieces[below(r, pieces.len)] });
    }
}

fn compare_port() {
    var file: u8[>..] = [];
    var headers: u8[>..] = [];
    var name: u8[>..] = [];
    text_arg(2, file);
    text_arg(3, headers);
    text_arg(4, name);
    var r = Random {};
    var lang = language::Language {};
    lang.external_token_count = number_arg(5);
    random_rows(r, lang);
    var entries: u8[>..] = [];
    for function in ["create", "destroy", "scan", "serialize", "deserialize"] {
        if entries.len > 0 { entries.push(0); }
        entries.append("tree_sitter_");
        entries.append(name);
        entries.append("_external_scanner_");
        entries.append(function);
    }
    var u = cc::Unit {};
    if !cc::compile(u, file, headers, entries, lang) { print(u.error); return; }
    if lang.scan_port == ports::MACHINE { print("no port for ", u.digest); return; }
    var machine = scanner::Scanner {};
    scanner::create(lang, machine);
    external::create(lang.scan_port);
    // States that were found. The first one is the empty one.
    var states: u8[>..] = [0; MOST_STATES*code::BUFFER_SIZE];
    var sizes: i64[>..] = [0];
    var text: u8[>..] = [];
    var starts: i64[>..] = [];
    let pieces = if name == "html" { HTML[..] } else if name == "yaml" { YAML[..] } else { MARKDOWN[..] };
    var expected: u8[>..] = [];
    var actual: u8[>..] = [];
    // Half of the scans go on after the last token.
    var end = -1;
    var last = 0;
    var state: u8[>..] = [];
    var tokens = 0;
    var faults = 0;
    for step in number_arg(6) {
        if step%16 == 0 { random_text(r, pieces, text, starts); end = -1; }
        let goes_on = end >= 0 && below(r, 2) == 0;
        let from = if goes_on { last } else { below(r, sizes.len) };
        let at = if goes_on { end } else { starts[below(r, starts.len)] };
        let previous = states[from*code::BUFFER_SIZE..][..sizes[from]];
        var t = Trial { lang: lang, machine: machine, text: text, at: at, row: below(r, ROWS), state: previous, end: 0 };
        let found = outcome(t, true, expected, state);
        if machine.failed { faults += 1; scanner::create(lang, machine); continue; }
        outcome(t, false, actual, state);
        if expected[..] != actual {
            print("step ", step, ": ", actual, " instead of ", expected);
            return;
        }
        if !found { continue; }
        tokens += 1;
        if sizes.len < MOST_STATES { sizes.push(0); }
        let to = 1+below(r, sizes.len-1);
        sizes[to] = state.len;
        last = to;
        end = t.end;
        states[to*code::BUFFER_SIZE..][..state.len].copy_from(state);
    }
    print("same ", tokens, " tokens, ", faults, " faults");
}

// ---- damage --------------------------------------------------------------

struct Random { state: u32 = 1 }

fn below(r: Random&, limit: i64) -> i64 {
    r.state = r.state*1103515245+12345;
    ((r.state >> 8) as i64)%limit
}

// Changes one bit.
fn flip(i: code::Instruction&, bit: i64) {
    if bit < 8 { i.op ^= (1 as u8) << bit; }
    else if bit < 16 { i.size ^= (1 as u8) << (bit-8); }
    else if bit < 32 { i.a ^= (1 as u16) << (bit-16); }
    else if bit < 48 { i.b ^= (1 as u16) << (bit-32); }
    else if bit < 64 { i.c ^= (1 as u16) << (bit-48); }
    else if bit < 96 { i.imm ^= (1 as i32) << (bit-64); }
    else { i.target ^= (1 as i32) << (bit-96); }
}

fn damage() {
    var dir: u8[>..] = [];
    text_arg(2, dir);
    var data: u8[>..] = [];
    var error: u8[>..] = [];
    var whole = language::Language {};
    if !cc::read_grammar(dir, whole, error) { print(error); return; }
    language::encode(whole, data);
    // Every shorter file is refused.
    var accepted = 0;
    for part in 400 {
        var lang = language::Language {};
        if language::decode(lang, data[..data.len*part/400]) { accepted += 1; }
    }
    print("shorter files accepted: ", accepted);
    var r = Random {};
    for _ in 2000 {
        let at = below(r, data.len);
        let kept = data[at];
        data[at] = below(r, 256) as! u8;
        var lang = language::Language {};
        let _ = language::decode(lang, data);
        data[at] = kept;
    }
    var lang = language::Language {};
    assert(language::decode(lang, data));
    // A port reads a flag for each of its tokens.
    for port in -1..ports::COUNT+1 {
        lang.scan_port = port;
        assert(language::valid_scanner(lang) == (port == ports::MACHINE || port == ports::HTML));
    }
    lang.scan_port = ports::MACHINE;
    // Whatever the code does, it stays in its own memory.
    for _ in 300 {
        let at = below(r, lang.scan_code.len);
        let kept = lang.scan_code[at];
        flip(lang.scan_code[at], below(r, 128));
        language::renew(lang);
        if language::valid_scanner(lang) {
            var s = scanner::Scanner {};
            start(lang, s, 3);
            scan_from_quietly(lang, s);
        }
        lang.scan_code[at] = kept;
    }
    print("done");
}

fn scan_from_quietly(lang: const language::Language&, s: scanner::Scanner&) {
    let none: const u8[:] = "";
    let text: const u8[:] = "<div><p>text</div><!-- comment -->";
    let source = sitter::Source { head: text, tail: none, .. };
    let ranges = [sitter::Range { start_byte: 0, end_byte: 0xffffffff, .. }];
    var l = sitter::Lexer { source: source, ranges: ranges[..], chunk: none, .. };
    var out: u8[code::BUFFER_SIZE] = [0; code::BUFFER_SIZE];
    for state in lang.external_states.len/lang.external_token_count {
        let goal = sitter::Length { bytes: 5, .. };
        sitter::lexer_reset(l, goal);
        sitter::lexer_start(l);
        let _ = scanner::scan(lang, s, l, state);
        let _ = scanner::serialize(lang, s, out[..]);
    }
}

// The sources may be damaged in any way.
fn grammar() {
    var dir: u8[>..] = [];
    var error: u8[>..] = [];
    var data: u8[>..] = [];
    var lang = language::Language {};
    text_arg(2, dir);
    if !cc::read_grammar(dir, lang, error, path::parent(dir)) { print(error); return; }
    language::encode(lang, data);
    if !language::decode(lang, data) { print("inconsistent"); return; }
    if lang.external_token_count > 0 {
        var s = scanner::Scanner {};
        start(lang, s, 0);
        scan_from_quietly(lang, s);
        scanner::destroy(lang, s);
    }
    print("ok");
}

fn main() -> i32 {
    var mode: u8[>..] = [];
    text_arg(1, mode);
    if mode == "run" { run(); }
    else if mode == "faults" { faults(); }
    else if mode == "compile" { var lang = language::Language {}; if scanner_language(lang) { print("compiled"); } }
    else if mode == "grammar" { grammar(); }
    else if mode == "port" { compare_port(); }
    else if mode == "damage" { damage(); }
    else { return 1; }
    0
}
