// Port of helix-term/src/ui/lsp/signature_help.rs. Keep the signature
// and its docs separate to highlight parameter byte ranges without
// interpreting Markdown delimiters inside the raw language signature.
namespace tui;
import std;
import term.ui.popup;

fn signature_help(f: Frame&, body: const u8[:], language: const u8[:],
                  active_start: i64 = -1, active_end: i64 = -1, index: i64 = 0,
                  count: i64 = 1, half_pages: i64 = 0) {
    if body.len == 0 { return; }
    let limit,draw = popup_limits(f,true,popup_border());
    if area(limit) == 0 { return; }
    let padding = if limit.width > 2 && limit.height > 2 { 1 } else { 0 };
    let maximum = limit.width - 2*padding;
    let separator = find(body,"\n\n");
    let label = if separator < 0 { body } else { body[..separator] };
    var sig = Markdown {};
    var code = FencedCode { first: 0, past: label.len, .. };
    if language.len <= code.language.cap { code.language.append(language); }
    append_markdown(sig,label,code_base(f.theme,code));
    if code.language.len > 0 {
        sig.code.push(code);
        highlight_markdown(f,sig);
    }
    if active_start >= 0 && active_end > active_start && active_end <= label.len {
        sig.spans.push(Highlight { start: active_start, end: active_end,
                                  style: get_style(f.theme,"ui.selection"), order: 0x7fffffff });
        sort(sig.spans) { a,b => a.start < b.start };
    }
    var doc = Markdown {};
    var label_rows: TextLine[>..] = [];
    var doc_rows: TextLine[>..] = [];
    let label_width = wrap_text(label,maximum,false,label_rows);
    let doc_width = if separator < 0 { 0 }
                    else { layout_markdown(f,doc,body[separator+2..],maximum,doc_rows) };
    var counter: u8[..64] = "";
    if count > 1 { format(counter,"(",index+1,"/",count,")"); }
    let extra = if count > 1 { counter.len+1 } else { 0 };
    let width = clamp(max(label_width,doc_width)+extra,1,maximum);
    if width < maximum {
        let _ = wrap_text(label,width,false,label_rows);
        let _ = wrap_text(doc.text,width,false,doc_rows);
    }
    let divider = if doc_rows.len > 0 { 1 } else { 0 };
    let height = label_rows.len + divider + doc_rows.len;
    let style = popup_style(f);
    let a = popup_panel(f,width+2*padding,height+2*padding,true,draw,style,PopupKind.Signature);
    if area(a) == 0 { return; }
    let viewport = inner(a,Margin { horizontal: padding, vertical: padding });
    let offset = popup_scroll(f,height+2*padding,a.height,half_pages);
    if offset == 0 && viewport.width >= extra && count > 1 && viewport.height > 0 {
        let _ = set_string(f,right(viewport)-extra,viewport.y,counter,counter.len,style);
    }
    paragraph(f,viewport,label,label_rows,offset,style,sig.spans);
    if divider > 0 {
        let at = label_rows.len - offset;
        if at >= 0 && at < viewport.height {
            horizontal_rule(f,viewport.x,viewport.y+at,viewport.width,style);
        }
        let contents = clip_top(viewport,max(0,at+1));
        paragraph(f,contents,doc.text,doc_rows,max(0,-at-1),style,doc.spans);
    }
    scrollbar(f,a,height+2*padding,offset,style,draw,draw);
}
