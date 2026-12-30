// helix-vcs/src/git.rs asks gix for the worktree form of a committed
// blob, including in an untrusted repository. Apply the built-in transforms
// locally, in order, without starting a repository-supplied filter program.
namespace vcs;

import std;
import platform.linux;
import view.encoding;
import core.chars;

let ATTRIBUTES: const u8[:] =
    "check-attr\x00-z\x00crlf\x00ident\x00filter\x00eol\x00text\x00working-tree-encoding\x00--\x00";
let EOL_CONFIG: const u8[:] = "config\x00-z\x00--get-regexp\x00^core\\.(autocrlf|eol)$";

enum Text { Default, Auto, Enabled, Binary, Input }

struct Attributes {
    text: Text = Text.Default, eol: i64 = -1,
    ident: bool = false, filter: bool = false,
    charset: u8[..128] = [], has_charset: bool = false,
}

fn text_attr(field: const u8[:]) -> Text {
    if field == "unset" { return Text.Binary; }
    if field == "set" { return Text.Enabled; }
    if field == "auto" { return Text.Auto; }
    if field == "input" { return Text.Input; }
    Text.Default
}

fn attributes(result: const u8[:]) -> Attributes {
    var attr = Attributes {};
    let fields = split(result, 0);
    if fields.len < 18 { return attr; }
    attr.text = text_attr(fields[14]);
    if attr.text == Text.Default { attr.text = text_attr(fields[2]); }
    let ending = fields[11];
    if attr.text == Text.Binary || ending == "lf" { attr.eol = 0; }
    else if ending == "crlf" { attr.eol = 1; }
    else if attr.text == Text.Input { attr.eol = 0; }
    attr.ident = fields[5] != "unset" && fields[5] != "unspecified";
    attr.filter = fields[8] != "unset" && fields[8] != "unspecified" && fields[8] != "set";
    attr.has_charset = fields[17] != "unspecified";
    if attr.has_charset { attr.charset.append(fields[17][..min(fields[17].len, attr.charset.cap)]); }
    attr
}

// gix_config::Boolean accepts case-insensitive names and any nonzero
// signed decimal integer. The separate "input" mode only cleans on check-in.
fn autocrlf_enabled(value: const u8[:]) -> bool {
    if value.len <= 4 {
        var name: u8[..4] = [];
        name.append(value);
        to_lower(name);
        if name == "true" || name == "yes" || name == "on" { return true; }
    }
    let number,valid = parse_int(value);
    return valid && number != 0;
}

fn use_crlf(attr: const Attributes&, config: const u8[:]) -> bool {
    if attr.eol >= 0 { return attr.eol == 1; }
    var mode = config[..0];
    var ending = config[..0];
    for entry in split(config, 0) {
        let key, value, valid = split_once(entry, '\n');
        if !valid { continue; }
        if key == "core.autocrlf" { mode = value; }
        if key == "core.eol" { ending = value; }
    }
    if autocrlf_enabled(mode) { return true; }
    if mode == "input" { return false; }
    attr.text != Text.Default && ending == "crlf"
}

// Auto text detection avoids changing existing CRLF content, binary data
// and files containing lone CR bytes. Explicit text attributes override it.
fn convert_to_crlf(data: const u8[:], automatic: bool = true) -> bool {
    var printable = 0;
    var controls = 0;
    var lf = false;
    for c, i in data {
        if c == '\n' {
            if i == 0 || data[i - 1] != '\r' {
                if !automatic { return true; }
                lf = true;
            }
        } else if automatic {
            if c == '\r' || c == 0 { return false; }
            if c == 127 || (c < 32 && c != 8 && c != '\t' && c != 27 && c != 12) { controls++; }
            else { printable++; }
        }
    }
    lf && controls <= (printable >> 7)
}

