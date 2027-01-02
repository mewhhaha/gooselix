// Block events for the Markdown renderer. Lists are resolved before
// rendering because a blank between later items changes earlier paragraphs.
namespace tui;
import std;
import core.line_ending;
import term.ui.color;
import term.ui.markdown_inline;
import term.ui.markdown_links;

enum BlockKind { Paragraph, Heading, Code, Html, Rule, ListStart, Item, ItemEnd, ListEnd, Definition }

struct BlockEvent {
    kind: BlockKind,
    first: i64 = 0,
    past: i64 = 0,
    value: i64 = 0,
    list: i64 = -1,
    depth: i64 = 0,
    open_heading: bool = false,
}

struct MdList {
    marker: u8,
    next: i64,
    quote: i64,
    indent: i64,
    loose: bool = false,
    empty: bool = false,
}

root struct MarkdownBlocks {
    paragraph: i64 = -1,
    quote: i64 = 0,
    stack: i64[..64] = [],
    lists: MdList[>..] = [],
    events: BlockEvent[>..] = [],
    source: u8[>..] = [],
    // Paragraph breaks in source that were CRLF, which code spans show as
    // two spaces. The other text omits the carriage return.
    returns: i64[>..] = [],
}

struct MdLine {
    base: i64,
    end: i64,
    next: i64,
    content: i64,
    indent: i64,
    quote: i64,
    extra: i64 = 0,
    tab_offset: i64 = 0,
    depth: i64 = 0,
}

fn md_indent(body: const u8[:], at: i64, end: i64, offset: i64) -> i64, i64 {
    var p = at;
    var col = offset;
    while p < end {
        if body[p] == ' ' { col += 1; }
        else if body[p] == '\t' { col += 4-col%4; }
        else { break; }
        p += 1;
    }
    return p, col;
}

// Consume a quote marker relative to the enclosing item. A quote
// and a list may alternate repeatedly. Retain the indentation needed
// by outer items, and use the physical column for tab stops.
fn md_take_quote(body: const u8[:], row: MdLine&, need: i64) -> bool {
    if row.content == row.end || body[row.content] != '>' || row.indent < need ||
       row.indent >= need+4 || row.quote >= 64 { return false; }
    var p = row.content+1;
    var offset = row.tab_offset+row.indent+1;
    var extra = 0;
    if p < row.end && body[p] == ' ' { p++; offset++; }
    else if p < row.end && body[p] == '\t' { extra = 3-offset%4; p++; offset++; }
    let start, absolute = md_indent(body, p, row.end, offset+extra);
    row.quote++;
    row.base = p;
    row.content = start;
    row.extra = need+extra;
    row.tab_offset = offset-need;
    row.indent = absolute-row.tab_offset;
    true
}

fn md_line(plan: const MarkdownBlocks&, body: const u8[:], at: i64, quote_limit: i64 = 64) -> MdLine {
    let end = hx::line_end(body, at);
    let next = if end == body.len { end } else if body[end] == '\r' { end+2 } else { end+1 };
    let start, col = md_indent(body, at, end, 0);
    var row = MdLine { base: at, end: end, next: next, content: start, indent: col, quote: 0, .. };
    var need = 0;
    for id in plan.stack {
        let list = plan.lists[id];
        while row.quote < min(list.quote, quote_limit) && md_take_quote(body, row, need) {}
        if row.quote != list.quote || row.indent < list.indent { break; }
        need = list.indent;
        row.depth++;
    }
    while row.quote < quote_limit && md_take_quote(body, row, need) {}
    row
}

fn md_strip(out: u8[>..]&, body: const u8[:], row: MdLine, need: i64, code: bool = false) {
    var p = row.base;
    var col = row.extra;
    while p < row.content && col < need {
        col += if body[p] == '\t' { 4-(col+row.tab_offset)%4 } else { 1 };
        p += 1;
    }
    for _ in max(0, col-need) { out.push(' '); }
    // A partially consumed indentation tab produces its own text event.
    // Code renders each such event as a separate group of lines.
    if code && col > need && p < row.end { out.push('\n'); }
    out.append(body[p..row.end]);
    // So does the normalized line feed that follows the text of a CRLF row.
    if code && p < row.end && row.next == row.end+2 { out.push('\n'); }
}

fn md_setext(line: const u8[:]) -> i64 {
    if line.len == 0 || (line[0] != '=' && line[0] != '-') { return 0; }
    for ch in line { if ch != line[0] { return 0; } }
    if line[0] == '=' { 1 } else { 2 }
}

