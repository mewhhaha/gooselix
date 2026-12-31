// gix-filter 0.32: line endings, $Id$, worktree encodings and external
// drivers between a file and its blob. See LICENSE-gitoxide.
namespace git;

import std;
import git.attributes;
import git.config;
import git.driver;
import git.glob;
import git.hash;
import git.mapping;
import git.store;
import git.odb;
import platform.linux;
import stdx.wtime.digest;
import view.encoding;

let NO_ATTRIBUTES = "Failed to read Git attributes";

enum AutoCrlf { Disabled, Input, Enabled }
enum RoundTrip { Warn, Skip, Fail }

// The text, crlf and eol attributes, combined with core.autocrlf.
enum Lines { Binary, Text, Input, Crlf, Auto, AutoCrlf, AutoInput }

struct FilterOptions {
    auto_crlf: AutoCrlf = AutoCrlf.Disabled,
    // core.eol applies where core.autocrlf is off.
    crlf: bool = false,
    safe: RoundTrip = RoundTrip.Warn,
    // One bit for each label in encoding::LABELS that must survive a round trip.
    exact: u64[4] = [0;4],
}

// The way to convert one path.
struct Conversion {
    lines: Lines = Lines.Binary,
    ident: bool = false,
    // An index into encoding::LABELS plus one. Zero is UTF-8.
    codec: i64 = 0,
    driver: i64 = -1,
}

struct LineStats { nul: i64 = 0, cr: i64 = 0, lf: i64 = 0, crlf: i64 = 0, printable: i64 = 0, other: i64 = 0 }

// The first alias stands for all labels of an encoding.
fn codec_index(label: const u8[:]) -> i64 {
    let name = encoding::for_label(label);
    if name.len == 0 { return -1; }
    if encoding::utf8(name) { return 0; }
    for entry,i in encoding::LABELS { if entry.canonical == name { return i+1; } }
    -1
}

fn codec_name(codec: i64) -> const u8[:] { encoding::LABELS[codec-1].canonical }

fn require_round_trip(o: FilterOptions&, codec: i64) {
    if codec > 0 { o.exact[codec>>6] |= (1 as u64) << (codec&63); }
}

fn round_trip_encodings(o: FilterOptions&, value: const u8[:]) -> bool {
    var start = 0;
    for i in value.len+1 {
        if i < value.len && value[i] != ' ' && value[i] != ',' { continue; }
        let label = trim(value[start..i]);
        start = i+1;
        if label.len == 0 { continue; }
        let codec = codec_index(label);
        if codec < 0 { return false; }
        require_round_trip(o,codec);
    }
    true
}

// core.eol and core.checkRoundtripEncoding are the settings that gix does
// not ignore when they are invalid.
fn filter_options(o: FilterOptions&, c: const Config&, error: u8[>..]&) -> bool {
    o = FilterOptions {};
    let labels,explicit = config_string(c,"core.checkRoundtripEncoding");
    if !explicit { require_round_trip(o,codec_index("Shift_JIS")); }
    else if !round_trip_encodings(o,labels) {
        error.append("Invalid core.checkRoundtripEncoding");
        return false;
    }
    let safe,checked = config_string(c,"core.safecrlf");
    if checked && safe != "warn" {
        let on,ok = parse_boolean(safe);
        o.safe = if ok && !on { RoundTrip.Skip } else { RoundTrip.Fail };
    }
    let auto,automatic = config_string(c,"core.autocrlf");
    if automatic {
        let on,ok = parse_boolean(auto);
        o.auto_crlf = if auto == "input" { AutoCrlf.Input } else if ok && on { AutoCrlf.Enabled } else { AutoCrlf.Disabled };
    }
    let ending,ends = config_string(c,"core.eol");
    o.crlf = ending == "crlf";
    if ends && !o.crlf && ending != "lf" && ending != "native" { error.append("Invalid core.eol"); return false; }
    true
}

// programs: whether drivers may run. gix honors only those of trusted
// configuration. The editor also wants the workspace to be trusted.
fn open_filters(f: Filters&, s: AttributeStack&, repo: Repo&, c: const Config&, programs: bool, error: u8[>..]&) -> bool {
    f.id_size = repo.id_size;
    if !filter_options(f.options,c,error) || !load_drivers(f,repo,c,programs,error) { return false; }
    if open_attributes(s,c,repo.common_dir) { return true; }
    error.append(NO_ATTRIBUTES);
    false
}