fn convert_lines(data: const u8[:], out: u8[>..]&) -> bool {
    var space = unix::document_limit() - data.len - out.len;
    if space < 0 { return false; }
    var start = 0;
    for c, i in data {
        if c == '\n' && (i == 0 || data[i - 1] != '\r') {
            if space == 0 { return false; }
            space--;
            out.append(data[start..i]);
            out.push('\r');
            start = i;
        }
    }
    out.append(data[start..]);
    true
}

fn expand_ident(data: const u8[:], oid: const u8[:], out: u8[>..]&) -> bool {
    var space = unix::document_limit() - data.len - out.len;
    if space < 0 { return false; }
    var start = 0;
    loop {
        let offset = find(data[start..], "$Id$");
        if offset < 0 { break; }
        // "$Id$" grows by the object ID and two punctuation bytes.
        space -= oid.len + 2;
        if space < 0 { return false; }
        format(out, data[start..start + offset], "$Id: ", oid, "$");
        start += offset + 4;
    }
    out.append(data[start..]);
    true
}

// An existing document fixes the decoding of its Git baseline. A blob
// with malformed UTF-8 still has a visible diff, using the same maximal
// subpart replacement as the editor's decoding reader.
fn decode_base(data: const u8[:], preferred: const u8[:], out: u8[>..]&) -> bool {
    var name: u8[>..] = [];
    var bom = false;
    return encoding::decode(data, preferred, out, name, bom);
}

fn unknown_encoding(label: const u8[:], err: u8[>..]&) {
    if label == "set" || label == "unset" {
        err.append("Encodings must be names, like UTF-16, and cannot be booleans.");
    } else {
        err.append("The encoding named '");
        let _ = encoding::append_lossy_checked(label[..min(label.len,128)], err);
        err.append("' isn't available");
    }
}

fn worktree(attr: const Attributes&, config: const u8[:], oid: const u8[:], data: const u8[:],
            out: u8[>..]&) -> bool {
    var ignored: u8[>..] = [];
    return worktree_checked(attr,config,oid,data,out,ignored);
}

fn worktree_checked(attr: const Attributes&, config: const u8[:], oid: const u8[:], data: const u8[:],
                    out: u8[>..]&, err: u8[>..]&) -> bool {
    var expanded: u8[>..] = [];
    if attr.ident && !expand_ident(data, oid, expanded) { return false; }
    let input = if attr.ident { expanded[..] } else { data };
    let auto = attr.text == Text.Auto || (attr.text == Text.Default && attr.eol < 0);
    let convert = use_crlf(attr, config) && convert_to_crlf(input, auto);
    var normalized: u8[>..] = [];
    if convert && !convert_lines(input, normalized) { return false; }
    let text = if convert { normalized[..] } else { input };
    if attr.has_charset {
        let codec = encoding::for_label(attr.charset);
        if codec.len == 0 {
            unknown_encoding(attr.charset, err);
            return false;
        }
        // gix bypasses an explicit UTF-8 label. Other encoders consume the
        // text after ident expansion and line conversion, so error offsets
        // refer to the transformed bytes, including any inserted CRs.
        if !encoding::utf8(codec) {
            let at = hx::valid_bytes(text);
            if at < text.len {
                let size,incomplete = encoding::invalid_unit(text,at);
                err.append("Input was not UTF-8 encoded: ");
                if incomplete { format(err,"incomplete utf-8 byte sequence from index ",at); }
                else { format(err,"invalid utf-8 sequence of ",size," bytes from index ",at); }
                return false;
            }
            // UTF-16 labels emit UTF-8 in encoding_rs.
            if !starts_with(codec,"UTF-16") {
                let first = out.len;
                var unmapped = -1;
                if encoding::encode_checked(text,codec,out,false,unmapped) { return true; }
                out.pop_n(out.len-first);
                if unmapped >= 0 {
                    err.append("The character '");
                    push_utf8(err,unmapped);
                    format(err,"' could not be mapped to the ",codec);
                }
                return false;
            }
        }
    }
    if text.len > unix::document_limit() - out.len { return false; }
    out.append(text);
    true
}
