// Recognition of CommonMark reference links in language server documentation.
// Destinations are never loaded. Only the displayed label is rendered.
namespace tui;
import std;
import core.chars;
import core.line_ending;
import core.graphemes;

struct MarkdownReference { hash: i64, first: i64, past: i64 }

fn reference_definition(line: const u8[:]) -> i64 {
    if line.len < 5 || line[0] != '[' { return -1; }
    let end = find(line[..min(4000,line.len)],"]:");
    if end <= 1 || trim(line[end+2..]).len == 0 { return -1; }
    if find(line[1..end],"[") >= 0 || find(line[1..end],"]") >= 0 { return -1; }
    end
}

fn reference_key(label: const u8[:], out: u8[>..]&) -> i64 {
    let first = out.len;
    var at = 0;
    var space = false;
    while at < label.len {
        let c = hx::char_at(label,at);
        if hx::char_is_whitespace(c) { space = true; }
        else {
            if space && out.len > first { out.push(' '); }
            space = false;
            push_utf8(out,hx::simple_case_fold(c));
        }
        at = hx::next_char(label,at);
    }
    var hash = 0;
    for c in out[first..] { hash = (hash*33+c)&0x7fffffff; }
    hash
}

fn markdown_references(body: const u8[:], out: MarkdownReference[>..]&, labels: u8[>..]&) {
    out.clear();
    labels.clear();
    if find(body,"]:") < 0 { return; }
    var p = 0;
    var fence = 0;
    var length = 0;
    while p < body.len {
        let end = hx::line_end(body,p);
        let row = body[p..end];
        p = hx::next_grapheme(body,end,true);
        if starts_with(row,"    ") { continue; }
        let line = trim(row);
        if line.len == 0 { continue; }
        if line[0] == 96 || line[0] == '~' {
            var n = 1;
            while n < line.len && line[n] == line[0] { n += 1; }
            if fence == 0 && n >= 3 { fence = line[0]; length = n; }
            else if line[0] == fence && n >= length && trim(line[n..]).len == 0 { fence = 0; }
            continue;
        }
        if fence != 0 { continue; }
        let stop = reference_definition(line);
        if stop < 0 { continue; }
        let first = labels.len;
        let hash = reference_key(line[1..stop],labels);
        if labels.len > first { out.push(MarkdownReference { hash: hash, first: first, past: labels.len }); }
    }
    sort(out) { a,b => a.hash < b.hash };
}

fn has_reference(label: const u8[:], refs: const MarkdownReference[:], labels: const u8[:]) -> bool {
    if refs.len == 0 || label.len > 3996 { return false; }
    var key: u8[>..] = [];
    let hash = reference_key(label,key);
    var first = 0;
    var past = refs.len;
    while first < past {
        let mid = first+(past-first)/2;
        if refs[mid].hash < hash { first = mid+1; } else { past = mid; }
    }
    while first < refs.len && refs[first].hash == hash {
        let entry = refs[first];
        if key == labels[entry.first..entry.past] { return true; }
        first += 1;
    }
    false
}

fn markdown_link(text: const u8[:], at: i64, refs: const MarkdownReference[:],
                 labels: const u8[:]) -> i64,i64 {
    var p = at+1;
    var brackets = 1;
    while p < text.len && p-at <= 4000 {
        if text[p] == '\\' && p+1 < text.len { p += 2; continue; }
        if text[p] == '[' { brackets += 1; }
        if text[p] == ']' {
            brackets -= 1;
            if brackets == 0 { break; }
        }
        p += 1;
    }
    if p == text.len || brackets != 0 { return -1,-1; }
    let stop = p;
    p += 1;
    if p < text.len && text[p] == '(' {
        p += 1;
        var nesting = 1;
        while p < text.len && nesting > 0 {
            if text[p] == '\\' && p+1 < text.len { p += 1; }
            else if text[p] == '(' { nesting += 1; }
            else if text[p] == ')' { nesting -= 1; }
            p += 1;
        }
        if nesting == 0 { return stop,p; }
        return -1,-1;
    }
    if refs.len == 0 { return -1,-1; }
    let visible = text[at+1..stop];
    if p < text.len && text[p] == '[' {
        let n = find(text[p+1..min(text.len,p+3998)],"]");
        if n < 0 { return -1,-1; }
        let label = if n == 0 { visible } else { text[p+1..p+1+n] };
        if has_reference(label,refs,labels) { return stop,p+2+n; }
    } else if has_reference(visible,refs,labels) { return stop,p; }
    return -1,-1;
}
