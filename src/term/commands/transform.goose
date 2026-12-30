// helix-term/src/commands/{typed.rs, ...} -- data transformations.
namespace editor;
import std;
import core.chars;
import core.graphemes;
import core.increment;
import core.wrap;
import core.line_ending;
import core.selection;
import core.transaction;
import view.document;
import view.editor;
import view.encoding;
import view.register;

fn increment(e: Editor&, sign: i64) {
    var t = hx::Transaction {};
    var amount = count(e)*sign;
    var out: u8[>..] = [];
    for r in e.ranges {
        let start = hx::lo(r)+t.offset;
        out.clear();
        if hx::increment(hx::fragment(e.text,r),amount,out) {
            hx::change(t,hx::lo(r),hx::hi(r),out);
            t.selection.push(hx::range(start,start+out.len));
        } else { t.selection.push(hx::range(start,hx::hi(r)+t.offset)); }
        if e.register == '#' { amount += sign; }
    }
    if t.edits.len > 0 && apply(e,t) && e.mode == Mode.Select { e.mode = Mode.Normal; }
}

fn sort_selections(e: Editor&, insensitive: bool, reverse: bool) {
    if e.ranges.len < 2 { fail(e,"'sort': Sorting requires multiple selections. Hint: split selection first"); return; }
    var keys = reg::Values {};
    var order: i64[>..] = [];
    var lowered: u8[>..] = [];
    for r,i in e.ranges {
        let part = hx::fragment(e.text,r);
        if insensitive {
            lowered.clear();
            var pos = 0;
            while pos < part.len {
                let ch,end = hx::decode_char(part,pos);
                hx::append_lowercase(lowered,ch);
                pos = end;
            }
            reg::add(keys,lowered);
        } else { reg::add(keys,part); }
        order.push(i);
    }
    sort(order[..]) { a,b =>
        let cmp = compare(reg::get(keys,a),reg::get(keys,b));
        if cmp == 0 { a < b } else if reverse { cmp > 0 } else { cmp < 0 }
    }
    var t = hx::Transaction {};
    for r,i in e.ranges { hx::change(t,hx::lo(r),hx::hi(r),hx::fragment(e.text,e.ranges[order[i]])); }
    let _ = apply(e,t);
}

fn indent_style(e: Editor&, arg: const u8[:]) {
    let n,ok = parse_int(arg);
    let doc .= e.docs[e.doc];
    if arg.len == 0 {
        if doc.indent == 0 { message(e,"tabs"); }
        else { format(e.status,doc.indent,if doc.indent == 1 { " space" } else { " spaces" }); }
    } else if starts_with("tabs",arg) || arg == "0" { doc.indent = 0; }
    else if ok && n >= 1 && n <= 16 { doc.indent = n; }
    else { fail(e,"invalid indent style"); }
}

fn line_ending(e: Editor&, arg: const u8[:]) {
    if arg.len == 0 { message(e,if e.docs[e.doc].crlf { "crlf" } else { "line feed" }); return; }
    var label: u8[>..] = [];
    label.append(arg);
    to_lower(label);
    if !starts_with(label,"lf") && !starts_with(label,"crlf") { fail(e,"invalid line ending"); return; }
    e.docs[e.doc].crlf = label[0] == 'c';
    let newline = eol(e.docs[e.doc]);
    var t = hx::Transaction {};
    for b,i in e.text {
        if b != '\n' { continue; }
        let start = if i > 0 && e.text[i-1] == '\r' { i-1 } else { i };
        if e.text[start..i+1] != newline { hx::change(t,start,i+1,newline); }
    }
    let _ = apply(e,t);
}

fn character_info(e: Editor&) {
    let start = cursor(e);
    let end = hx::next_grapheme(e.text,start);
    if start == end { return; }
    var description: u8[>..] = [];
    var unicode: u8[>..] = [];
    var hex: u8[>..] = [];
    var encoded: u8[>..] = [];
    let enc = e.docs[e.doc].encoding;
    description.push('"');
    var p = start;
    while p < end {
        let ch,q = hx::decode_char(e.text,p);
        if ch == 0 { description.append("\\0"); }
        else if ch == '\t' { description.append("\\t"); }
        else if ch == '\n' { description.append("\\n"); }
        else if ch == '\r' { description.append("\\r"); }
        else { push_utf8(description,ch); }
        if p > start { unicode.push(' '); hex.append(" +"); }
        unicode.append("U+");
        format_int(unicode,ch,16,4,'0');
        encoded.clear();
        if !encoding::encode(e.text[p..q],enc,false,encoded) { fail(e,"Cannot encode character"); return; }
        for b in encoded { hex.push(' '); format_int(hex,b,16,2,'0'); }
        p = q;
    }
    description.push('"');
    if encoding::utf8(enc) { format(description," (",unicode,")"); }
    if end == start+1 { format(description," Dec ",e.text[start] as i64); }
    format(description," Hex",hex);
    message(e,description);
}

fn reflow(e: Editor&, arg: const u8[:]) {
    var width = e.docs[e.doc].text_width;
    if width <= 0 { width = e.config.text_width; }
    if arg.len > 0 {
        let n,ok = parse_int(arg);
        if !ok || n <= 0 || n > 1000000 { fail(e,"Invalid text width"); return; }
        width = n;
    }
    var t = hx::Transaction {};
    var out: u8[>..] = [];
    for r in e.ranges {
        out.clear();
        hx::reflow_hard_wrap(hx::fragment(e.text,r),width,out);
        hx::change(t,hx::lo(r),hx::hi(r),out);
    }
    let _ = apply(e,t);
}
