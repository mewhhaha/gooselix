// Stream one NUL-terminated result per case from tests/core_parity.py.
// Newlines and tabs in document bodies are preserved as input data.
import os;
import core.line_ending;
import core.search;
import core.search.matcher;
import core.search.compiler;
import core.selection;
import core.movement;
import core.wrap;
import core.textobject;

fn number(raw: const u8[:]) -> i64 {
    let n,ok = parse_int(raw);
    assert(ok);
    return n;
}

fn regex(pattern: const u8[:], text: const u8[:], crlf: bool, out: u8[>..]&) {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    if !hxre::compile(p,pattern,false,crlf,err) { out.append("!"); return; }
    var it = hxre::Iter {};
    while true {
        let hit = hxre::next_match(p,m,text,it,text.len,true);
        if hit.start < 0 { break; }
        format(out,hit.start,",",hit.end);
        if p.groups.len > 1 {
            hxre::capture_slots(m,hit.trail,p.groups.len);
            for i in 1..p.groups.len { format(out,":",m.slots[i*2],",",m.slots[i*2+1]); }
        }
        out.push(';');
    }
}

// Groups of four directions and endpoints for normal, long and subwords,
// followed by horizontal, vertical and paragraph moves / extensions.
fn movement(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let aa,tail,_ = split_once(data,',');
    let bb,cc,_ = split_once(tail,',');
    let r = hx::range(number(aa),number(bb));
    let n = number(cc);
    var result = hx::point(0);
    if op < 12 { result = hx::move_word(text,r,n,op%4 < 2,op%2 == 1,op/4,false); }
    else {
        let delta = if op%4 < 2 { n } else { -n };
        let extend = op%2 == 1;
        if op < 16 { result = hx::move_horizontally(text,r,delta,extend); }
        else if op < 20 {
            result = hx::move_vertically(text,r,delta,extend,4);
            hx::invalidate_lines();
            hx::index_lines(text,1);
            let indexed = hx::move_vertically(text,r,delta,extend,4,1);
            assert(indexed == result);
        }
        else { result = hx::move_paragraph(text,r,delta,extend); }
    }
    format(out,result.anchor,",",result.head);
}

fn object(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let aa,tail,_ = split_once(data,',');
    let bb,cc,_ = split_once(tail,',');
    let r = hx::range(number(aa),number(bb));
    let n = number(cc);
    let around = op%2 == 1;
    let pairs = ['(','[','{','<',0x00ab,'"','\'','|',-1];
    let result = if op < 4 { hx::textobject_word(text,r,around,op >= 2) }
                 else if op < 6 { hx::textobject_paragraph(text,r,around,n) }
                 else { hx::textobject_pair(text,r,pairs[op/2-3],around,n) };
    format(out,result.anchor,",",result.head);
}

fn selection(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let index,tail,_ = split_once(data,',');
    var primary = number(index);
    var ranges: hx::Range[>..] = [];
    for pair in split(tail,';') {
        let aa,bb,_ = split_once(pair,',');
        ranges.push(hx::range(number(aa),number(bb)));
    }
    hx::normalize(ranges,primary);
    if op == 1 { hx::merge_ranges(ranges,primary); }
    else if op == 2 { hx::merge_consecutive_ranges(ranges,primary); }
    else if op == 3 { hx::ensure_invariants(text,ranges,primary); }
    else if op == 4 { hx::split_on_newline(text,ranges,primary); }
    format(out,primary);
    for r in ranges { format(out,";",r.anchor,",",r.head); }
}

fn main() {
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    var results: u8[>..] = [];
    read_stdin(input);
    for line in split(input,'\0') {
        if line.len == 0 { continue; }
        out.clear();
        let kind,num,_ = split_once(line,'\t');
        let nn,rest,_ = split_once(num,'\t');
        let n = number(nn);
        if kind == "W" { hx::reflow_hard_wrap(rest,n,out); }
        else {
            let code,text,_ = split_once(rest,'\t');
            if kind == "M" { movement(n,code,text,out); }
            else if kind == "O" { object(n,code,text,out); }
            else if kind == "S" { selection(n,code,text,out); }
            else { assert(kind == "R"); regex(code,text,n != 0,out); }
        }
        results.append(out);
        results.push(0);
    }
    write_stdout(results);
}
