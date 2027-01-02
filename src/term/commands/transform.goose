// helix-term/src/commands/{typed.rs, ...} -- data transformations.
namespace editor;
import std;
import stdx.bytes;
import binary;
import stdx.debug;
import core.chars;
import core.case_conversion;
import core.command_line;
import core.graphemes;
import core.increment;
import core.wrap;
import core.line_ending;
import core.selection;
import core.transaction;
import view.document;
import platform.linux;
import view.editor;
import view.encoding;
import view.multibyte;
import view.transcode;
import term.commands.options;

fn increment(e: Editor&, sign: i64) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e, false);
    var amount = count(e)*sign;
    for r in e.ranges {
        let start = hx::lo(r)+t.offset;
        let a = t.data.len;
        let changed, fits = hx::increment_bounded(hx::fragment(active_text(e), r), amount, t.data, t.budget.bytes);
        if !fits { t.failure = hx::EditFailure.Document; break; }
        if changed {
            hx::change_from(t, hx::lo(r), hx::hi(r), a);
            if t.failure != hx::EditFailure.None { break; }
        }
        t.selection.push(hx::range(start, hx::hi(r)+t.offset));
        if e.register == '#' { amount += sign; }
    }
    if (t.failure != hx::EditFailure.None || t.edits.len > 0) && apply(e, t) && e.mode == Mode.Select {
        e.mode = Mode.Normal;
    }
}

// A key to sort by: eight of its bytes in an integer, which decide most
// comparisons, and the index of the selection.
struct SortKey { head: u64, index: i64 }

// How many bytes all keys have in common at their start.
fn common_start(text: const u8[:], keys: const hx::Range[:]) -> i64 {
    var common = hx::fragment(text, keys[0]);
    for r in keys { common = common[..bytes::equal_prefix(common, hx::fragment(text, r))]; }
    common.len
}

fn sort_head(key: const u8[:]) -> u64 {
    if key.len >= 8 { return binary::u64be(key, 0); }
    var head: u64 = 0;
    for byte, i in key { head |= (byte as u64) << (56 - i * 8); }
    head
}

fn sorted_keys(text: const u8[:], keys: const hx::Range[:], reverse: bool, out: SortKey[>..]&) {
    let common = common_start(text, keys);
    for r, i in keys { out.push(SortKey { head: sort_head(hx::fragment(text, r)[common..]), index: i }); }
    sort(out) { a, b =>
        if a.head != b.head { (a.head < b.head) != reverse }
        else {
            let order = compare(hx::fragment(text, keys[a.index]), hx::fragment(text, keys[b.index]));
            if order == 0 { a.index < b.index } else { (order < 0) != reverse }
        }
    };
}

fn sort_selections(e: Editor&, insensitive: bool, reverse: bool) {
    if e.ranges.len < 2 {
        fail(e, "'sort': Sorting requires multiple selections. Hint: split selection first");
        return;
    }
    var order: SortKey[>..] = [];
    // Sort references to the original slices or their full lowercase
    // mappings. Equal keys retain selection order in either direction.
    if insensitive {
        var lowered: u8[>..] = [];
        var keys: hx::Range[>..] = [];
        let limit = unix::document_limit();
        for r in e.ranges {
            let start = lowered.len;
            if !hx::case_bounded(hx::fragment(active_text(e), r), hx::LetterCase.Lower, lowered, limit) {
                fail(e, "Sort keys exceed the size limit for this build");
                return;
            }
            keys.push(hx::range(start, lowered.len));
        }
        sorted_keys(lowered, keys, reverse, order);
    } else { sorted_keys(active_text(e), e.ranges, reverse, order); }
    var t = hx::Transaction {};
    for r, i in e.ranges { hx::change(t, hx::lo(r), hx::hi(r), hx::fragment(active_text(e), e.ranges[order[i].index])); }
    let _ = apply(e, t);
}

fn indent_style(e: Editor&, arg: const u8[:], specified: bool) {
    var label: u8[>..] = [];
    label.append(arg);
    to_lower(label);
    let n, ok = parse_int(arg);
    let doc .= e.docs[e.doc];
    if !specified {
        if doc.indent == 0 { message(e, "tabs"); }
        else { format(e.status, doc.indent, if doc.indent == 1 { " space" } else { " spaces" }); }
    } else if starts_with("tabs", label) || arg == "0" { doc.indent = 0; }
    else if ok && n >= 1 && n <= 16 { doc.indent = n; }
    else { command_error(e, "indent-style", "invalid indent style"); }
}

// Empty lines can be adjacent. Emit a single replacement for each
// contiguous run, just as a prepared change set would.
fn convert_endings(t: hx::Transaction&, start: i64, end: i64, count: i64, newline: const u8[:]) {
    if count == 0 || !hx::edit_fits(t, count*newline.len) { return; }
    let a = t.data.len;
    hx::repeat_bytes(t.data, newline, count);
    hx::change_from(t, start, end, a);
}

