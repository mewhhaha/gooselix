// tests/core_workspace.py drives the live workspace scanner without a
// picker window. Each input record contains one expression and a document.
import os;
import core.syntax;
import core.search.matcher;
import core.search.workspace;
import core.editor_config;
import loader.ignore;
import loader.glob;
import stdx.path;

fn workspace(pattern: const u8[:], text: const u8[:], smart: bool, out: u8[>..]&, invalid: bool = false) {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    if !hgrep::compile(p,pattern,smart) { out.push('!'); return; }
    let multiple = hgrep::multiline(p);
    var scan = hgrep::Scan { invalid:invalid, .. };
    var previous = hgrep::Rows {};
    while true {
        let rows = hgrep::next_rows(p,m,text,scan,multiple,0);
        if rows.first < 0 { break; }
        if rows.extend { previous.last = rows.last; }
        else {
            if previous.first >= 0 { format(out,previous.first,",",previous.last,";"); }
            previous = rows;
        }
    }
    if previous.first >= 0 { format(out,previous.first,",",previous.last,";"); }
}

fn encoded(pattern: const u8[:], hex: const u8[:], out: u8[>..]&) {
    var p = hxre::Program {};
    assert(hgrep::compile(p,pattern,false));
    let multiple = hgrep::multiline(p);
    var text: u8[>..] = [];
    var d = hgrep::Decoder {};
    var byte: u8[1] = [0];
    // Single-byte chunks intentionally split the BOM, UTF-16 surrogate
    // pairs and ordinary multi-byte UTF-8 characters across reads.
    for i in (hex.len/2) {
        byte[0] = (16*ascii::hex_value(hex[i*2])+ascii::hex_value(hex[i*2+1])) as u8;
        if !hgrep::feed(d,byte,text,multiple,false) { return; }
        if d.done { break; }
    }
    if !d.done && !hgrep::feed(d,"",text,multiple,true) { return; }
    workspace(pattern,text,false,out,d.invalid);
}

fn ignored(pattern: const u8[:], name: const u8[:], directory: bool) -> bool {
    var patterns = glob::Set {};
    var entries: walk::Rule[>..] = [];
    var rules = walk::Rules { patterns:patterns,list:entries,options:walk::Options {} };
    for line in split(pattern,'\n') { walk::add_pattern(rules,line,1,walk::IGNORE); }
    var path: u8[>..] = [];
    path.push('/');
    path.append(name);
    return walk::ignored(rules,path,path::basename(name),directory,1);
}

fn editor_config(pattern: const u8[:], name: const u8[:]) -> bool {
    var source: u8[>..] = [];
    format(source,"root = true\n[",pattern,"]\ntrim_trailing_whitespace = true\n");
    let props,ok = ec::properties(name,source);
    return ok && props.values[ec::TRIM] == 1;
}

fn language(pattern: const u8[:], name: const u8[:]) -> bool {
    var g = glob::Set {};
    let filetype,ok = syntax::compile_file_type(g,pattern,0);
    return ok && syntax::file_type_matches(g,filetype,name,path::basename(name));
}

// A deadline can expire while a greedy Unicode regex is still extending
// the same candidate. Cancelling it must not affect a subsequent search.
fn check_resume() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var scan = hgrep::Scan {};
    var text: u8[>..] = [];
    for _ in 30000 { text.append("αβ\n"); }
    text.append("end\n");
    assert(hgrep::compile(p,"(?s)α.*end",true));
    assert(hgrep::multiline(p));
    var rows = hgrep::next_rows(p,m,text,scan,true,1);
    assert(rows.first == -2);
    while rows.first == -2 { rows = hgrep::next_rows(p,m,text,scan,true,1); }
    assert(rows.first == 0 && rows.last == 30000 && !rows.extend);
    assert(hgrep::next_rows(p,m,text,scan,true,0).first == -1);
    scan = hgrep::Scan {};
    assert(hgrep::next_rows(p,m,text,scan,true,1).first == -2);
    scan = hgrep::Scan {};
    assert(hgrep::compile(p,"end",true) && !hgrep::multiline(p));
    rows = hgrep::next_rows(p,m,text,scan,false,0);
    assert(rows.first == 30000 && rows.last == 30000 && !rows.extend);
}

// Expire every time slice, including scans between a match and its
// terminator, delayed row counting, and validation of ill-formed files.
fn check_long_lines() {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    assert(hgrep::compile(p,"hit",false));
    var text: u8[>..] = [];
    text.append("hit");
    text.resize(16*hgrep::BLOCK-1,'x');
    text.append("\nhit\n");
    var scan = hgrep::Scan {};
    for _ in 15 {
        assert(hgrep::next_rows(p,m,text,scan,false,1).first == -2);
    }
    var rows = hgrep::next_rows(p,m,text,scan,false,0);
    assert(rows.first == 0 && rows.last == 0 && !rows.extend);
    rows = hgrep::next_rows(p,m,text,scan,false,1);
    assert(rows.first == 1 && rows.last == 1 && !rows.extend);
    assert(hgrep::next_rows(p,m,text,scan,false,0).first == -1);

    text.clear();
    text.resize(5*hgrep::BLOCK,'\n');
    text.append("hit");
    scan = hgrep::Scan {};
    var delayed = false;
    rows = hgrep::next_rows(p,m,text,scan,false,1);
    while rows.first == -2 {
        if scan.hit.start >= 0 && scan.first < 0 { delayed = true; }
        rows = hgrep::next_rows(p,m,text,scan,false,1);
    }
    assert(delayed && rows.first == 5*hgrep::BLOCK && rows.last == rows.first);

    // Keep an invalid byte outside the matched line, then inside it.
    // The UTF-8 scalar on that line straddles the verification block.
    text.clear();
    text.append("\xff\n");
    text.resize(hgrep::BLOCK+1,'b');
    text.append("🫖");
    text.resize(4*hgrep::BLOCK,'c');
    text.append("hit");
    text.resize(10*hgrep::BLOCK,'d');
    for invalid in 2 {
        scan = hgrep::Scan { invalid:true, .. };
        rows = hgrep::next_rows(p,m,text,scan,false,1);
        while rows.first == -2 { rows = hgrep::next_rows(p,m,text,scan,false,1); }
        if invalid == 0 {
            assert(rows.first == 1 && rows.last == 1);
            assert(hgrep::next_rows(p,m,text,scan,false,1).first == -1);
        } else { assert(rows.first == -1); }
        text[text.len-1] = 0xff;
    }
}

fn main() {
    check_resume();
    check_long_lines();
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(input);
    for line in split(input,0) {
        if line.len == 0 { continue; }
        let mode,rest,_ = split_once(line,'\t');
        let pattern,text,_ = split_once(rest,'\t');
        if mode == "E" { out.push(if editor_config(pattern,text) { '1' } else { '0' }); }
        else if mode == "B" || mode == "Z" { encoded(pattern,text,out); }
        else if mode == "L" { out.push(if language(pattern,text) { '1' } else { '0' }); }
        else if mode == "G" || mode == "D" {
            out.push(if ignored(pattern,text,mode == "D") { '1' } else { '0' });
        } else { workspace(pattern,text,mode == "1",out); }
        out.push(0);
    }
    write_stdout(out);
}