fn line_attribute(s: const AttributeStack&, name: i64) -> Lines, bool {
    let state = attribute_state(s,name);
    if state == State.Set { return Lines.Text,true; }
    if state == State.Unset { return Lines.Binary,true; }
    let value = attribute_value(s,name);
    if value == "input" { return Lines.Input,true; }
    if value == "auto" { return Lines.Auto,true; }
    return Lines.Binary,false;
}

fn line_conversion(o: FilterOptions, s: const AttributeStack&) -> Lines {
    var lines,known = line_attribute(s,ATTR_TEXT);
    if !known { lines,known = line_attribute(s,ATTR_CRLF); }
    if known && lines == Lines.Binary { return lines; }
    let eol = attribute_value(s,ATTR_EOL);
    if eol == "lf" || eol == "crlf" {
        let crlf = eol == "crlf";
        if known && lines == Lines.Auto { return if crlf { Lines.AutoCrlf } else { Lines.AutoInput }; }
        return if crlf { Lines.Crlf } else { Lines.Input };
    }
    if !known {
        if o.auto_crlf == AutoCrlf.Disabled { return Lines.Binary; }
        return if o.auto_crlf == AutoCrlf.Input { Lines.AutoInput } else { Lines.AutoCrlf };
    }
    if lines != Lines.Text { return lines; }
    return if worktree_crlf(o) { Lines.Crlf } else { Lines.Input };
}

fn worktree_crlf(o: FilterOptions) -> bool {
    return o.auto_crlf == AutoCrlf.Enabled || (o.auto_crlf == AutoCrlf.Disabled && o.crlf);
}

fn unknown_encoding(label: const u8[:], error: u8[>..]&) {
    error.append("The encoding named '");
    let _ = encoding::append_lossy_checked(label[..min(label.len,128)],error);
    error.append("' isn't available");
}

// Read the conversion from the attributes found by find_attributes.
fn conversion(f: Filters&, s: AttributeStack&, error: u8[>..]&) -> Conversion, bool {
    // gix also accepts a value for ident.
    let ident = attribute_state(s,ATTR_IDENT);
    var v = Conversion { ident:ident == State.Set || ident == State.Value };
    let state = attribute_state(s,ATTR_ENCODING);
    if state == State.Set || state == State.Unset {
        error.append("Encodings must be names, like UTF-16, and cannot be booleans.");
        return v,false;
    }
    if state == State.Value {
        v.codec = codec_index(attribute_value(s,ATTR_ENCODING));
        if v.codec < 0 { unknown_encoding(attribute_value(s,ATTR_ENCODING),error); return v,false; }
    }
    if attribute_state(s,ATTR_FILTER) == State.Value { v.driver = find_driver(f,attribute_value(s,ATTR_FILTER)); }
    v.lines = line_conversion(f.options,s);
    return v,true;
}

fn conversion_at(f: Filters&, s: AttributeStack&, repo: Repo&, map: const BlobMap&, file: const u8[:], error: u8[>..]&) -> Conversion, bool {
    if !find_attributes(s,repo,map,file) {
        error.append("Failed to prime attributes to the path at which the data resides");
        return Conversion {},false;
    }
    let v,ok = conversion(f,s,error);
    return v,ok;
}

fn automatic(lines: Lines) -> bool { lines == Lines.Auto || lines == Lines.AutoCrlf || lines == Lines.AutoInput }

fn ends_crlf(o: FilterOptions, lines: Lines) -> bool {
    if lines == Lines.Crlf || lines == Lines.AutoCrlf { return true; }
    return (lines == Lines.Text || lines == Lines.Auto) && worktree_crlf(o);
}

fn line_stats(data: const u8[:]) -> LineStats {
    var s = LineStats {};
    var i = 0;
    while i < data.len {
        let c = data[i];
        i++;
        if c >= 32 && c != 127 { s.printable++; }
        else if c == '\n' { s.lf++; }
        else if c == '\r' {
            if i < data.len && data[i] == '\n' { i++; s.crlf++; } else { s.cr++; }
        } else if c == '\t' || c == 8 || c == 12 || c == 27 { s.printable++; }
        else {
            s.other++;
            if c == 0 { s.nul++; }
        }
    }
    s
}

fn binary_stats(s: LineStats) -> bool { s.cr > 0 || s.nul > 0 || (s.printable >> 7) < s.other }

fn adds_crlf(o: FilterOptions, lines: Lines, s: LineStats) -> bool {
    if !ends_crlf(o,lines) || s.lf == 0 { return false; }
    return !automatic(lines) || (!binary_stats(s) && s.crlf == 0);
}