fn md_heading(s: const u8[:]) -> i64 {
    var level = 0;
    while level < min(6, s.len) && s[level] == '#' { level += 1; }
    if level == s.len || is_space(s[level]) { level } else { 0 }
}

fn md_rule(s: const u8[:]) -> bool {
    if s.len < 3 || (s[0] != '-' && s[0] != '*' && s[0] != '_') { return false; }
    var count = 0;
    for c in s {
        if c == s[0] { count += 1; }
        else if c != ' ' && c != '\t' { return false; }
    }
    count >= 3
}

fn md_item(s: const u8[:]) -> i64, i64 {
    if s.len == 0 { return 0, -1; }
    if (s[0] == '-' || s[0] == '*' || s[0] == '+') && (s.len == 1 || s[1] == ' ' || s[1] == '\t') {
        return 1, -1;
    }
    var at = 0;
    var n = 0;
    while at < min(s.len, 9) && ascii::is_digit(s[at]) {
        n = n*10+(s[at]-'0') as i64;
        at += 1;
    }
    if at > 0 && at < s.len && (s[at] == '.' || s[at] == ')') &&
       (at+1 == s.len || s[at+1] == ' ' || s[at+1] == '\t') { return at+1, n; }
    return 0, -1;
}

fn md_fence_width(s: const u8[:]) -> i64 {
    if s.len < 3 || (s[0] != 96 && s[0] != '~') { return 0; }
    var n = 1;
    while n < s.len && s[n] == s[0] { n += 1; }
    if n < 3 || (s[0] == 96 && contains(s[n..], 96 as u8)) { return 0; }
    n
}

fn md_html_start(s: const u8[:]) -> i64 {
    if s.len < 2 || s[0] != '<' { return 0; }
    if starts_with(s, "<!--") { return 2; }
    if starts_with(s, "<?") { return 3; }
    if s[1] == '!' && s.len > 2 && ascii::is_alpha(s[2]) { return 4; }
    if starts_with(s, "<![CDATA[") { return 5; }
    let first = if s[1] == '/' { 2 } else { 1 };
    var p = first;
    while p < s.len && ascii::is_alnum(s[p]) { p += 1; }
    if p == first { return 0; }
    let word = s[first..p];
    if p == s.len || is_space(s[p]) || s[p] == '>' || starts_with(s[p..], "/>") {
        if first == 1 && (p == s.len || s[p] != '/') {
            for name in ["script", "pre", "style", "textarea"] {
                if lower_equal(word, name) { return 1; }
            }
        }
        for name in ["address", "article", "aside", "base", "basefont", "blockquote", "body", "caption",
                     "center", "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt",
                     "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2",
                     "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "iframe", "legend", "li", "link",
                     "main", "menu", "menuitem", "nav", "noframes", "ol", "optgroup", "option", "p", "param",
                     "search", "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "title",
                     "tr", "track", "ul"] {
            if lower_equal(word, name) { return 6; }
        }
    }
    let line = trim_end(s);
    if md_tag(line) == line.len { 7 } else { 0 }
}

fn md_html_end(s: const u8[:], kind: i64) -> bool {
    if kind == 1 {
        for c, i in s {
            if c != '<' { continue; }
            for tag in ["</pre>", "</script>", "</style>", "</textarea>"] {
                if i+tag.len <= s.len && lower_equal(s[i..i+tag.len], tag) { return true; }
            }
        }
    }
    if kind == 2 { return find(s, "-->") >= 0; }
    if kind == 3 { return find(s, "?>") >= 0; }
    if kind == 4 { return find(s, ">") >= 0; }
    if kind == 5 { return find(s, "]]>") >= 0; }
    false
}

fn md_html(plan: MarkdownBlocks&, body: const u8[:], first: MdLine, need: i64, kind: i64) -> i64 {
    let offset = plan.source.len;
    var row = first;
    var p = row.next;
    var mode = 0;
    while true {
        let raw = body[row.base..row.end];
        let start = plan.source.len;
        md_strip(plan.source, body, row, need);
        // Pulldown emits the first line's indentation separately. The
        // remaining lines include any spaces beyond the container prefix.
        let part = if row.end == first.end { plan.source.len-(row.end-row.content) } else { start };
        let open = starts_with(plan.source[part..], "<code ") || starts_with(plan.source[part..], "<code>");
        // A CRLF or the end of the text leaves the tag alone in its event.
        if open || (plan.source[part..] == "</code>" && row.next != row.end+1) {
            mode = if open { 1 } else { -1 };
            plan.source.pop_n(plan.source.len-part);
            if row.next == row.end+2 { plan.source.push('\n'); }
        } else if row.next > row.end { plan.source.push('\n'); }
        p = row.next;
        if p == body.len || md_html_end(raw, kind) { break; }
        row = md_line(plan, body, p, first.quote);
        if row.quote < first.quote || row.indent < need || (kind >= 6 && row.content == row.end) { break; }
    }
    plan.events.push(BlockEvent { kind: BlockKind.Html, first: offset, past: plan.source.len, value: mode,
                                  depth: plan.stack.len, .. });
    p
}

