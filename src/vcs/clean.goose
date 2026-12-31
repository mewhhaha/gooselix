// gix-filter check-in conversions for worktree rewrite candidates.
namespace vcs;

import std;
import stdx.path;
import stdx.fs;
import platform.linux;
import view.encoding;
import vcs.diff;
import vcs.rewrites;
import vcs.attributes;

let AUTO_TEXT: u8 = 3;
let FORCED_TEXT: u8 = 4;
let MOVE_ATTRIBUTES: const u8[:] =
    "check-attr\x00-z\x00--stdin\x00text\x00crlf\x00eol\x00ident\x00working-tree-encoding";

struct MoveFilter {
    mode: u8 = REGULAR,
    ident: bool = false,
    charset: u8 = 0,
    invalid_label: const u8[:] = "",
    roundtrip: bool = false,
}

struct MoveConfig {
    auto_crlf: bool = false,
    algorithm: diff::Algorithm = diff::Algorithm.Myers,
    check: u64[4] = [0;4],
    explicit: bool = false,
    invalid: bool = false, tracked_failure: bool = false, raw_status: bool = false,
}

// Use the first matching alias as a stable byte-sized key for each codec.
// Zero means raw UTF-8. An invalid attribute must not qualify as a rename.
fn charset_key(label: const u8[:]) -> u8 {
    let name = encoding::for_label(label);
    if encoding::utf8(name) { return 0; }
    for entry,i in encoding::LABELS {
        if entry.canonical == name { return (i+1) as u8; }
    }
    255
}

fn roundtrip_encodings(config: MoveConfig&, value: const u8[:]) {
    config.explicit = true;
    config.invalid = false;
    config.check = [0;4];
    var start = 0;
    for i in value.len+1 {
        if i < value.len && value[i] != ' ' && value[i] != ',' { continue; }
        let label = trim(value[start..i]);
        if label.len > 0 {
            let code = charset_key(label);
            if code == 255 { config.invalid = true; }
            if code != 0 && code != 255 { config.check[code>>6] |= (1 as u64) << (code&63); }
        }
        start = i+1;
    }
}

fn roundtrip_required(config: const MoveConfig&, code: u8) -> bool {
    if code == 0 || code == 255 { return false; }
    if !config.explicit { return encoding::LABELS[code-1].canonical == "Shift_JIS"; }
    (config.check[code>>6] & ((1 as u64) << (code&63))) != 0
}

// check-attr --stdin emits triples in query order. Consume only one
// destination at a time, keeping this independent of the total row count.
fn move_filter(attrs: const u8[:], at: i64&, name: const u8[:], config: const MoveConfig&) -> MoveFilter {
    var text = Text.Default;
    var eol = false;
    var result = MoveFilter {};
    for i in 5 {
        if at >= attrs.len { break; }
        var values: const u8[:][..3] = [];
        for part in 3 {
            let size = find(attrs[at..], "\x00");
            if size < 0 { at = attrs.len; return MoveFilter {}; }
            values.push(attrs[at..at + size]);
            at += size + 1;
        }
        if values[0] != name { at = attrs.len; return MoveFilter {}; }
        if values[1] == "text" || (values[1] == "crlf" && text == Text.Default) {
            text = text_attr(values[2]);
        }
        if values[1] == "eol" { eol = values[2] == "lf" || values[2] == "crlf"; }
        if values[1] == "ident" { result.ident = values[2] != "unset" && values[2] != "unspecified"; }
        if values[1] == "working-tree-encoding" && values[2] != "unspecified" {
            result.charset = charset_key(values[2]);
            if result.charset == 255 { result.invalid_label = values[2]; }
            result.roundtrip = roundtrip_required(config,result.charset);
        }
    }
    if text == Text.Auto { result.mode = AUTO_TEXT; }
    else if text != Text.Binary {
        if text == Text.Enabled || text == Text.Input || eol { result.mode = FORCED_TEXT; }
        else if config.auto_crlf { result.mode = AUTO_TEXT; }
    }
    result
}

fn clean_crlf(data: u8[>..]&, mode: u8) {
    if (mode != AUTO_TEXT && mode != FORCED_TEXT) || find(data, "\r\n") < 0 { return; }
    if mode == AUTO_TEXT {
        var printable = 0;
        var controls = 0;
        for c, i in data {
            if c == 0 || (c == '\r' && (i + 1 == data.len || data[i + 1] != '\n')) { return; }
            if c == '\r' || c == '\n' { continue; }
            if (c < 32 && c != '\t' && c != 8 && c != 12 && c != 27) || c == 127 { controls++; }
            else { printable++; }
        }
        if printable / 128 < controls { return; }
    }
    var cursor = 0;
    for c, i in data {
        if c == '\r' && i + 1 < data.len && data[i + 1] == '\n' { continue; }
        data[cursor] = c;
        cursor++;
    }
    data.pop_n(data.len - cursor);
}

