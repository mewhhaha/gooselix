// Recognition of CommonMark reference links in language server documentation.
// Destinations are never loaded. Only the displayed label is rendered.
namespace tui;
import std;
import core.chars;
import core.line_ending;
import core.graphemes;

struct MarkdownReference { hash: i64, first: i64, past: i64 }

fn reference_key(label: const u8[:], out: u8[>..]&) -> i64 {
    let first = out.len;
    var at = 0;
    var space = false;
    while at < label.len {
        let c = hx::char_at(label,at);
        if hx::char_is_space(c) { space = true; }
        else {
            if space && out.len > first { out.push(' '); }
            space = false;
            hx::append_uppercase(out,hx::simple_case_fold(c));
        }
        at = hx::next_char(label,at);
    }
    var hash = 0;
    for c in out[first..] { hash = (hash*33+c)&0x7fffffff; }
    hash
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

fn md_auto_uri(s: const u8[:]) -> bool {
    if s.len < 3 || !ascii::is_alpha(s[0]) { return false; }
    var p = 1;
    while p < s.len && (ascii::is_alnum(s[p]) || contains("+.-",s[p])) { p += 1; }
    if p < 2 || p > 32 || p == s.len || s[p] != ':' { return false; }
    for c in s[p+1..] { if c <= 32 || c == '<' { return false; } }
    true
}

fn md_auto_email(s: const u8[:]) -> bool {
    let user,host,ok = split_once(s,'@');
    if !ok || user.len == 0 || host.len == 0 { return false; }
    for c in user {
        if !ascii::is_alnum(c) && !contains(".!#$%&'*+/=?^_`{|}~-",c) { return false; }
    }
    var n = 0;
    for c,i in host {
        if c == '.' {
            if n == 0 || host[i-1] == '-' { return false; }
            n = 0;
        } else {
            if (!ascii::is_alnum(c) && (n == 0 || c != '-')) || n == 63 { return false; }
            n += 1;
        }
    }
    n > 0 && host[host.len-1] != '-'
}

fn md_skip_space(s: const u8[:], start: i64) -> i64 {
    var p = start;
    while p < s.len && is_space(s[p]) { p += 1; }
    p
}

// The length of a complete HTML open or close tag, including attributes.
// A literal '<' followed by a comparison must survive this scan.
fn md_tag(s: const u8[:]) -> i64 {
    if s.len < 3 || s[0] != '<' { return 0; }
    let close = s[1] == '/';
    var p = if close { 2 } else { 1 };
    if !ascii::is_alpha(s[p]) { return 0; }
    while p < s.len && (ascii::is_alnum(s[p]) || s[p] == '-') { p += 1; }
    while p < s.len {
        let before = p;
        p = md_skip_space(s,p);
        if p == s.len { break; }
        if s[p] == '>' { return p+1; }
        if close { break; }
        if s[p] == '/' && p+1 < s.len && s[p+1] == '>' { return p+2; }
        if p == before || (!ascii::is_alpha(s[p]) && s[p] != '_' && s[p] != ':') { break; }
        p += 1;
        while p < s.len && (ascii::is_alnum(s[p]) || contains("_.:-",s[p])) { p += 1; }
        let eq = md_skip_space(s,p);
        if eq == s.len || s[eq] != '=' { continue; }
        p = md_skip_space(s,eq+1);
        if p == s.len { break; }
        if s[p] == '"' || s[p] == '\'' {
            let q = s[p];
            p += 1;
            while p < s.len && s[p] != q { p += 1; }
            if p == s.len { break; }
            p += 1;
        } else {
            let at = p;
            while p < s.len && !is_space(s[p]) && !contains("\"'=<>`",s[p]) { p += 1; }
            if p == at { break; }
        }
    }
    0
}

// A negative result identifies a closing delimiter absent from the rest
// of the paragraph. Ordinary '<' sequences stop at the next '<', so a
// long string of comparisons only scans the intervening text once.
fn md_angle(s: const u8[:], missing: i64 = 0) -> i64,bool {
    if starts_with(s,"<!--") {
        if (missing & 2) != 0 { return 0,false; }
        let close = find(s[2..],"-->");
        return if close < 0 { -2 } else { close+5 },false;
    }
    if starts_with(s,"<?") {
        if (missing & 4) != 0 { return 0,false; }
        let close = find(s,"?>");
        return if close < 0 { -4 } else { close+2 },false;
    }
    if starts_with(s,"<![CDATA[") {
        if (missing & 8) != 0 { return 0,false; }
        let close = find(s,"]]>");
        return if close < 0 { -8 } else { close+3 },false;
    }
    if starts_with(s,"<!") && s.len > 2 && ascii::is_alpha(s[2]) {
        let close = find(s,">");
        return if close < 0 { -1 } else { close+1 },false;
    }
    var end = 1;
    while end < s.len && s[end] != '>' && s[end] != '<' && !is_space(s[end]) { end += 1; }
    if end == s.len { return -1,false; }
    if s[end] == '>' && (md_auto_uri(s[1..end]) || md_auto_email(s[1..end])) {
        return end+1,true;
    }
    return md_tag(s),false;
}

fn md_label_close(text: const u8[:], at: i64) -> i64 {
    var p = at+1;
    var newline = false;
    while p < min(text.len,at+3998) {
        let c = text[p];
        if c == '\\' && p+1 < text.len { p += 2; newline = false; continue; }
        if c == '[' || (newline && c == '\n') { return -1; }
        if c == ']' { return p; }
        if c == '\n' { newline = true; }
        else if !is_space(c) { newline = false; }
        p += 1;
    }
    -1
}

fn md_destination(s: const u8[:], at: i64) -> i64 {
    if at == s.len { return -1; }
    let angled = s[at] == '<';
    var p = if angled { at+1 } else { at };
    var nesting = 0;
    while p < s.len {
        let c = s[p];
        if c == '\\' && p+1 < s.len && s[p+1] < 128 && hx::char_is_punctuation(s[p+1]) {
            p += 2;
            continue;
        }
        if angled {
            if c == '>' { return p+1; }
            if c == '<' || c == '\n' || c == '\r' { return -1; }
        } else {
            if c <= 32 || c == 127 { break; }
            if c == '(' { nesting += 1; }
            else if c == ')' {
                if nesting == 0 { break; }
                nesting -= 1;
            }
            if nesting > 32 { return -1; }
        }
        p += 1;
    }
    if angled || nesting > 0 { -1 } else { p }
}

fn md_title(s: const u8[:], at: i64) -> i64 {
    if at >= s.len || (s[at] != '"' && s[at] != '\'' && s[at] != '(') { return -1; }
    let closing = if s[at] == '(' { ')' } else { s[at] };
    var p = at+1;
    var newline = false;
    while p < s.len {
        let c = s[p];
        if c == '\\' && p+1 < s.len { p += 2; newline = false; continue; }
        if c == closing { return p+1; }
        if (closing == ')' && c == '(') || (newline && c == '\n') { return -1; }
        if c == '\n' { newline = true; }
        else if !is_space(c) { newline = false; }
        p += 1;
    }
    -1
}

fn md_next_token(s: const u8[:], at: i64) -> i64 {
    var p = at;
    var nl = false;
    while p < s.len && is_space(s[p]) {
        if s[p] == '\n' {
            if nl { break; }
            nl = true;
        }
        p += 1;
    }
    p
}

fn md_definition_end(s: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < s.len && (s[p] == ' ' || s[p] == '\t' || s[p] == '\r') { p += 1; }
    if p == s.len { return p; }
    if s[p] == '\n' { return p+1; }
    -1
}

// A title may continue on a following nonblank line. A malformed title
// on a separate line leaves the preceding destination valid.
fn reference_definition(s: const u8[:], at: i64) -> i64,i64 {
    if at >= s.len || s[at] != '[' { return -1,-1; }
    let close = md_label_close(s,at);
    if close <= at+1 || close+1 >= s.len || s[close+1] != ':' ||
       trim(s[at+1..close]).len == 0 { return -1,-1; }
    let start = md_next_token(s,close+2);
    let dest = md_destination(s,start);
    if dest <= start { return -1,-1; }
    var end = md_definition_end(s,dest);
    let title = md_next_token(s,dest);
    if title > dest {
        let finish = md_title(s,title);
        if finish > 0 {
            let stop = md_definition_end(s,finish);
            if stop >= 0 { end = stop; }
        }
    }
    if end < 0 { return -1,-1; }
    return close,end;
}

fn md_inline_link(s: const u8[:], at: i64) -> i64 {
    let first = md_skip_space(s,at+1);
    let dest = md_destination(s,first);
    if dest < 0 { return -1; }
    var end = md_skip_space(s,dest);
    if end > dest && end < s.len && s[end] != ')' {
        let finish = md_title(s,end);
        if finish < 0 { return -1; }
        end = md_skip_space(s,finish);
    }
    if end < s.len && s[end] == ')' { return end+1; }
    -1
}

fn md_link_tail(text: const u8[:], at: i64, close: i64, refs: const MarkdownReference[:],
                labels: const u8[:]) -> i64 {
    let p = close+1;
    if p < text.len && text[p] == '(' {
        let end = md_inline_link(text,p);
        if end > 0 { return end; }
    }
    if refs.len == 0 { return -1; }
    let visible = text[at+1..close];
    if p < text.len && text[p] == '[' {
        let end = md_label_close(text,p);
        if end < 0 { return -1; }
        let label = if end == p+1 { visible } else { text[p+1..end] };
        if has_reference(label,refs,labels) { return end+1; }
    } else if has_reference(visible,refs,labels) { return p; }
    -1
}

// Links inside images are valid. A finished link inside another link
// deactivates the enclosing opener and leaves its punctuation literal.
fn markdown_link(text: const u8[:], at: i64, refs: const MarkdownReference[:],
                 labels: const u8[:], image: bool) -> i64,i64 {
    var p = at+1;
    var stack: i64[..64] = [];
    var images = 0;
    let limit = min(text.len,at+4000);
    while p < limit {
        if text[p] == '\\' && p+1 < text.len { p += 2; continue; }
        if text[p] == 96 {
            let start = p;
            while p < limit && text[p] == 96 { p += 1; }
            let end = md_code_end(text[..limit],p,p-start);
            if end > 0 { p = end; }
            continue;
        }
        if text[p] == '<' {
            let n,_ = md_angle(text[p..limit]);
            if n > 0 { p += n; continue; }
        }
        if text[p] == '[' {
            if stack.len == stack.cap { return -1,-1; }
            stack.push(p);
            if text[p-1] == '!' { images += 1; }
        } else if text[p] == ']' {
            if stack.len == 0 {
                let end = md_link_tail(text,at,p,refs,labels);
                if end > 0 { return p,end; }
                break;
            }
            let start = stack[stack.len-1];
            stack.pop_n(1);
            let end = md_link_tail(text,start,p,refs,labels);
            if text[start-1] == '!' { images -= 1; }
            else if end > 0 && !image && images == 0 { break; }
            if end > 0 { p = end; continue; }
        }
        p += 1;
    }
    return -1,-1;
}

fn md_code_end(text: const u8[:], start: i64, run: i64) -> i64 {
    var p = start;
    while p < text.len {
        if text[p] != 96 { p += 1; continue; }
        let begin = p;
        while p < text.len && text[p] == 96 { p += 1; }
        if p-begin == run { return p; }
    }
    -1
}
