// Port of helix-term/src/ui/lsp/signature_help.rs. Keep the signature
// and its docs separate to highlight parameter byte ranges without
// interpreting Markdown delimiters inside the raw language signature.
namespace tui;
import std;
import term.ui.popup;

// Larger pages are laid out again for every frame.
const MAX_PAGE_BYTES = 4*1024*1024;

fn signature_layout(f: Frame&, body: const u8[:], language: const u8[:], key: SignatureKey,
                    sig: Markdown&, doc: Markdown&, label_rows: TextLine[>..]&,
                    doc_rows: TextLine[>..]&) -> i64 {
    ensure_syntax_generation(f);
    {
        let cached .= f.signature;
        if cached.key == key && cached.source_len == body.len &&
           cached.bytes.len >= body.len+language.len && cached.bytes[..body.len] == body &&
           cached.bytes[body.len..body.len+language.len] == language {
            sig.text.append(cached.bytes[body.len+language.len..cached.label_end]);
            doc.text.append(cached.bytes[cached.label_end..]);
            sig.spans.append(f.signature_spans[..cached.label_spans]);
            doc.spans.append(f.signature_spans[cached.label_spans..]);
            label_rows.append(f.signature_rows[..cached.label_rows]);
            doc_rows.append(f.signature_rows[cached.label_rows..]);
            return cached.width;
        }
    }
    let separator = if key.label_len < 0 { find(body, "\n\n") } else { key.label_len };
    let label = if separator < 0 { body } else { body[..separator] };
    markdown_code(sig, f.theme, label, language);
    highlight_markdown(f, sig);
    if key.active_start >= 0 && key.active_end > key.active_start && key.active_end <= label.len {
        sig.spans.push(Highlight { start: code_offset(sig.tabs, key.active_start, 3),
                                  end: code_offset(sig.tabs, key.active_end, 3),
                                  style: get_style(f.theme, "ui.selection"), order: 0x7fffffff });
        sort(sig.spans) { a, b => a.start < b.start };
    }
    if separator >= 0 && separator < body.len { render_markdown(f, doc, body[separator+2..]); }
    // Both sections use Paragraph::required_size. Use their actual wrapped
    // widths, then reflow once more to fit the chosen popup rectangle.
    let label_width = wrap_text(sig.text, key.maximum, false, label_rows);
    let doc_width = markdown_rows(doc.text, key.maximum, doc_rows);
    let width = clamp(max(label_width, doc_width)+key.index_width, 1, key.maximum);
    if width < key.maximum {
        let _ = wrap_text(sig.text, width, false, label_rows);
        let _ = markdown_rows(doc.text, width, doc_rows);
    }
    if doc.text.len == 0 && doc.measured_rows > 0 { doc_rows.push(TextLine { start: 0, end: 0, .. }); }
    let size = body.len + language.len + sig.text.len + doc.text.len + bytes_of(sig.spans).len +
               bytes_of(doc.spans).len + bytes_of(label_rows).len + bytes_of(doc_rows).len;
    if size <= MAX_PAGE_BYTES && !sig.unfinished && !doc.unfinished {
        let saved .= f.signature;
        saved.key = key;
        saved.width = width;
        saved.source_len = body.len;
        saved.label_end = body.len+language.len+sig.text.len;
        saved.label_spans = sig.spans.len;
        saved.label_rows = label_rows.len;
        saved.bytes.clear();
        saved.bytes.append(body);
        saved.bytes.append(language);
        saved.bytes.append(sig.text);
        saved.bytes.append(doc.text);
        f.signature_spans.clear();
        f.signature_spans.append(sig.spans);
        f.signature_spans.append(doc.spans);
        f.signature_rows.clear();
        f.signature_rows.append(label_rows);
        f.signature_rows.append(doc_rows);
    }
    width
}

fn signature_help(f: Frame&, body: const u8[:], language: const u8[:],
                  active_start: i64 = -1, active_end: i64 = -1, index: i64 = 0,
                  count: i64 = 1, half_pages: i64 = 0, label_len: i64 = -1) {
    if body.len == 0 { return; }
    let limit, draw = popup_limits(f, true, popup_border());
    if area(limit) == 0 { return; }
    let maximum = max(0, limit.width-2);
    var sig = Markdown {};
    var doc = Markdown {};
    var label_rows: TextLine[>..] = [];
    var doc_rows: TextLine[>..] = [];
    var counter: u8[..64] = "";
    if count > 1 { format(counter, "(", index+1, "/", count, ")"); }
    let extra = if count > 1 { counter.len+1 } else { 0 };
    let key = SignatureKey { language_len: language.len, maximum: maximum, index_width: extra,
                             active_start: active_start, active_end: active_end, label_len: label_len };
    let width = if maximum == 0 { 0 } else { signature_layout(f, body, language, key, sig, doc, label_rows, doc_rows) };
    let divider = if doc_rows.len > 0 { 1 } else { 0 };
    let height = label_rows.len + divider + doc_rows.len + 2;
    let style = popup_style(f);
    let a = popup_panel(f, width+2, height, true, draw, style, PopupKind.Signature);
    if area(a) == 0 { return; }
    let viewport = inner(a, Margin { horizontal: 1, vertical: 1 });
    let offset = popup_scroll(f, height, a.height, half_pages);
    if offset == 0 && viewport.width > 1 && count > 1 && viewport.height > 0 {
        let _ = set_string(f, max(viewport.x, right(viewport)-extra), viewport.y, counter, viewport.width-1, style);
    }
    paragraph(f, viewport, sig.text, label_rows, offset, style, sig.spans);
    if divider > 0 {
        let at = label_rows.len - offset;
        if at >= 0 && at < viewport.height {
            horizontal_rule(f, viewport.x, viewport.y+at, viewport.width, style);
        }
        let contents = clip_top(viewport, max(0, at+1));
        paragraph(f, contents, doc.text, doc_rows, max(0, -at-1), style, doc.spans);
    }
    scrollbar(f, a, height, offset, style, draw, draw);
}