// gix_filter::ident::undo accepts any expansion ending on the same line.
fn contract_ident(data: u8[>..]&) {
    var read = 0;
    var write = 0;
    var at = 0;
    while at < data.len {
        let start = find(data[at..], "$Id:");
        if start < 0 { break; }
        let first = at+start;
        at = first+4;
        while at < data.len && data[at] != '$' && data[at] != '\n' { at++; }
        if at == data.len { break; }
        at++;
        if data[at-1] != '$' { continue; }
        let n = first-read+3;
        if write != read { data[write..write+n].move_from(data[read..first+3]); }
        write += n;
        data[write] = '$';
        write++;
        read = at;
    }
    if read > 0 {
        data[write..write+data.len-read].move_from(data[read..]);
        data.pop_n(read-write);
    }
}

// Git's check-in order is decoding, end-of-line normalization, then ident.
// Strip only a matching UTF-16 BOM. An explicit UTF-8 label is a pass-through.
fn clean_candidate(data: u8[>..]&, filter: MoveFilter, limit: i64, err: u8[>..]&) -> bool {
    if filter.charset == 255 { unknown_encoding(filter.invalid_label, err); return false; }
    let mode = filter.mode;
    let ident = filter.ident;
    if filter.charset != 0 {
        let name = encoding::LABELS[filter.charset-1].canonical;
        var skip = 0;
        if (name == "UTF-16LE" && starts_with(data,"\xff\xfe")) ||
           (name == "UTF-16BE" && starts_with(data,"\xfe\xff")) { skip = 2; }
        var decoded: u8[>..] = [];
        if (name == "replacement" && data.len != 0) || !encoding::decode_text(data[skip..],name,decoded,false) {
            // A build limit is a reason to skip a candidate. Only report
            // malformed input when there is space for the decoded text.
            if data.len <= unix::document_limit()/3 {
                format(err,"The input was malformed and could not be decoded as '",name,"'");
            }
            return false;
        }
        if decoded.len > limit { return false; }
        if filter.roundtrip {
            // gix's round-trip check uses Encoding::encode, which selects
            // UTF-8 as the output encoding for both UTF-16 variants.
            var same = decoded == data;
            if name != "UTF-16LE" && name != "UTF-16BE" {
                var back: u8[>..] = [];
                same = encoding::from_utf8(decoded,name,back,false) && back == data;
            }
            if !same {
                format(err,"Encoding from '",name,"' to 'UTF-8' and back is not the same");
                return false;
            }
        }
        data.clear();
        data.append(decoded);
    }
    clean_crlf(data,mode);
    if ident { contract_ident(data); }
    true
}

fn read_candidate(cwd: const u8[:], name: const u8[:], filter: MoveFilter,
                  out: u8[>..]&, budget: i64&, err: u8[>..]&) -> u8 {
    var file: u8[>..] = [];
    path::join(cwd, name, file);
    let meta = path::metadata(file, false);
    if meta.exists && path::regular(meta) && filter.charset == 255 {
        unknown_encoding(filter.invalid_label, err);
        return NO_REWRITE;
    }
    if !meta.exists || meta.size <= 0 || meta.size > budget || meta.size > unix::document_limit() {
        return NO_REWRITE;
    }
    out.clear();
    if (meta.mode & 0xf000) == 0xa000 {
        // The blob of a symlink is the link text itself. Never follow it.
        var link: u8[4096] = [0;4096];
        let n = unix::hx_readlink(file, link[..]);
        if n <= 0 || n >= link.len || n > budget { return NO_REWRITE; }
        out.append(link[..n]);
        budget -= n;
        return LINK;
    }
    if !path::regular(meta) || !disk::read(file, meta, out) || out.len > budget || out.len == 0 {
        return NO_REWRITE;
    }
    let raw = out.len;
    if !clean_candidate(out,filter,budget,err) || out.len == 0 { budget -= raw; return NO_REWRITE; }
    budget -= max(raw,out.len);
    REGULAR
}

// Obtain status settings and driver names in one Git process. Only keys
// may become driver overrides. Values can contain newlines and commands.
let STATUS_CONFIG: const u8[:] =
    "config\x00-z\x00--get-regexp\x00^(filter\\..*\\.(clean|process)|core\\.autocrlf|diff\\.algorithm|core\\.checkroundtripencoding)$";

fn status_driver_keys(values: const u8[:], keys: u8[>..]&) {
    for entry in split(values, 0) {
        let key,value,ok = split_once(entry,'\n');
        if starts_with(key,"filter.") && (ends_with(key,".clean") || ends_with(key,".process")) {
            format(keys,key,"\x00");
        }
    }
}

fn move_config(values: const u8[:]) -> MoveConfig {
    var config = MoveConfig {};
    for entry in split(values,0) {
        let key,value,ok = split_once(entry,'\n');
        if !ok { continue; }
        if key == "core.autocrlf" { config.auto_crlf = value == "input" || autocrlf_enabled(value); }
        if key == "core.checkroundtripencoding" { roundtrip_encodings(config,value); }
        if key != "diff.algorithm" { continue; }
        var name: u8[..9] = [];
        name.append(value[..min(value.len,name.cap)]);
        to_lower(name);
        if name == "myers" || name == "default" { config.algorithm = diff::Algorithm.Myers; }
        else if name == "minimal" { config.algorithm = diff::Algorithm.Minimal; }
        else { config.algorithm = diff::Algorithm.Histogram; }
    }
    config
}
