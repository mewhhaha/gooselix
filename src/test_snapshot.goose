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

fn batch(seed: rng&, sample: i64) {
    let insert = ["","q","12","\n","β","🐈","XY","👩‍💻","é","\r\n","\t","xyz","\r","\n\r\n"];
    var old: u8[>..] = [];
    for _ in rand_int(seed,24) { old.append("a_β\n🙂\t👩‍💻猫\r\n\r"); }
    svc::refresh_snapshot(old,[],sample);
    check_lines(old,sample);
    var t = hx::Transaction {};
    var text: u8[>..] = [];
    for j in 24 {
        hx::reset(t);
        text.clear();
        var last = 0;
        for _ in 1+rand_int(seed,4) {
            var a = last+rand_int(seed,old.len-last+1);
            while a < old.len && (old[a] & 192) == 128 { a++; }
            var b = a;
            for _ in rand_int(seed,6) { if b < old.len { b = hx::next_char(old,b); } }
            let value = insert[rand_int(seed,insert.len)];
            text.append(old[last..a]);
            text.append(value);
            hx::change(t,a,b,value);
            last = b;
        }
        text.append(old[last..]);
        assert(hx::prepare(t,old.len));
        let rev = svc::revision();
        svc::record_transaction("",t,rev);
        assert(svc::unchanged(text,rev) == (text == old));
        let id = if j % 3 == 0 { rev+1 } else { rev };
        assert(svc::valid_transaction(text,id) == svc::valid_transaction(text));
        svc::begin_transaction(text,false,id);
        svc::refresh_snapshot(text,svc::current_changes,sample);
        svc::buffer.version = rev;
        // Let some edits wait together, and compare single bytes of those.
        if j % 4 != 1 || svc::current_changes.len == 0 { check_lines(text,sample); }
        else { for at in text.len+1 { assert(svc::snapshot_boundary(at) == lsp::valid_boundary(text,at)); } }
        old.clear();
        old.append(text);
    }
}

fn large_snapshot() {
    var base: u8[>..] = [];
    for _ in 16384 { base.append("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\r\n"); }
    base.append("\r\ntail\n");
    svc::refresh_snapshot(base,[]);
    let loaded = svc::buffer.text_bytes.len;
    assert(loaded == base.len+hx::FRONT_BYTES);
    var text: u8[>..] = [];
    text.append("β");
    text.append(base);
    svc::refresh_snapshot(text,[diff::Change { start:0,end:0,a:0,b:2 }]);
    assert(svc::snapshot_text() == text && svc::buffer.window.start > 0);
    let bytes = svc::buffer.text_bytes.len;
    assert(bytes == loaded);
    check_lines(text,0);
    text.clear();
    text.append("β🐈\n");
    text.append(base);
    svc::refresh_snapshot(text,[diff::Change { start:2,end:2,a:2,b:7 }]);
    assert(svc::snapshot_text() == text && svc::buffer.text_bytes.len == bytes);
    assert(lsp::indexed_start(svc::snapshot_text(),svc::snapshot_rows(),1) == 7);
    svc::refresh_snapshot(base,[diff::Change { start:0,end:7,a:0,b:0 }]);
    assert(svc::snapshot_text() == base);
    svc::refresh_snapshot("short",[]);
    assert(svc::snapshot_text() == "short" && svc::buffer.window.start == 0);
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
        assert(lsp::patch_rows(text,starts,count,[hx::Edit { a,b,a,end }],fresh));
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
    // Shrinking below the optimization threshold can change the physical
    // window during undo. Only the logical text and line index are fixed.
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

    // Keep both sides of the following edits above the threshold.
    base.append("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\r\n");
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
                // Undo the edits before any reader applied them.
                svc::refresh_snapshot(base,inverse,sample);
                check_lines(base,sample);
                assert(svc::buffer.window.start == hx::FRONT_BYTES);
                continue;
            }
            check_lines(text,sample);
            assert(svc::buffer.window.start == hx::FRONT_BYTES+edits[1].end-edits[1].b);
            svc::refresh_snapshot(base,inverse,sample);
            check_lines(base,sample);
            assert(svc::buffer.window.start == hx::FRONT_BYTES);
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
        svc::refresh_snapshot(start,[]);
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
            svc::record_history(t,i == 0,i,i+1);
            assert(svc::pending_editor_revision == i+1);
            assert(svc::valid_transaction(text,i+1) == svc::valid_transaction(text));
            binary::write_u16le(out,svc::pending_changes.len as u16);
            var x = 0;
            var z = 0;
            for edit in svc::pending_changes {
                assert(start[x..edit.start] == text[z..edit.a]);
                x = edit.end;
                z = edit.b;
                for v in [edit.start,edit.end,edit.a,edit.b] { binary::write_u16le(out,v as u16); }
            }
            assert(start[x..] == text[z..]);
        }
    }
    write_stdout(out);
}

fn main() {
    if arg_count() > 1 && args()[1] == "--history" { history_cases(); return; }
    distant_changes();
    shifted_rows();
    large_snapshot();
    var seed = rng { s: 365459 };
    for sample in [0,8,35] {
        for _ in 250 { batch(seed,sample); }
    }
    // A second unrecorded edit invalidates the first transaction's
    // revision, even if the total byte length is unchanged.
    svc::refresh_snapshot("left right",[]);
    var t = hx::Transaction {};
    hx::change(t,0,4,"LEFT");
    svc::record_transaction("",t,40);
    assert(!svc::unchanged("left RIGHT",41));
    assert(!svc::valid_transaction("LEFT RIGHT",41));
    svc::begin_transaction("LEFT RIGHT",false,41);
    assert(svc::current_changes.len == 0);
    print("18000 service snapshot and CR/LF line index revisions passed");
}
