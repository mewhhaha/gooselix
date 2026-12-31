// Recognition of CommonMark reference links in language server documentation.
// Destinations are never loaded. Only the displayed label is rendered.
namespace tui;
import std;
import core.chars;
import core.unicode_tables;
import core.line_ending;
import core.graphemes;

struct MarkdownReference { hash: i64, first: i64, past: i64 }

// Pulldown uses unicase 2.7.0 for labels. Reuse the editor's simple
// fold where it agrees and apply the generated overrides elsewhere.
fn md_fold(out: u8[>..]&, c: i64) {
    if c >= 128 {
        let i = hx::table_index(ucd::LINK_FOLD_SRC,c);
        if i >= 0 && ucd::LINK_FOLD_SRC[i] == c {
            hx::append_mapping(out,ucd::LINK_FOLD_DST[i],ucd::LINK_FOLD_EXPANSIONS);
            return;
        }
    }
    push_utf8(out,hx::simple_case_fold(c));
}

fn reference_key(label: const u8[:], out: u8[>..]&) -> i64 {
    let first = out.len;
    var at = 0;
    var space = false;
    while at < label.len {
        let c = hx::char_at(label,at);
        if c < 128 && is_space(c as u8) { space = true; }
        else {
            if space && out.len > first { out.push(' '); }
            space = false;
            md_fold(out,c);
        }
        at = hx::next_char(label,at);
    }
    var hash = 0;
    for c in out[first..] { hash = (hash*33+c)&0x7fffffff; }
    hash
}

fn has_reference(label: const u8[:], refs: const MarkdownReference[:], labels: const u8[:]) -> bool {
    if refs.len == 0 { return false; }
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

// A label can span multiple container lines.
// Pulldown 0.13.4 counts bytes in non-ASCII text, whitespace and
// escaped punctuation toward its 1000-unit limit. Plain ASCII letters
// leave the count unchanged. A missing bracket ends the scan at EOL.
fn md_label_line(s: const u8[:], at: i64, size: i64&) -> i64 {
    var p = at;
    while p < s.len {
        let c = s[p];
        if c == '\\' && p+1 < s.len && s[p+1] < 128 && hx::char_is_punctuation(s[p+1]) {
            size += 2;
            p += 2;
        } else {
            if c == '[' { return -1; }
            if c == ']' { break; }
            if c >= 128 || is_space(c) { size++; }
            p++;
        }
        if size >= 1000 { return -1; }
    }
    p
}

fn md_label_close(text: const u8[:], at: i64) -> i64 {
    var size = 0;
    let p = md_label_line(text,at+1,size);
    if p == text.len { -1 } else { p }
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

fn md_title_delimiter(c: u8) -> u8 {
    if c == '(' { ')' } else if c == '"' || c == '\'' { c } else { 0 }
}

fn md_title_line(s: const u8[:], at: i64, closing: u8) -> i64 {
    var p = at;
    while p < s.len {
        let c = s[p];
        if c == '\\' && p+1 < s.len { p += 2; continue; }
        if c == closing { break; }
        if closing == ')' && c == '(' { return -1; }
        p++;
    }
    p
}

fn md_title(s: const u8[:], at: i64) -> i64 {
    if at >= s.len { return -1; }
    let closing = md_title_delimiter(s[at]);
    if closing == 0 { return -1; }
    let end = md_title_line(s,at+1,closing);
    if end < 0 || end == s.len { -1 } else { end+1 }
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
    var missing_tags = 0;
    while p < text.len {
        if text[p] == '\\' && p+1 < text.len { p += 2; continue; }
        if text[p] == 96 {
            let start = p;
            while p < text.len && text[p] == 96 { p += 1; }
            let end = md_code_end(text,p,p-start);
            if end > 0 { p = end; }
            continue;
        }
        if text[p] == '<' && (missing_tags & 1) == 0 {
            let n,_ = md_angle(text[p..],missing_tags);
            if n < 0 { missing_tags |= -n; }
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