fn md_code(plan: MarkdownBlocks&, body: const u8[:], first: MdLine, need: i64, count: i64) -> i64 {
    let fenced = count > 0;
    let offset = plan.source.len;
    var p = first.next;
    var any = false;
    var tag = 0;
    if fenced {
        let language = trim(body[first.content+count..first.end]);
        tag = language.len;
        plan.source.append(language);
    } else {
        md_strip(plan.source, body, first, need+4, true);
        any = true;
    }
    var past = plan.source.len;
    // Leave trailing blank rows for the list parser. An intervening
    // blank between two lines of indented code still belongs to the code.
    var consumed = p;
    while p < body.len {
        let row = md_line(plan, body, p, first.quote);
        if row.quote < first.quote { break; }
        let empty = row.content == row.end;
        if !empty && (row.depth < plan.stack.len || row.indent < need) { break; }
        // At EOF the fence scanner consumes up to three spaces while
        // looking for a closing marker on the last unterminated line.
        if fenced && empty && row.next == row.end && row.indent < need+4 { p = row.next; break; }
        if fenced {
            let marker = trim_end(body[row.content..row.end]);
            if row.indent < need+4 && marker.len >= count && marker[0] == body[first.content] {
                var close = true;
                for ch in marker { if ch != marker[0] { close = false; break; } }
                if close { p = row.next; break; }
            }
        } else if !empty && row.indent < need+4 { break; }
        if any { plan.source.push('\n'); }
        md_strip(plan.source, body, row, if fenced { first.indent } else { need+4 }, true);
        any = true;
        p = row.next;
        if fenced || !empty { past = plan.source.len; consumed = p; }
    }
    plan.source.pop_n(plan.source.len-past);
    plan.events.push(BlockEvent { kind: BlockKind.Code, first: offset, past: past,
                                  value: if any { tag } else { -1 }, depth: plan.stack.len, .. });
    if fenced { p } else { consumed }
}

fn md_finish_paragraph(plan: MarkdownBlocks&, level: i64 = 0) {
    if plan.paragraph < 0 { return; }
    var end = plan.source.len;
    while end > plan.paragraph && is_space(plan.source[end-1]) { end -= 1; }
    let depth = plan.stack.len;
    let list = if depth > 0 && plan.lists[plan.stack[depth-1]].quote >= plan.quote {
        plan.stack[depth-1]
    } else { -1 };
    plan.events.push(BlockEvent { kind: if level > 0 { BlockKind.Heading } else { BlockKind.Paragraph },
                                  first: plan.paragraph, past: end, value: level, list: list, depth: depth });
    plan.paragraph = -1;
}

fn md_end_lists(plan: MarkdownBlocks&, depth: i64) {
    while plan.stack.len > depth {
        plan.stack.pop_n(1);
        plan.events.push(BlockEvent { kind: BlockKind.ItemEnd, .. });
        plan.events.push(BlockEvent { kind: BlockKind.ListEnd, depth: plan.stack.len, .. });
    }
}

fn md_begin_item(plan: MarkdownBlocks&, body: const u8[:], row: MdLine&, width: i64, n: i64,
                 sibling: bool) -> i64 {
    let end = row.content+width;
    let start, absolute = md_indent(body, end, row.end, row.indent+width+row.tab_offset);
    let col = absolute-row.tab_offset;
    let empty = trim_start(body[start..row.end]).len == 0;
    let need = if empty || col > row.indent+width+4 { row.indent+width+1 } else { col };
    if sibling {
        plan.events.push(BlockEvent { kind: BlockKind.ItemEnd, .. });
    } else {
        plan.stack.push(plan.lists.len);
        plan.lists.push(MdList { marker: body[end-1], next: n, quote: row.quote, indent: need, .. });
        plan.events.push(BlockEvent { kind: BlockKind.ListStart, depth: plan.stack.len, .. });
    }
    let id = plan.stack[plan.stack.len-1];
    let ordinal = plan.lists[id].next;
    plan.events.push(BlockEvent { kind: BlockKind.Item, value: ordinal, depth: plan.stack.len, .. });
    if ordinal >= 0 { plan.lists[id].next += 1; }
    plan.lists[id].indent = need;
    plan.lists[id].empty = empty;
    row.base = end;
    row.content = if empty { row.end } else { start };
    row.extra = row.indent+width;
    row.indent = col;
    need
}

