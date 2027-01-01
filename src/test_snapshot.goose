// Compare the active service snapshot and line positions after each
// transaction with scalar scans independent of the incremental index.
import std;
import os;
import binary;
import core.chars;
import core.diff;
import core.transaction;
import lsp.buffer;

fn check_lines(text: const u8[:], sample: i64) {
    assert(svc::snapshot_text() == text);
    let starts = svc::snapshot_rows();
    var lines: i64[>..] = [0];
    for c,i in text {
        if c == '\n' || (c == '\r' && (i+1 == text.len || text[i+1] != '\n')) { lines.push(i+1); }
    }
    assert(lsp::indexed_lines(starts) == lines.len);
    assert(starts[0] >= 0 || (sample > 0 && starts[0] == -lines.len));
    if starts[0] == 0 { assert(starts == lines); }
    else {
        for p,i in lines {
            if starts[0] < 0 && i % lsp::LINE_STRIDE == 0 && i > 0 { assert(starts[i/lsp::LINE_STRIDE] == p); }
            assert(lsp::indexed_start(text,starts,i) == p);
        }
    }
}

// Replace random spans, and apply the same change to TEXT separately.
fn random_change(seed: rng&, text: u8[>..]&, t: hx::Transaction&) {
    let insert = ["","q","12","\n","β","🐈","XY","👩‍💻","é","\r\n","\t","xyz","\r","\n\r\n"];
    var fresh: u8[>..] = [];
    hx::reset(t);
    var last = 0;
    for _ in 1+rand_int(seed,4) {
        var a = last+rand_int(seed,text.len-last+1);
        while a < text.len && (text[a] & 192) == 128 { a++; }
        var b = a;
        for _ in rand_int(seed,6) { if b < text.len { b = hx::next_char(text,b); } }
        let value = insert[rand_int(seed,insert.len)];
        fresh.append(text[last..a]);
        fresh.append(value);
        hx::change(t,a,b,value);
        last = b;
    }
    fresh.append(text[last..]);
    assert(hx::prepare(t,text.len));
    text.clear();
    text.append(fresh);
}

// The services read the editor's text in place. Commands can make several
// changes before a sync, and ask for the text or a row in between.
fn batch(seed: rng&, sample: i64) {
    var old: u8[>..] = [];
    for _ in rand_int(seed,24) { old.append("a_β\n🙂\t👩‍💻猫\r\n\r"); }
    hx::load_window(hx::live.bytes,hx::live.window,old,unix::document_limit());
    svc::refresh_snapshot(hx::live_text(),[],sample,true);
    check_lines(old,sample);
    var t = hx::Transaction {};
    var text: u8[>..] = [];
    text.append(old);
    for j in 24 {
        let steps = 1+j%3;
        for step in steps {
            random_change(seed,text,t);
            svc::record_change(hx::live_text(),t);
            hx::apply_in_window(hx::live.bytes,hx::live.window,t);
            assert(hx::live_text() == text);
            if rand_int(seed,8) == 0 { check_lines(old,sample); }
        }
        if rand_int(seed,16) == 0 { svc::detach_text(hx::live_text()); }
        assert(svc::unchanged(text,true) == (text == old));
        svc::begin_transaction(text,false);
        var last = 0;
        var start = 0;
        for h in svc::current_changes {
            assert(old[last..h.start] == text[start..h.a]);
            for at in [h.start,h.end] { assert(lsp::valid_boundary(old,at)); }
            last = h.end;
            start = h.b;
        }
        if svc::current_changes.len > 0 { assert(old[last..] == text[start..]); }
        svc::refresh_snapshot(hx::live_text(),svc::current_changes,sample,true);
        svc::buffer.version += 1;
        // Let some changes of the rows wait together.
        if j%4 != 1 { check_lines(text,sample); }
        old.clear();
        old.append(text);
    }
}