fn line_ending(e: Editor&, arg: const u8[:], specified: bool) {
    if !specified { message(e, if e.docs[e.doc].crlf { "crlf" } else { "line feed" }); return; }
    var label: u8[>..] = [];
    label.append(arg);
    to_lower(label);
    if !starts_with(label, "lf") && !starts_with(label, "crlf") { command_error(e, "line-ending", "invalid line ending"); return; }
    let crlf = starts_with(label, "crlf");
    let newline = if crlf { "\r\n" } else { "\n" };
    var t = hx::Transaction {};
    t.budget = edit_budget(e, false);
    var first = -1;
    var past = -1;
    var count = 0;
    for b, i in active_text(e) {
        if b != '\n' { continue; }
        let start = if i > 0 && active_text(e)[i-1] == '\r' { i-1 } else { i };
        if active_text(e)[start..i+1] == newline { continue; }
        if start != past {
            convert_endings(t, first, past, count, newline);
            if t.failure != hx::EditFailure.None { break; }
            first = start;
            count = 0;
        }
        past = i+1;
        count += 1;
    }
    convert_endings(t, first, past, count, newline);
    if apply(e, t) { e.docs[e.doc].crlf = crlf; }
    // Unlike other edits this one leaves the scroll position alone.
    e.follow = false;
}

fn character_info(e: Editor&) {
    let start = cursor(e);
    let end = hx::next_grapheme(active_text(e), start);
    if start == end { return; }
    var description: u8[>..] = [];
    var unicode: u8[>..] = [];
    var hex: u8[>..] = [];
    var encoded: u8[>..] = [];
    let enc = e.docs[e.doc].encoding;
    // encoding_rs uses UTF-8 for UTF-16 and replacement in the generic
    // character inspector. The document writer has its own UTF-16 path.
    let utf8 = encoding::utf8(enc);
    let fallback_utf8 = encoding::utf16_order(enc) != 0 || enc == "replacement";
    let ascii_compatible = !fallback_utf8 && enc != "ISO-2022-JP";
    let limit = unix::document_limit();
    // One grapheme can contain millions of combining marks. For UTF-8
    // the description and hexadecimal bytes alone use four bytes per
    // source byte, before code points and separators are included.
    if utf8 && 4*(end-start) > limit {
        command_error(e, "character-info", "description exceeds the size limit for this build");
        return;
    }
    description.push('"');
    var p = start;
    while p < end {
        let ch, q = hx::decode_char(active_text(e), p);
        if ch == 0 { description.append("\\0"); }
        else if ch == '\t' { description.append("\\t"); }
        else if ch == '\n' { description.append("\\n"); }
        else if ch == '\r' { description.append("\\r"); }
        else { push_utf8(description, ch); }
        if utf8 {
            if p > start { unicode.push(' '); }
            unicode.append("U+");
            format_int(unicode, ch, 16, 4, '0');
        }
        if p > start { hex.append(" +"); }
        encoded.clear();
        if utf8 || fallback_utf8 { encoded.append(active_text(e)[p..q]); }
        else if !encoding::encode(active_text(e)[p..q], enc, false, encoded) {
            var err: u8[>..] = [];
            let unmappable = if enc == "ISO-2022-JP" && encoding::iso_control(ch) { 0xfffd } else { ch };
            debug::character(err, unmappable);
            format(err, " cannot be mapped to ", enc);
            command_error(e, "character-info", err);
            return;
        }
        for b in encoded { hex.push(' '); format_int(hex, b, 16, 2, '0'); }
        let overhead = if utf8 { 8 } else { 5 };
        if description.len+unicode.len+hex.len+overhead > limit {
            command_error(e, "character-info", "description exceeds the size limit for this build");
            return;
        }
        p = q;
    }
    description.push('"');
    if utf8 { format(description, " (", unicode, ")"); }
    if ascii_compatible && end == start+1 { format(description, " Dec ", active_text(e)[start] as i64); }
    format(description, " Hex", hex);
    message(e, description);
}

fn reflow(e: Editor&, arg: const u8[:], specified: bool) {
    var width = e.docs[e.doc].text_width;
    if width < 0 { width = e.config.text_width; }
    if specified {
        let n, err = cmdline::unsigned_number(arg);
        if err.len > 0 { command_error(e, "reflow", err); return; }
        width = n;
    }
    var t = hx::Transaction {};
    t.budget = edit_budget(e, false);
    for r in e.ranges {
        let a = t.data.len;
        if !hx::reflow_bounded(hx::fragment(active_text(e), r), width, t.data, t.budget.bytes) {
            command_error(e, "reflow", "result exceeds the size limit for this build");
            return;
        }
        hx::change_from(t, hx::lo(r), hx::hi(r), a);
        if t.failure != hx::EditFailure.None { break; }
    }
    let _ = apply(e, t);
}