// A paragraph can continue lazily without repeating all list and quote
// markers. The same interruption rules apply while reading definitions.
fn md_interrupt(s: const u8[:], current: bool, marker: bool, width: i64, number: i64) -> bool {
    if starts_with(s, ">") || md_heading(s) > 0 || md_fence_width(s) > 0 || md_rule(s) { return true; }
    if marker && (!current || (trim_start(s[width..]).len > 0 && (number < 0 || number == 1))) { return true; }
    let html = md_html_start(s);
    html > 0 && html != 7
}

enum DefinitionPart { Label, Destination, Title, Continuation }

fn md_next_definition_line(plan: const MarkdownBlocks&, body: const u8[:], at: i64, quote: i64,
                           part: DefinitionPart) -> MdLine, bool {
    let row = md_line(plan, body, at, quote);
    if row.content == row.end { return row, false; }
    let need = if row.depth > 0 { plan.lists[plan.stack[row.depth-1]].indent } else { 0 };
    if row.indent >= need+4 { return row, true; }
    let current = row.depth == plan.stack.len && row.quote == quote;
    let s = body[row.content..row.end];
    let width, number = md_item(s);
    if md_interrupt(s, current, width > 0, width, number) { return row, false; }
    // A setext underline interrupts a link destination or title, and
    // interrupts a label only while still inside the original container.
    if part != DefinitionPart.Continuation && (part != DefinitionPart.Label || current) &&
       md_setext(trim_end(s)) != 0 { return row, false; }
    return row, true;
}

// A malformed title on a *separate* line leaves a valid destination.
// Scan each candidate line once without copying the URL or title text.
fn md_definition_target(plan: const MarkdownBlocks&, body: const u8[:], first: MdLine, at: i64,
                        quote: i64) -> i64 {
    var row = first;
    var p = md_skip_space(body[..row.end], at);
    if p == row.end {
        let next, ok = md_next_definition_line(plan, body, row.next, quote, DefinitionPart.Destination);
        if !ok { return -1; }
        row = next;
        p = md_skip_space(body[..row.end], row.content);
    }
    let dest = md_destination(body[..row.end], p);
    if dest <= p { return -1; }
    p = md_skip_space(body[..row.end], dest);
    var fallback = -1;
    if p == row.end {
        fallback = row.next;
        let next, ok = md_next_definition_line(plan, body, row.next, quote, DefinitionPart.Title);
        if !ok { return fallback; }
        row = next;
        p = md_skip_space(body[..row.end], row.content);
        if p == row.end { return fallback; }
    } else if p == dest { return -1; }
    let closing = md_title_delimiter(body[p]);
    if closing == 0 { return fallback; }
    p++;
    while true {
        let close = md_title_line(body[..row.end], p, closing);
        if close < 0 { return fallback; }
        if close < row.end {
            if md_skip_space(body[..row.end], close+1) == row.end { return row.next; }
            return fallback;
        }
        let next, ok = md_next_definition_line(plan, body, row.next, quote, DefinitionPart.Title);
        if !ok { return fallback; }
        row = next;
        p = row.content;
    }
    fallback
}

fn md_definition(plan: MarkdownBlocks&, body: const u8[:], first: MdLine, quote: i64) -> i64 {
    var row = first;
    var at = row.content+1;
    var label: u8[>..] = [];
    var size = 0;
    while true {
        let close = md_label_line(body[..row.end], at, size);
        if close < 0 { return -1; }
        label.append(body[at..close]);
        if close < row.end {
            if close+1 == row.end || body[close+1] != ':' || trim_start(label).len == 0 { return -1; }
            let past = md_definition_target(plan, body, row, close+2, quote);
            if past < 0 { return -1; }
            let start = plan.source.len;
            plan.source.append(label);
            plan.events.push(BlockEvent { kind: BlockKind.Definition, first: start, past: plan.source.len, .. });
            return past;
        }
        let next, ok = md_next_definition_line(plan, body, row.next, quote, DefinitionPart.Label);
        if !ok { return -1; }
        size += next.content-row.end;
        if size >= 1000 { return -1; }
        row = next;
        at = row.content;
        label.push('\n');
    }
    -1
}