// The same bytes at a distance must not look like the old text.
fn equal_lengths() {
    hx::load_window(hx::live.bytes,hx::live.window,"abcabcabc",unix::document_limit());
    svc::refresh_snapshot(hx::live_text(),[],0,true);
    for spans in [[0,3,9,9],[0,3,6,6]] {
        var t = hx::Transaction {};
        hx::delete(t,spans[0],spans[1]);
        hx::change(t,spans[2],spans[3],"abc");
        assert(hx::prepare(t,9));
        svc::record_change(hx::live_text(),t);
        hx::apply_in_window(hx::live.bytes,hx::live.window,t);
        assert(svc::unchanged(hx::live_text(),true));
        hx::reset(t);
        hx::change(t,0,1,"c");
        hx::change(t,2,3,"a");
        svc::record_change(hx::live_text(),t);
        hx::apply_in_window(hx::live.bytes,hx::live.window,t);
        assert(!svc::unchanged(hx::live_text(),true) && svc::snapshot_text() == "abcabcabc");
        hx::load_window(hx::live.bytes,hx::live.window,"abcabcabc",unix::document_limit());
        svc::refresh_snapshot(hx::live_text(),[],0,true);
    }
}

// Rebuild the reference index after editing near alternating ends.
// Compare forward and reverse positions including CRLF and non-BMP text.
fn shifted_rows() {
    var text: u8[>..] = [];
    for _ in 5000 { text.append("βab🐈\r\n"); }
    var starts: i64[>..] = [];
    lsp::index_document(text,starts);
    var ref: i64[>..] = [];
    var fresh: u8[>..] = [];
    var seed = rng { s: 973518 };
    let values = ["","q","12","\n","β","🐈","XY","👩‍💻","é","\r\n","\t","xyz","\r","\n\r\n"];
    var left = false;
    var right = false;
    for n in 180 {
        let row = if n%3 == 0 { rand_int(seed,100) } else { rand_int(seed,starts.len) };
        let a = lsp::indexed_start(text,starts,row);
        let b = lsp::indexed_start(text,starts,row+rand_int(seed,3));
        fresh.clear();
        fresh.append(text[..a]);
        if n < 8 { fresh.append("abcdefghijklmnopqrstu\n"); }
        else { fresh.append(values[rand_int(seed,values.len)]); }
        let end = fresh.len;
        // Never patch across an unresolved CR/LF boundary.
        if !lsp::valid_boundary(text,a) || !lsp::valid_boundary(text,b) { continue; }
        fresh.append(text[b..]);
        if !lsp::valid_boundary(fresh,a) || !lsp::valid_boundary(fresh,end) { continue; }
        var count = starts.len;
        assert(lsp::patch_rows(starts,count,[hx::Edit { a,b,a,end }],fresh));
        starts.pop_n(starts.len-count);
        let bias = lsp::row_shift(starts);
        if bias > 0 { right = true; }
        if bias < 0 { left = true; }
        lsp::index_document(fresh,ref);
        assert(starts.len == ref.len);
        for at,i in ref { assert(lsp::indexed_start(fresh,starts,i) == at); }
        let doc = lsp::Document { fresh,starts,lsp::OffsetEncoding.Utf16 };
        let original = lsp::Document { fresh,ref,lsp::OffsetEncoding.Utf16 };
        for _ in 16 {
            let x = rand_int(seed,fresh.len+1);
            let pos = lsp::pos_to_lsp_pos(doc,x);
            assert(pos == lsp::pos_to_lsp_pos(original,x));
            assert(lsp::lsp_pos_to_pos(doc,pos) == lsp::lsp_pos_to_pos(original,pos));
        }
        text.clear();
        text.append(fresh);
    }
    assert(left && right);
}