fn insert_cr(data: const u8[:], out: u8[>..]&) {
    var start = 0;
    for c,i in data {
        if c != '\n' || (i > 0 && data[i-1] == '\r') { continue; }
        out.append(data[start..i]);
        out.push('\r');
        start = i;
    }
    out.append(data[start..]);
}

fn remove_cr(data: u8[>..]&) {
    var write = 0;
    for i in data.len {
        if data[i] == '\r' && i+1 < data.len && data[i+1] == '\n' { continue; }
        data[write] = data[i];
        write++;
    }
    data.pop_n(data.len-write);
}

fn expand_ident(data: const u8[:], id: const u8[:], out: u8[>..]&) -> bool {
    var space = unix::document_limit()-data.len-out.len;
    var start = 0;
    loop {
        let at = find(data[start..],"$Id$");
        if at < 0 { break; }
        space -= id.len+2;
        if space < 0 { return false; }
        format(out,data[start..start+at],"$Id: ",id,"$");
        start += at+4;
    }
    if space < 0 { return false; }
    out.append(data[start..]);
    true
}

// An expansion ends on the line it starts on, whatever its content.
fn contract_ident(data: u8[>..]&) {
    var read = 0;
    var write = 0;
    var at = 0;
    while at < data.len {
        let start = find(data[at..],"$Id:");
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

fn too_large(error: u8[>..]&) -> bool { error.append("Could not allocate buffer"); false }

fn encode_worktree(text: const u8[:], codec: const u8[:], out: u8[>..]&, error: u8[>..]&) -> bool {
    let at = hx::valid_bytes(text);
    if at < text.len {
        let size,incomplete = encoding::invalid_unit(text,at);
        error.append("Input was not UTF-8 encoded: ");
        if incomplete { format(error,"incomplete utf-8 byte sequence from index ",at); }
        else { format(error,"invalid utf-8 sequence of ",size," bytes from index ",at); }
        return false;
    }
    // Encoders of UTF-16 labels write UTF-8.
    if starts_with(codec,"UTF-16") {
        if text.len > unix::document_limit()-out.len { return too_large(error); }
        out.append(text);
        return true;
    }
    let first = out.len;
    var unmapped = -1;
    if encoding::encode_checked(text,codec,out,false,unmapped) { return true; }
    out.pop_n(out.len-first);
    if unmapped < 0 { return too_large(error); }
    error.append("The character '");
    push_utf8(error,unmapped);
    format(error,"' could not be mapped to the ",codec);
    false
}

// The name of data as a blob.
fn blob_id(data: const u8[:], size: i64) -> Id {
    var head: u8[>..] = [];
    var hash: u8[>..] = [];
    format(head,"blob ",data.len,"\0");
    hash_pair(head,data,size,hash);
    id_at(hash,0,size)
}

// The name of an open file as a blob, without its content in memory. The
// name is null if the file does not have the given length. Return false if
// the file cannot be read.
fn file_id(fd: i64, length: i64, size: i64) -> Id, bool {
    var data: u8[65536] = [0;65536];
    var head: u8[>..] = [];
    var hash: u8[>..] = [];
    var sha1 = sha1_start();
    var sha256 = wrt::Sha256 {};
    format(head,"blob ",length,"\0");
    copy_from(data[..head.len],head);
    var at = head.len;
    var total = 0;
    loop {
        let n = unix::hx_read(data[at..],fd);
        if n == -4 { continue; }
        if n < 0 { return Id {},false; }
        at += n;
        total += n;
        if n > 0 && at < data.len { continue; }
        if size == 32 { wrt::sha256_update(sha256,data[..at]); }
        else if at == data.len { sha1_blocks(sha1,data[..]); }
        if n == 0 { break; }
        at = 0;
    }
    if total != length { return Id {},true; }
    if size == 32 { wrt::sha256_finish(sha256,hash); }
    else {
        let whole = at-at%64;
        sha1_blocks(sha1,data[..whole]);
        sha1_finish(sha1,data[whole..at],head.len+length,hash);
    }
    return id_at(hash,0,size),true;
}

// Convert a blob to the content of its file: ident, line endings,
// encoding and finally the smudge command.
fn to_worktree(f: Filters&, v: Conversion, file: const u8[:], data: const u8[:], out: u8[>..]&,
               error: u8[>..]&) -> bool {
    let limit = unix::document_limit();
    var expanded: u8[>..] = [];
    var lines: u8[>..] = [];
    var encoded: u8[>..] = [];
    let ident = v.ident && find(data,"$Id$") >= 0;
    if ident {
        var hex: u8[>..] = [];
        write_id(hex,blob_id(data,f.id_size),f.id_size);
        if !expand_ident(data,hex,expanded) { return too_large(error); }
    }
    let input = if ident { expanded[..] } else { data };
    var crlf = ends_crlf(f.options,v.lines);
    if crlf {
        let s = line_stats(input);
        crlf = adds_crlf(f.options,v.lines,s);
        if crlf {
            if input.len+s.lf > limit { return too_large(error); }
            insert_cr(input,lines);
        }
    }
    let text = if crlf { lines[..] } else { input };
    if v.codec > 0 && !encode_worktree(text,codec_name(v.codec),encoded,error) { return false; }
    let result = if v.codec > 0 { encoded[..] } else { text };
    if v.driver >= 0 {
        let used = run_driver(f,v.driver,true,file,result,out,error);
        if used != Applied.Unused { return used == Applied.Done; }
    }
    if result.len > limit-out.len { return too_large(error); }
    out.append(result);
    true
}

fn decode_worktree(f: Filters&, codec: i64, data: u8[>..]&, error: u8[>..]&) -> bool {
    let name = codec_name(codec);
    var skip = 0;
    if (name == "UTF-16LE" && starts_with(data,"\xff\xfe")) || (name == "UTF-16BE" && starts_with(data,"\xfe\xff")) { skip = 2; }
    var decoded: u8[>..] = [];
    if (name == "replacement" && data.len != 0) || !encoding::decode_text(data[skip..],name,decoded,false) {
        if data.len > unix::document_limit()/3 { return too_large(error); }
        format(error,"The input was malformed and could not be decoded as '",name,"'");
        return false;
    }
    if (f.options.exact[codec>>6] & ((1 as u64) << (codec&63))) != 0 {
        var same = decoded == data;
        if !starts_with(name,"UTF-16") {
            var back: u8[>..] = [];
            same = encoding::from_utf8(decoded,name,back,false) && back == data;
        }
        if !same {
            format(error,"Encoding from '",name,"' to 'UTF-8' and back is not the same");
            return false;
        }
    }
    data.clear();
    data.append(decoded);
    true
}

// Automatic conversion leaves a file alone if its blob already has CRLF.
fn indexed_crlf(repo: Repo&, id: Id) -> bool {
    var blob: u8[>..] = [];
    if null_id(id) || read_object(repo,id,blob) != Kind.Blob { return false; }
    let s = line_stats(blob);
    return s.crlf > 0 && !binary_stats(s);
}

fn clean_lines(f: Filters&, repo: Repo&, lines: Lines, file: const u8[:], id: Id, data: u8[>..]&, error: u8[>..]&) -> bool {
    if lines == Lines.Binary || data.len == 0 { return true; }
    let s = line_stats(data);
    var convert = s.crlf > 0;
    if automatic(lines) {
        if binary_stats(s) { return true; }
        // Reading the blob matters only if there is something to convert.
        if (convert || f.options.safe == RoundTrip.Fail) && indexed_crlf(repo,id) { convert = false; }
    }
    if f.options.safe == RoundTrip.Fail {
        var after = s;
        if convert { after.lf += after.crlf; after.crlf = 0; }
        if adds_crlf(f.options,lines,after) { after.crlf += after.lf; after.lf = 0; }
        let lost = s.crlf > 0 && after.crlf == 0;
        if lost || (s.lf > 0 && after.lf == 0) {
            format(error,if lost { "CRLF would be replaced by LF" } else { "LF would be replaced by CRLF" }," in '",file,"'");
            return false;
        }
    }
    if convert { remove_cr(data); }
    true
}

// Convert the content of a file to its blob in place: the clean command,
// decoding, line endings and ident. id names the blob in the index or is
// null without one.
fn to_git(f: Filters&, repo: Repo&, v: Conversion, file: const u8[:], id: Id, data: u8[>..]&, error: u8[>..]&) -> bool {
    if v.driver >= 0 {
        var cleaned: u8[>..] = [];
        let used = run_driver(f,v.driver,false,file,data,cleaned,error);
        // gix reads the output at once only for the other conversions.
        if used == Applied.Unread && (v.codec > 0 || v.ident || v.lines != Lines.Binary) {
            error.clear();
            error.append("Copy of driver process output to memory failed");
        }
        if used == Applied.Failed || used == Applied.Unread { return false; }
        if used == Applied.Done { data.clear(); data.append(cleaned); }
    }
    if v.codec > 0 && !decode_worktree(f,v.codec,data,error) { return false; }
    if !clean_lines(f,repo,v.lines,file,id,data,error) { return false; }
    if v.ident { contract_ident(data); }
    true
}