fn md_start_paragraph(plan: MarkdownBlocks&, body: const u8[:], first: MdLine) -> i64 {
    var row = first;
    while row.content < row.end && body[row.content] == '[' {
        let past = md_definition(plan, body, row, first.quote);
        if past < 0 { break; }
        let next, ok = md_next_definition_line(plan, body, past, first.quote, DefinitionPart.Continuation);
        if !ok { return past; }
        row = next;
    }
    plan.paragraph = plan.source.len;
    plan.quote = first.quote;
    plan.source.append(body[row.content..row.end]);
    row.next
}

// Preserve paragraphs across soft breaks. Inline parsing will strip
// surrounding whitespace from ordinary breaks and keep it in code spans.
fn md_blocks(plan: MarkdownBlocks&, body: const u8[:]) {
    var p = 0;
    var blank = false;
    while p < body.len {
        let after_return = p > 1 && body[p-2] == '\r';
        var row = md_line(plan, body, p);
        p = row.next;
        if row.content == row.end || (plan.paragraph < 0 && trim_start(body[row.content..row.end]).len == 0) {
            md_finish_paragraph(plan);
            // A blank inside a nested quote separates its paragraphs,
            // not the surrounding list items.
            blank = plan.stack.len == 0 || row.quote <= plan.lists[plan.stack[plan.stack.len-1]].quote;
            continue;
        }
        var depth = row.depth;
        if depth > 0 && blank && plan.lists[plan.stack[depth-1]].empty { depth -= 1; }
        var need = if depth > 0 { plan.lists[plan.stack[depth-1]].indent } else { 0 };
        let s = body[row.content..row.end];
        let valid = row.indent < need+4;
        let width, number = md_item(s);
        let marker = valid && width > 0 && !md_rule(s);
        if plan.paragraph >= 0 {
            let setext = if valid && depth == plan.stack.len && row.quote == plan.quote { md_setext(trim_end(s)) }
                         else { 0 };
            if setext > 0 {
                md_finish_paragraph(plan, setext);
                continue;
            }
            let current = depth == plan.stack.len && row.quote == plan.quote;
            if row.quote <= plan.quote && (!valid || !md_interrupt(s, current, marker, width, number)) {
                if after_return { plan.returns.push(plan.source.len); }
                plan.source.push('\n');
                md_strip(plan.source, body, row, need);
                continue;
            }
            md_finish_paragraph(plan);
        }
        let same = marker && depth < plan.stack.len &&
                   plan.lists[plan.stack[depth]].quote == row.quote &&
                   plan.lists[plan.stack[depth]].marker == s[width-1];
        md_end_lists(plan, if same { depth+1 } else { depth });
        if plan.stack.len > 0 {
            let id = plan.stack[plan.stack.len-1];
            if blank { plan.lists[id].loose = true; }
            plan.lists[id].empty = false;
        }
        blank = false;
        var sibling = same;
        while row.indent < need+4 && (sibling || plan.stack.len < 64) {
            let line = body[row.content..row.end];
            if line.len == 0 || md_rule(line) { break; }
            if md_take_quote(body, row, need) { continue; }
            let size, ordinal = md_item(line);
            if size == 0 { break; }
            need = md_begin_item(plan, body, row, size, ordinal, sibling);
            sibling = false;
        }
        if trim_start(body[row.content..row.end]).len == 0 { continue; }
        let line = body[row.content..row.end];
        if row.indent >= need+4 { p = md_code(plan, body, row, need, 0); continue; }
        let fence = md_fence_width(line);
        if fence > 0 { p = md_code(plan, body, row, need, fence); continue; }
        let html = md_html_start(line);
        if html > 0 { p = md_html(plan, body, row, need, html); continue; }
        if md_rule(line) {
            plan.events.push(BlockEvent { kind: BlockKind.Rule, depth: plan.stack.len, .. });
            continue;
        }
        let level = md_heading(line);
        if level > 0 {
            // The opening hashes accept ASCII whitespace. Only literal
            // spaces can surround the optional closing sequence.
            let title = trim_start(line[level..]);
            var end = title.len;
            while end > 0 && title[end-1] == ' ' { end--; }
            var tail = end;
            while tail > 0 && title[tail-1] == '#' { tail--; }
            if tail > 0 && title[tail-1] != ' ' { tail = end; }
            while tail > 0 && title[tail-1] == ' ' { tail--; }
            let first = plan.source.len;
            plan.source.append(title[..tail]);
            plan.events.push(BlockEvent { kind: BlockKind.Heading, first: first, past: plan.source.len,
                                          value: level, depth: plan.stack.len, open_heading: tail == end, .. });
            continue;
        }
        p = md_start_paragraph(plan, body, row);
    }
    md_finish_paragraph(plan);
    md_end_lists(plan, 0);
}