// Modify two separated groups without scanning or copying the middle.
// The independent scalar pass verifies both dense and sampled line indexes.
fn distant_changes() {
    var base: u8[>..] = [];
    for _ in 16384 { base.append("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\r\n"); }
    let length = base.len;
    svc::refresh_snapshot(base,[]);
    let shortened = [diff::Change { 0,1,0,0 },diff::Change { length-4,length-3,length-5,length-5 }];
    let restored = [diff::Change { 0,0,0,1 },diff::Change { length-5,length-5,length-4,length-3 }];
    var below: u8[>..] = [];
    below.append(base[1..length-4]);
    below.append(base[length-3..]);
    svc::refresh_snapshot(below,shortened);
    check_lines(below,0);
    svc::refresh_snapshot(base,restored);
    check_lines(base,0);

    let n = base.len;
    let sites = [2,67,n-100,n-32];
    let values = ["", "q", "β", "🐈", "\n", "\r", "\r\n", "a\n\rb", "x\r\ny\nz"];
    var text: u8[>..] = [];
    var edits: diff::Change[>..] = [];
    var inverse: diff::Change[>..] = [];
    var seed = rng { s: 984215 };
    for sample in [0,8,16387] {
        svc::refresh_snapshot(base,[],sample);
        for turn in 24 {
            text.clear();
            edits.clear();
            inverse.clear();
            var pos = 0;
            for start in sites {
                let end = start+rand_int(seed,5);
                text.append(base[pos..start]);
                let a = text.len;
                text.append(values[rand_int(seed,values.len)]);
                if a == text.len && start == end { text.append("x"); }
                edits.push(diff::Change { start, end, a, text.len });
                inverse.push(diff::Change { a, text.len, start, end });
                pos = end;
            }
            text.append(base[pos..]);
            svc::refresh_snapshot(text,edits,sample);
            if turn%2 == 0 {
                // Undo the edits before anything reads the rows.
                svc::refresh_snapshot(base,inverse,sample);
                check_lines(base,sample);
                continue;
            }
            check_lines(text,sample);
            svc::refresh_snapshot(base,inverse,sample);
            check_lines(base,sample);
        }
    }
}

fn read_length(input: const u8[:], at: i64&) -> i64 {
    let n = binary::u16le(input,at);
    at += 2;
    n
}

fn read_text(input: const u8[:], at: i64&) -> const u8[:] {
    let n = read_length(input,at);
    at += n;
    input[at-n..at]
}

// Compare the full set of changed ranges after each step, against the
// original document at the start of the command.
fn history_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    var at = 0;
    var out: u8[>..] = [];
    var t = hx::Transaction {};
    var text: u8[>..] = [];
    while at < input.len {
        let start = read_text(input,at);
        text.clear();
        text.append(start);
        hx::load_window(hx::live.bytes,hx::live.window,start,unix::document_limit());
        svc::refresh_snapshot(hx::live_text(),[],0,true);
        let count = read_length(input,at);
        for i in count {
            hx::reset(t);
            let n = read_length(input,at);
            for j in n {
                let from = read_length(input,at);
                let end = read_length(input,at);
                let value = read_text(input,at);
                hx::change(t,from,end,value);
            }
            assert(hx::prepare(t,text.len));
            hx::apply_text(text,t);
            svc::record_change(hx::live_text(),t);
            hx::apply_in_window(hx::live.bytes,hx::live.window,t);
            binary::write_u16le(out,svc::pending_changes.len as u16);
            var x = 0;
            var z = 0;
            for edit,j in svc::pending_changes {
                assert(start[x..edit.start] == text[z..edit.a]);
                assert(start[edit.start..edit.end] == svc::removed_bytes(j));
                x = edit.end;
                z = edit.b;
                for v in [edit.start,edit.end,edit.a,edit.b] { binary::write_u16le(out,v as u16); }
            }
            assert(start[x..] == text[z..]);
        }
        assert(svc::snapshot_text() == start);
    }
    write_stdout(out);
}

fn main() {
    if arg_count() > 1 && args()[1] == "--history" { history_cases(); return; }
    distant_changes();
    shifted_rows();
    equal_lengths();
    var seed = rng { s: 365459 };
    for sample in [0,8,35] {
        for _ in 250 { batch(seed,sample); }
    }
    print("18000 service snapshot and CR/LF line index revisions passed");
}
