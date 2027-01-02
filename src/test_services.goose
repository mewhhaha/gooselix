import lsp.position_cache;
import lsp.text_edits;
import dap.stack;
import dap.breakpoints;
import dap.client;
import dap.config;
import loader.language_config;
import loader.toml_tree;
import lsp.services;
import lsp.handlers;
import lsp.requests;
import lsp.commands;
import std;
import stdx.pool;
import stdx.token_list;
import stdx.byte_lanes;
import stdx.order;
import core.transaction;
import lsp.reports;
import lsp.filter;
import term.ui.lsp.completion;
import lsp.path;
import lsp.save;
import lsp.word_index;
import dap.terminal;
import lsp.documents;
import lsp.decorations;
import lsp.symbols;
import lsp.diagnostics;
import lsp_types.signature_help;
import lsp.connections;
import lsp.file_event;
import lsp.file_requests;
import dap.progress;
import lsp.client;
import lsp.config;
import lsp.completion;
import vcs.service;
import vcs.status_task;
import term.review.git;
import core.snippets;
import core.snippets.elaborate;
import lsp.result;
import lsp_types.document_diagnostic;
import lsp.lib;
import lsp.transport;
import dap.transport;
import lsp.protocol;
import lsp.jsonrpc;
import vcs.baseline;
import os;
import vcs.diff.worker;
import core.diff;
import event.lib;
import lsp.registry;
import dap.registry;
import lsp_types.request;
import lsp_types.notification;
import lsp_types.error_codes;
import dap_types.lib;

fn test_registry() {
    assert(lsp::language("rust").servers == "rust-analyzer");
    assert(lsp::server("typescript-language-server").args == "--stdio\0");
    assert(lsp::server("buf").args == "lsp\x00serve\x00--timeout\x000\0");
    assert(dap::adapter("rust").program == "lldb-dap");
    assert(dap_types::wire_name(dap_types::Command.StepIn) == "stepIn");
    assert(lsp::wire_name(lsp::Method.GotoDefinition) == "textDocument/definition");
    assert(lsp::wire_name(lsp::Notification.Exit) == "exit");
    assert(lsp_errors::REQUEST_CANCELLED == -32800);
}

fn test_events() {
    var controller = event::TaskController {};
    let old = event::restart(controller);
    assert(event::cancel(controller));
    assert(!event::cancel(controller));
    assert(event::is_canceled(controller, old));
    let active = event::restart(controller);
    let cloned = event::retain(controller, active);
    assert(!event::finish(controller, old));
    assert(event::finish(controller, cloned));
    assert(event::is_running(controller));
    assert(event::finish(controller, active));
    assert(!event::is_running(controller));

    var timer = event::Debounce {};
    event::schedule(timer, 10, 96);
    event::schedule(timer, 20, 96);
    assert(!event::due(timer, 115));
    assert(event::due(timer, 116));
    assert(!event::due(timer, 120));

    var redraw = event::Redraw {};
    event::lock_frame(redraw);
    event::request_redraw(redraw);
    event::request_redraw(redraw);
    assert(!event::start_frame(redraw));
    event::unlock_frame(redraw);
    assert(event::start_frame(redraw));
    assert(!event::start_frame(redraw));

    var messages = event::Status {};
    var out: u8[>..] = [];
    for i in 128 { assert(event::report(messages, "a")); }
    assert(!event::report(messages, "b"));
    for i in 300 {
        let level, ok = event::receive(messages, out);
        assert(level == event::Severity.Info && ok);
        assert(event::report(messages, "c"));
    }
    assert(out.len == 300 && out[127] == 'a' && out[128] == 'c');
    for i in 128 { let _, ok = event::receive(messages, out); assert(ok); }
    assert(event::pending(messages) == 0);

    var registry = event::Registry {};
    assert(event::register_event(registry, "Event3"));
    assert(event::register_event(registry, "Event4"));
    assert(!event::register_event(registry, "Event3"));
    assert(event::register_dynamic_hook(registry, "Event3", 2));
    assert(event::register_dynamic_hook(registry, "Event4", 3));
    assert(!event::register_dynamic_hook(registry, "bad", 10));
    var total = 0;
    for name in ["Event3", "Event4", "Event3"] {
        let ok = event::dispatch(registry, name, total) { token, value => value += token; };
        assert(ok);
    }
    assert(total == 7);
}

fn check_diff(a: const u8[:], b: const u8[:]) {
    var changes: diff::Change[>..] = [];
    diff::compare_ropes(a, b, changes);
    var pos = 0;
    var result: u8[>..] = [];
    for c in changes {
        assert(pos <= c.start && c.start <= c.end);
        assert(c.a <= c.b && c.b <= b.len);
        if c.start < a.len { assert(!diff::continuation(a[c.start])); }
        if c.end < a.len { assert(!diff::continuation(a[c.end])); }
        result.append(a[pos..c.start]);
        result.append(b[c.a..c.b]);
        pos = c.end;
    }
    result.append(a[pos..]);
    assert(result == b);
}

fn test_diff() {
    check_diff("", "foo");
    check_diff("foo", "");
    check_diff("foo", "foo");
    check_diff("foo\n", "foo");
    check_diff("foo", "foo\n");
    check_diff("à😀\r\nold\r\nend", "á😁\r\nnew\r\nend");
    check_diff("Ѐtail", "Ԁtail");
    check_diff("one\r\ntwo\r\nthree", "ONE\r\ntwo\nTHREE");
    check_diff("é", "e");
    var pruned: diff::Change[>..] = [];
    diff::compare_ropes("ddb", "bdbcccb", pruned);
    assert(pruned.len == 1 && pruned[0] == diff::Change { 0, 2, 0, 6 });
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    for i in 20000 { a.append("界é"); }
    b.append(a);
    let mid = a.len;
    a.append("à");
    b.append("á");
    for i in 1000 { a.append("😀\r\n"); b.append("😀\r\n"); }
    var changes: diff::Change[>..] = [];
    diff::compare_ropes(a, b, changes);
    assert(changes.len == 1 && changes[0] == diff::Change { mid, mid + 2, mid, mid + 2 });
    a.clear(); b.clear();
    a.append("prefix"); b.append("prefix");
    for i in diff::MAX_CHAR_DIFF_CHARS { a.push('x'); b.append("界"); }
    a.append("suffix"); b.append("suffix");
    diff::compare_ropes(a, b, changes);
    assert(changes.len == 1 && changes[0].start == 6 && changes[0].end == 6 + diff::MAX_CHAR_DIFF_CHARS);
    check_diff(a, b);
    check_diff(b, a);
}

// Dynamic programming is intentionally confined to a tiny independent oracle.
fn min_diff_cost(a: const u8[:], b: const u8[:]) -> i64 {
    var row: i64[>..] = [];
    for i in b.len + 1 { row.push(i); }
    for ca, i in a {
        var diag = row[0];
        row[0] = i + 1;
        for cb, j in b {
            let prev = row[j + 1];
            row[j + 1] = if ca == cb { diag } else { 1 + min(prev, row[j]) };
            diag = prev;
        }
    }
    row[b.len]
}

fn random_text(random: rng&, lines: bool, out: u8[>..]&) {
    let count = rand_int(random, 32);
    for j in count {
        let c = rand_int(random, 4);
        out.push(('a' + c) as u8);
        if lines {
            if c == 1 { out.append("😀"); }
            if c == 2 { out.append("é\r"); }
            out.push('\n');
        }
    }
}

fn test_random_diff() {
    var random = rng { 54321 };
    for trial in 2000 {
        var a: u8[>..] = [];
        var b: u8[>..] = [];
        let lines = trial % 2 == 0;
        random_text(random, lines, a);
        random_text(random, lines, b);
        check_diff(a, b);
        if !lines {
            var changes: diff::Change[>..] = [];
            diff::compare_ropes(a, b, changes);
            var cost = 0;
            for h in changes { cost += h.end - h.start + h.b - h.a; }
            let minimum = min_diff_cost(a, b);
            assert(cost >= minimum);
            // Myers preprocessing drops common tokens surrounded by
            // unmatched tokens. Where none are unmatched, the result must
            // also agree with the independent shortest-edit oracle.
            let prefix, suffix = diff::equal_edges(a, b);
            let x = a[prefix..a.len - suffix];
            let y = b[prefix..b.len - suffix];
            var shared = true;
            for c in x { if !contains(y, c) { shared = false; break; } }
            for c in y { if !contains(x, c) { shared = false; break; } }
            if shared { assert(cost == minimum); }
        }
    }
}

fn test_hunks() {
    var worker = vcs::DiffWorker {};
    let before = "a\nb\nc\nd\ne\n";
    let after = "a\nB\nc\ne\nf\n";
    vcs::update_diff_base(worker, before, 0);
    vcs::update_document(worker, 0, false);
    vcs::update_document(worker, 20, false);
    assert(!vcs::poll(worker, after, 96));
    assert(vcs::poll(worker, after, 116));
    assert(worker.valid && worker.generation == 1 && vcs::hunks(worker).len == 3);
    assert(vcs::hunks(worker)[0] == vcs::Hunk { 1, 2, 1, 2 });
    assert(vcs::hunks(worker)[1] == vcs::Hunk { 3, 4, 3, 3 });
    assert(vcs::hunks(worker)[2] == vcs::Hunk { 5, 5, 4, 5 });
    assert(vcs::kind(vcs::hunks(worker)[0]) == "change");
    assert(vcs::kind(vcs::hunks(worker)[1]) == "delete");
    assert(vcs::kind(vcs::hunks(worker)[2]) == "add");
    assert(vcs::nth_hunk(vcs::hunks(worker), 1, true) == vcs::Hunk { 3, 3, 3, 4 });
    assert(vcs::next_hunk(vcs::hunks(worker), 1) == 1);
    assert(vcs::next_hunk(vcs::hunks(worker), 4) == -1);
    assert(vcs::prev_hunk(vcs::hunks(worker), 1) == -1);
    assert(vcs::prev_hunk(vcs::hunks(worker), 3) == 0);
    assert(vcs::prev_hunk(vcs::hunks(worker), 4) == 1);
    assert(vcs::hunk_at(vcs::hunks(worker), 3) == 1);
    assert(vcs::hunk_at(vcs::hunks(worker), 3, false) == 1);
    var hits: i64[>..] = [];
    vcs::hunks_intersecting_line_ranges(vcs::hunks(worker), [vcs::LineRange { 0, 3 }, vcs::LineRange { 3, 4 }], hits);
    assert(hits.len == 3);
    vcs::update_document(worker, 200, true);
    assert(!vcs::poll(worker, before, 200));
    assert(vcs::poll(worker, before, 201));
    assert(worker.generation == 2 && vcs::hunks(worker).len == 0);
    var direct: vcs::Hunk[>..] = [];
    assert(vcs::diff_hunks(before, after, direct));
    assert(direct.len == 3);
    vcs::reset(worker);
}

// Optional real-Git fixture is created by tests/services/integration.py.
fn test_repository(dir: const u8[:]) {
    var file: u8[>..] = [];
    format(file, dir, "/sub/-file *.txt");
    var base: u8[>..] = [];
    var head: u8[>..] = [];
    var baseline = vcs::BaseJob {};
    for trust in [false, true] {
        base.clear();
        head.clear();
        vcs::start_base(baseline, file, trust);
        assert(vcs::pump_base(baseline, true) && baseline.success);
        base.append(baseline.data);
        head.append(baseline.branch);
        assert(base == "feature\n" && head == "feature");
    }
    vcs::start_base(baseline, file, false);
    let worker = baseline.pid;
    vcs::cancel_base(baseline);
    vcs::reap_jobs(true);
    assert(unix::hx_stop(worker, 0) < 0 && baseline.pid < 0 && baseline.fd < 0);
    assert(vcs::retiring.len == 0);
    var task = vcs::StatusTask {};
    vcs::start_status(task, dir, false);
    while !vcs::collect_status(task) { sleep_ms(1); }
    assert(task.valid && task.root == dir && task.failure.len == 0 && task.pid < 0 && task.fd < 0);
    var count = 0;
    vcs::status_rows(task.rows) { c =>
        if c.path == "sub/-file *.txt" {
            assert(c.staged == vcs::ChangeKind.Modified && c.unstaged == vcs::ChangeKind.Modified);
            count++;
        }
        if c.path == "untracked" { assert(c.unstaged == vcs::ChangeKind.Untracked); count++; }
        true
    };
    assert(count == 2);
    vcs::start_status(task, dir, false);
    let scan = task.pid;
    vcs::cancel_status(task);
    vcs::reap_jobs(true);
    assert(unix::hx_stop(scan, 0) < 0 && !task.complete && task.rows.len == 0);
    // A worker that fails in the middle of a row leaves none.
    var fd: i32[1] = [-1];
    task.pid = unix::hx_writer_start(fd[..]);
    if task.pid == 0 {
        let sent = vcs::send_part(fd[0], vcs::ROWS, "M");
        unix::hx_writer_exit(if sent { 1 } else { 2 });
    }
    task.fd = fd[0];
    while !vcs::collect_status(task) { sleep_ms(1); }
    assert(!task.valid && task.rows.len == 0);
    vcs::start_status(svc::status_task, dir, false);
    svc::suspend_git();
    assert(svc::status_task.pid < 0 && svc::status_task.fd < 0 && vcs::retiring.len == 0);
    assert(review::dirname("/file") == "/" && review::dirname("file") == ".");
    var workspace: u8[>..] = [];
    lsp::find_workspace(file, dir, "*.txt\x00.git", workspace, "sub");
    var sub: u8[>..] = [];
    format(sub, dir, "/sub");
    assert(workspace == sub);
    workspace.clear();
    var no_roots = toml::Tree {};
    service_source(no_roots, "[[language]]\nname='test'\nroots=['*.txt','.git']\nworkspace-lsp-roots=[]\n");
    lsp::workspace(no_roots, "test", file, dir, workspace, "sub");
    assert(workspace == dir);
    workspace.clear();
    var sub_root = toml::Tree {};
    service_source(sub_root, "[[language]]\nname='test'\nroots=['*.txt','.git']\nworkspace-lsp-roots=['sub']\n");
    lsp::workspace(sub_root, "test", file, dir, workspace);
    assert(workspace == sub);
    base.clear();
    var revision = review::ReviewRevision {};
    var failure: u8[>..] = [];
    assert(review::get_review_base(file, "main", revision, base, failure));
    assert(base == "base\n" && revision.branch == "feature");
    assert(revision.base_commit == revision.target_commit && revision.head_commit != revision.base_commit);
    var id: u8[>..] = [];
    assert(review::get_head_commit(file, id) && id == revision.head_commit);
    base.clear();
    assert(review::get_revision_file(file, "HEAD~1", base, failure) && base == "base\n");
    assert(!review::get_revision_file(file, "nonexistent", base, failure));
    file.clear(); format(file, dir, "/added");
    base.clear();
    assert(review::get_review_base(file, "main", revision, base, failure) && base.len == 0);
    file.clear(); format(file, dir, "/untracked");
    vcs::start_base(baseline, file, false);
    assert(vcs::pump_base(baseline, true) && !baseline.success && baseline.branch == head);
    vcs::cancel_base(baseline);
    print("Repository tests passed");
}

fn check_kind(s: const u8[:], expected: rpc::Kind) {
    var doc: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(s, doc, decoded);
    assert(err.len == 0 && rpc::classify(root) == expected);
}

fn test_object_order() {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let input = "{\"z\":0,\"x\":1,\"\\u0078\":[{\"b\":0,\"a\":3,\"b\":1}],\"\":2}";
    let root, err = json::parse(input, nodes, decoded);
    assert(err.len == 0);
    var out: u8[>..] = [];
    rpc::value(out, root);
    assert(out == "{\"z\":0,\"x\":1,\"x\":[{\"b\":0,\"a\":3,\"b\":1}],\"\":2}");
    for _ in 2 {
        json::order_objects(nodes);
        out.clear();
        rpc::value(out, root);
        assert(out == "{\"\":2,\"x\":[{\"a\":3,\"b\":1}],\"z\":0}");
        guard root else { assert(false); return; }
        assert(match root.val { Obj o => o.count == 3, _ => false, });
    }
}

fn test_wire_numbers() {
    // Opaque JSON data may contain adjacent u64 IDs that round to the
    // same IEEE double. Keep both integer variants distinct from floats.
    let values = "[-9223372036854775808,-1,0,1,1.0,9223372036854775807,9223372036854775808,9223372036854775809,18446744073709551614,18446744073709551615]";
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(values, nodes, decoded);
    assert(err.len == 0);
    var out: u8[>..] = [];
    rpc::value(out, root);
    assert(out == values);
    for a in 10 {
        for b in 10 { assert(svc::same_value(rpc::nth(root, a), rpc::nth(root, b)) == (a == b)); }
        let _, signed = json::as_i64(rpc::nth(root, a));
        let _, unsigned = json::as_u64(rpc::nth(root, a));
        assert(signed == (a < 6 && a != 4));
        assert(unsigned == (a >= 2 && a != 4));
    }
    let largest, valid = json::as_u64(rpc::nth(root, 9));
    assert(valid && largest == 18446744073709551615);
    compare_incoming(values);
    let extra = "[-0,18446744073709551616,-9223372036854775809,9223372036854775808.0,18446744073709551615e-19]";
    var more: json::WireNode[>..] = [];
    let numbers, error = json::parse(extra, more, decoded);
    assert(error.len == 0);
    for i in 5 {
        let _, ok = json::as_u64(rpc::nth(numbers, i));
        assert(!ok);
    }
    out.clear();
    rpc::value(out, rpc::first(numbers));
    assert(out == "-0.0");
    compare_incoming(extra);
}

fn test_jsonrpc() {
    test_wire_numbers();
    test_object_order();
    check_kind("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null,\"extra\":true}", rpc::Kind.Success);
    check_kind("{\"id\":4.0,\"result\":[{\"label\":\"résumé\",\"data\":[1,2]}]}", rpc::Kind.Success);
    check_kind("{\"id\":null,\"method\":\"request\",\"params\":{\"value\":3}}", rpc::Kind.Request);
    check_kind("{\"method\":\"notify\",\"params\":[1,2]}", rpc::Kind.Notification);
    check_kind("{\"method\":\"notify\",\"params\":null}", rpc::Kind.Notification);
    check_kind("{\"id\":3,\"result\":42,\"error\":{\"code\":-32603,\"message\":\"failure\"}}", rpc::Kind.Failure);
    check_kind("{\"id\":3,\"result\":42,\"error\":null}", rpc::Kind.Success);
    check_kind("{\"id\":3,\"method\":\"invalid\",\"params\":42}", rpc::Kind.Invalid);
    check_kind("{\"jsonrpc\":\"bad\",\"id\":3,\"method\":\"invalid\"}", rpc::Kind.Invalid);
    check_kind("{}", rpc::Kind.Invalid);
    var doc: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let s = "{\"id\":4.0,\"more\":[true,null,{},[],{\"title\":\"résumé\\n文\"}]}";
    let root, err = json::parse(s, doc, decoded);
    assert(err.len == 0 && rpc::integer(root, "id", -1) == 4);
    var encoded: u8[>..] = [];
    rpc::value(encoded, root);
    assert(encoded == s);
    encoded.clear();
    rpc::response(encoded, json::member(root, "id"), "true");
    check_kind(encoded, rpc::Kind.Success);
    encoded.clear();
    rpc::message(encoded, "textDocument/completion", "{}", 99);
    check_kind(encoded, rpc::Kind.Request);
}

fn test_framing() {
    let input = "\nstarting server\n\r\ncontent-length: 2\r\nX-Trace: ignored\r\n\r\n{}Content-Length: 4\r\n\r\nnull";
    let a, n = rpc::read_frame(input);
    assert(n == 2 && input[a..a + n] == "{}");
    for i in a + n {
        let off, _ = rpc::read_frame(input[..i]);
        assert(off == 0);
    }
    let b, m = rpc::read_frame(input[a + n..]);
    assert(m == 4 && a + n + b + m == input.len);
    for value in ["67108865", "18446744073709551615", "9999999999999999999999999", "-1"] {
        var msg: u8[>..] = [];
        format(msg, "Content-Length: ", value, "\r\n\r\n");
        let p, _ = rpc::read_frame(msg);
        assert(p < 0);
    }
    for bad in ["Content-Length: 2\r\n", "Content-Length: 4\r\n\r\n{}",
                "Content-Type: application/json\r\n\r\n",
                "Content-Length: 2\r\nContent-Length: 3\r\n\r\n{}"] {
        let p, _ = rpc::read_frame(bad, true);
        assert(p < 0);
    }
    var long: u8[>..] = [];
    long.resize(rpc::MAX_HEADER_BYTES + 1, '\n');
    let bounded, _ = rpc::read_frame("Content-Length: 100\r\n\r\n", false, 99);
    assert(bounded < 0);
    let sample = "{\"nested\":[[],{},\"\\\"[[[,,,,\",0],\"more\":true}";
    assert(rpc::fits_nodes(sample, 7) && !rpc::fits_nodes(sample, 6));
    let off, _ = rpc::read_frame(long);
    assert(off < 0);
}

fn queued_contains(wire: const rpc::Transport&, needle: const u8[:], start: i64 = 0) -> bool {
    for i in start..wire.packets.len {
        if find(rpc::packet_data(rpc::packets(wire)[i]), needle) >= 0 { return true; }
    }
    false
}

fn test_transport() {
    var wire = rpc::Transport {};
    assert(rpc::request(wire, lsp::Method.Hover, "{}") < 0);
    wire.handle = 1;
    let file = "file:///a.rs";
    for i in 1000 {
        var text: u8[>..] = [];
        format(text, i);
        assert(rpc::full_change(wire, file, i, text));
    }
    assert(wire.packets.len == 1 && rpc::packets(wire)[0].version == 999);
    assert(rpc::packets(wire)[0].data.len == 0 && wire.output_size == file.len + 3);
    let id = rpc::request(wire, lsp::Method.Hover, "{}");
    assert(id > 0 && wire.pending.len == 1);
    assert(rpc::full_change(wire, file, 1000, "last"));
    assert(wire.packets.len == 3);
    assert(rpc::cancel(wire, id) && rpc::packets(wire)[1].canceled);
    assert(rpc::take_request(wire, id).id == 0);
    let id2 = rpc::request(wire, lsp::Method.GotoDefinition, "{}");
    for i in wire.packets.len { rpc::discard_packet(wire, rpc::packets(wire)[i]); }
    wire.next = wire.packets.len;
    rpc::compact(wire);
    assert(rpc::cancel(wire, id2));
    assert(wire.packets.len == 1 && queued_contains(wire, "$/cancelRequest"));
    let id3 = rpc::request(wire, lsp::Method.Formatting, "{}");
    let timed_out = rpc::expire(wire, rpc::now() + 30000);
    assert(timed_out.id == id3 && wire.pending.len == 0);
    let d = dap::request(wire, dap_types::Command.Threads, "{}");
    assert(d > 0 && rpc::take_request(wire, d).command == dap_types::Command.Threads);
    assert(queued_contains(wire, "\"command\":\"threads\""));
    wire.handle = 0;
    rpc::disconnect(wire);
    assert(wire.output_size == 0 && wire.pending.len == 0);

    // One disconnected provider must not invalidate another provider's
    // pending copy, including when both streams have encoded a prefix.
    var other = rpc::Transport { handle: 2, .. };
    wire.handle = 1;
    var snapshot: u8[>..] = [];
    for _ in rpc::STREAM_THRESHOLD { snapshot.push('a'); }
    assert(rpc::full_change(wire, file, 1, snapshot));
    assert(rpc::full_change(other, file, 1, snapshot));
    assert(rpc::shared_texts.len == 1 && rpc::shared_texts[0].refs == 2);
    assert(rpc::fill_snapshot(wire, rpc::packets(wire)[0]));
    assert(rpc::fill_snapshot(other, rpc::packets(other)[0]));
    wire.handle = 0;
    rpc::disconnect(wire);
    assert(wire.output_size == 0 && rpc::shared_texts[0].refs == 1);
    assert(svc_pool::view(rpc::text_pool, rpc::packets(other)[0].text) == snapshot);
    other.handle = 0;
    rpc::disconnect(other);
    assert(other.output_size == 0 && rpc::shared_texts.len == 0);
    assert_reusable(rpc::text_pool);
}

fn test_snapshot_escapes() {
    fn check(text: const u8[:]) {
        var encoded: u8[>..] = [];
        json::format_string(encoded, text);
        assert(encoded.len == rpc::escaped_len(text) + 2);
        var actual: u8[>..] = [];
        rpc::write_string(actual, text);
        assert(actual == encoded);
        actual.clear();
        actual.push('"');
        var pos = 0;
        while pos < text.len {
            let end = min(text.len, pos + 13);
            rpc::write_escaped(actual, text[pos..end]);
            pos = end;
        }
        actual.push('"');
        assert(actual == encoded);
    }
    check("");
    for lane in 8 {
        for byte in 256 {
            var data: u8[>..] = [];
            data.resize(8 + lane, 'x');
            data[lane] = byte as u8;
            check(data);
        }
    }
    var all: u8[>..] = [];
    for k in 8 {
        for byte in 256 { all.push(byte as u8); }
        all.append("\x00\\\"\r\n\t🐍");
        check(all[..all.len - k]);
    }
}

fn test_snapshot_measurement() {
    var a = rpc::Transport { handle: 1, .. };
    var b = rpc::Transport { handle: 2, .. };
    let uri = "file:///shared";
    var source: u8[>..] = [];
    for _ in rpc::STREAM_THRESHOLD { source.append("\"\\\tα\n"); }
    let first = svc::revision();
    assert(rpc::full_change(a, uri, first, source, first));
    assert(rpc::full_change(b, uri, first, source, first));
    let original = rpc::packets(a)[0].text;
    assert(rpc::packets(b)[0].text == original && rpc::shared_texts.len == 1);
    // Expired budgets still advance by one chunk. No header has been sent,
    // so the first provider can replace this revision while the other one
    // continues measuring the same immutable bytes.
    assert(rpc::flush(a, 0) && a.more_output && rpc::packets(a)[0].data.len == 0);
    assert(rpc::shared_texts[0].measured == rpc::STREAM_THRESHOLD);
    assert(rpc::flush(b, 0) && b.more_output && rpc::packets(b)[0].data.len == 0);
    assert(rpc::shared_texts[0].measured == 2 * rpc::STREAM_THRESHOLD);
    source[0] = 'x';
    let second = svc::revision();
    assert(rpc::full_change(a, uri, second, source, second));
    assert(a.packets.len == 1 && rpc::shared_texts.len == 2);
    assert(svc_pool::view(rpc::text_pool, original)[0] == '"');
    let encoded = rpc::snapshot_size(original, -1);
    assert(encoded == rpc::escaped_len(source) + 1);
    assert(rpc::snapshot_size(original, 0) == encoded);
    assert(rpc::full_change(b, uri, second, source, second));
    assert(rpc::shared_texts.len == 1 && rpc::shared_texts[0].measured == 0);
    assert(rpc::shared_texts[0].refs == 2 && rpc::shared_texts[0].stamp == second);
    let next = rpc::packets(b)[0].text;
    assert(rpc::snapshot_size(next, -1) == encoded - 1);
    // An included disk-save snapshot is a separate ordering barrier even
    // when it shares both its text and measured Content-Length.
    var client = lsp::Client { initialized: true, send_save: true, save_text: true, .. };
    assert(lsp::notify_save(client, a, uri, svc_pool::view(rpc::text_pool, next), next));
    assert(rpc::shared_texts[0].refs == 3 && rpc::packets(a)[1].text == next);
    source[0] = 'y';
    let third = svc::revision();
    assert(rpc::full_change(a, uri, third, source, third));
    assert(a.packets.len == 3 && rpc::packets(a)[2].version == third);
    assert(svc_pool::view(rpc::text_pool, rpc::packets(a)[1].text)[0] == 'x');
    a.handle = 0;
    rpc::disconnect(a);
    assert(rpc::shared_texts.len == 1 && rpc::shared_texts[0].refs == 1);
    b.handle = 0;
    rpc::disconnect(b);
    assert(rpc::shared_texts.len == 0);
    assert_reusable(rpc::text_pool);
}

// helix-lsp/src/transport/tests.rs. The loopback peer in transport.py
// checks the complete JSON frames and intervening barriers on the wire.
fn flush_transport(wire: rpc::Transport&) {
    // Two escaped 18 MiB frames can take several seconds under QEMU.
    let deadline = rpc::now() + 20000;
    while rpc::queued(wire) && rpc::now() < deadline {
        assert(rpc::flush(wire));
        if rpc::queued(wire) { sleep_ms(1); }
    }
    assert(!rpc::queued(wire) && wire.output_size == 0);
}

fn test_full_transport(arg: const u8[:]) {
    let port, ok = parse_int(arg);
    assert(ok);
    var wire = rpc::Transport {};
    wire.handle = proc::tcp("127.0.0.1", port);
    assert(wire.handle > 0);
    let a = "file:///a.rs";
    let b = "file:///b.rs";
    var original: u8[>..] = [];
    original.resize(32767, 'x');
    original.append("🐈");
    for i in 128 { original.push(i as u8); }
    original.resize(original.len + 524288, 'z');
    assert(rpc::notification(wire, lsp::Notification.DidOpenTextDocument, "{}"));
    assert(rpc::full_change(wire, a, 0, original));
    // Measurement can span multiple CPU slices on a busy or emulated
    // machine. The 256 KiB output budget still guarantees a partial frame.
    let first_chunk = rpc::now() + 20000;
    loop {
        assert(rpc::flush(wire) && rpc::queued(wire));
        if rpc::packets(wire)[wire.next].offset > 0 { break; }
        assert(rpc::now() < first_chunk);
    }
    for version in 1..1000 {
        var text: u8[>..] = [];
        format(text, "a", version);
        assert(rpc::full_change(wire, a, version, text));
        if version == 1 { assert(rpc::full_change(wire, b, 1, "b1")); }
    }
    assert(wire.packets.len == wire.next + 3);

    var params: u8[>..] = [];
    params.append("{\"query\":\"");
    params.resize(params.len + 524288, 'y');
    params.append("\"}");
    let size = wire.output_size;
    let first = rpc::request(wire, lsp::Method.WorkspaceSymbol, params);
    assert(first == 1 && wire.output_size > size + 524288);
    assert(rpc::cancel(wire, first) && wire.output_size == size);
    assert(rpc::request(wire, lsp::Method.Hover, "{}") == 2);
    assert(rpc::full_change(wire, a, 1000, "a1000"));
    assert(rpc::full_change(wire, a, 1001, "a1001"));
    assert(rpc::notification(wire, lsp::Notification.DidSaveTextDocument, "{}"));
    assert(rpc::full_change(wire, a, 1002, ""));
    assert(rpc::notification(wire, lsp::Notification.DidCloseTextDocument, "{}"));
    flush_transport(wire);

    // Large notifications share immutable snapshots across providers.
    // The control-heavy JSON exceeds the entire 16 MiB test build's
    // stack reserve. Only one encoded packet should exist at a time.
    var client = lsp::Client { initialized: true, sync: lsp::TextSync.Incremental, save_text: true, .. };
    assert(lsp::did_open(client, wire, a, "rust", original, 1003));
    assert(lsp::did_save(client, wire, original));
    assert(rpc::shared_texts.len == 1 && rpc::shared_texts[0].refs == 2);
    var giant: u8[>..] = [];
    giant.resize(3 * 1024 * 1024, 1);
    giant.append("🐈\n");
    assert(lsp::did_change(client, wire, giant, 1004, 0, [lsp::single_change(original, giant)], original));
    assert(lsp::notify_open(client, wire, b, "rust", giant, 8));
    assert(rpc::shared_texts.len == 2 && rpc::shared_texts[1].refs == 2);
    lsp::notify_close(wire, svc_pool::bytes(client.uri));
    lsp::detach(client);
    flush_transport(wire);
    assert(rpc::shared_texts.len == 0);
    assert_reusable(rpc::text_pool);

    let partial = rpc::request(wire, lsp::Method.WorkspaceSymbol, params);
    assert(partial == 3 && rpc::flush(wire) && rpc::queued(wire));
    assert(rpc::packets(wire)[wire.next].pos > 0);
    assert(rpc::cancel(wire, partial));
    assert(rpc::request(wire, lsp::Method.Shutdown, "{}") == 4);
    flush_transport(wire);
    var reply: u8[>..] = [];
    let deadline = rpc::now() + 3000;
    while !rpc::receive(wire, reply) && rpc::now() < deadline { sleep_ms(1); }
    check_kind(reply, rpc::Kind.Success);
    rpc::disconnect(wire);
    assert_reusable(rpc::packet_pool);
    assert_reusable(rpc::output_pool);
    print("Deferred document changes, partial writes and cancellation passed");
}

fn check_position(text: const u8[:], row: i64, col: i64, expected: i64) {
    var starts: i64[>..] = [];
    lsp::index_document(text, starts);
    for encoding in [lsp::OffsetEncoding.Utf8, lsp::OffsetEncoding.Utf16, lsp::OffsetEncoding.Utf32] {
        let doc = lsp::Document { text, starts, encoding };
        assert(lsp::lsp_pos_to_pos(doc, lsp::Position { row, col }) == expected);
    }
}

fn test_compact_indexes() {
    var text: u8[>..] = [];
    for _ in 28 { text.append("a\r\né\r\n🐈\rx\n\n"); }
    var full: i64[>..] = [];
    var sampled: i64[>..] = [];
    lsp::index_document(text, full);
    for threshold in [1, 16, 17, 47, 64, 139] {
        lsp::index_document(text, sampled, threshold);
        assert(sampled.len == 9 && lsp::indexed_lines(sampled) == full.len);
        for at, row in full {
            assert(lsp::indexed_start(text, sampled, row) == at);
            assert(lsp::indexed_start(text, full, row) == at);
        }
        for encoding in [lsp::OffsetEncoding.Utf8, lsp::OffsetEncoding.Utf16, lsp::OffsetEncoding.Utf32] {
            let a = lsp::Document { text, full, encoding };
            let b = lsp::Document { text, sampled, encoding };
            for i in text.len + 1 {
                let p = lsp::pos_to_lsp_pos(a, i);
                assert(lsp::pos_to_lsp_pos(b, i) == p);
                assert(lsp::lsp_pos_to_pos(a, p) == lsp::lsp_pos_to_pos(b, p));
            }
        }
    }
    var pool = slice_pool<u8> {};
    let _ = alloc_copy(pool, "abcdeXXXXXfghij");
    free_slice(pool, pool.items[5..10]);
    // Test placement on fragmented storage without claiming or modifying
    // the free run. A subsequent real allocation must still get the hole.
    assert(pooled::fits(pool, 5, 15) && !pooled::fits(pool, 6, 15));
    assert(pooled::fits(pool, 10, 15, 0, 5) && !pooled::fits(pool, 11, 15, 0, 5));
    assert(!pooled::fits(pool, 6, 15, 10, 5));
    let _ = alloc_copy(pool, "12345");
    assert(pool.items == "abcde12345fghij");
}

fn test_positions() {
    check_position("", 0, 0, 0);
    check_position("", 1, 0, 0);
    check_position("\n\n", 1, 1, 1);
    check_position("\n\n", 3, 0, 2);
    check_position("test\n\n\n\ncase", 4, 3, 11);
    check_position("test\n\n\n\ncase", 4, 5, 12);
    check_position("", 4294967295, 4294967295, 0);
    check_position("a\r\nb\rc", 0, 8, 1);
    check_position("a\r\nb\rc", 2, 0, 5);
    let text = "é🐈😀🦆\r\nαβ́\r文\n";
    var starts: i64[>..] = [];
    lsp::index_document(text, starts);
    for encoding in [lsp::OffsetEncoding.Utf8, lsp::OffsetEncoding.Utf16, lsp::OffsetEncoding.Utf32] {
        let doc = lsp::Document { text, starts, encoding };
        for c, i in text {
            if (c & 192) == 128 || (c == '\n' && i > 0 && text[i - 1] == '\r') { continue; }
            let p = lsp::pos_to_lsp_pos(doc, i);
            assert(lsp::lsp_pos_to_pos(doc, p) == i);
            assert(lsp::advance_position(lsp::Position {}, text[..i], encoding) == p);
        }
    }
    var url: u8[>..] = [];
    var file: u8[>..] = [];
    lsp::encode_uri("/a b/🐈#?.rs", url);
    assert(url == "file:///a%20b/%F0%9F%90%88%23%3F.rs");
    assert(lsp::decode_uri(url, file) && file == "/a b/🐈#?.rs");
    file.clear();
    assert(lsp::decode_uri("file:///a//b/%2E/c/../d/", file) && file == "/a/b/d");
    assert(!lsp::decode_uri("file:///bad%00name", file));
    assert(!lsp::decode_uri("https://example.com", file));
    assert(lsp::find_completion_range("hello 🐈alphabet", true, 12) == hx::range(10, 18));
}

fn edit(x: i64, y: i64, a: i64, b: i64, value: const u8[:]) -> lsp::TextEdit {
    lsp::TextEdit { lsp::Range { lsp::Position { x, y }, lsp::Position { a, b } }, value }
}

fn check_edits(text: const u8[:], edits: const lsp::TextEdit[:], expected: const u8[:]) {
    var starts: i64[>..] = [];
    lsp::index_document(text, starts);
    let doc = lsp::Document { text, starts, lsp::OffsetEncoding.Utf16 };
    var changes: diff::Change[>..] = [];
    var data: u8[>..] = [];
    lsp::generate_transaction_from_edits(doc, edits, changes, data);
    var out: u8[>..] = [];
    var pos = 0;
    for c in changes {
        out.append(text[pos..c.start]);
        out.append(data[c.a..c.b]);
        pos = c.end;
    }
    out.append(text[pos..]);
    assert(out == expected);
}

fn test_edits() {
    check_edits("[\n\"🇺🇸\",\n\"🎄\",\n]", [edit(0, 1, 1, 0, "\n  "), edit(1, 7, 2, 0, "\n  ")],
                "[\n  \"🇺🇸\",\n  \"🎄\",\n]");
    check_edits("abcdef", [edit(0, 4, 0, 5, "Z"), edit(0, 0, 0, 3, "X"), edit(0, 2, 0, 4, "Y")], "XdZf");
    check_edits("abcdef", [edit(0, 4, 0, 5, "Y"), edit(0, 0, 0, 1, "X")], "XbcdYf");
    check_edits("abcdef", [edit(0, 0, 0, 6, "abc-def")], "abc-def");
    check_edits("x", [edit(0, 0, 0, 0, "a"), edit(0, 0, 0, 0, "b")], "abx");
    check_edits("x", [], "x");
    // All coordinates clamp to the same gap. Sort by protocol order,
    // preserving the wire order within each equal start position.
    check_edits("x", [edit(7, 0, 7, 0, "e"), edit(0, 9, 0, 9, "c"), edit(0, 9, 0, 9, "d"),
                      edit(0, 2, 0, 2, "b"), edit(0, 1, 0, 1, "a")], "xabcde");
    var text: u8[>..] = [];
    var expected: u8[>..] = [];
    var edits: lsp::TextEdit[>..] = [];
    for i in 4096 {
        text.append("💡abcdef");
        expected.append("💡xydef");
        let p = (i * 5417 % 4096) * 8 + 2;
        edits.push(edit(0, p, 0, p + 3, "xy"));
    }
    check_edits(text, edits, expected);

    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse("[{\"range\":{\"start\":{\"line\":0,\"character\":2},\"end\":{\"line\":0,\"character\":0}},\"newText\":\"discard\"},{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":2}},\"newText\":\"B\"}]", nodes, decoded);
    assert(err.len == 0);
    edits.clear();
    assert(lsp::read_edits(list, edits));
    check_edits("abc", edits, "aBc");
}

fn test_pool_copy() {
    var pool = slice_pool<u8> {};
    var active = svc_pool::Span {};
    var other = svc_pool::Span {};
    let text = "abcdefghijk";
    assert(svc_pool::copy_until(pool, active, text, 4, 16, 0) == svc_pool::Copy.Pending);
    assert(svc_pool::view(pool, active) == "abcd");
    svc_pool::replace(pool, other, "1234");
    assert(svc_pool::copy_until(pool, active, text, 4, 16, 0) == svc_pool::Copy.NoSpace);
    svc_pool::release(pool, active);
    assert(svc_pool::view(pool, other) == "1234");
    // Reserve a free run before an interleaved writer claims the tail.
    assert(svc_pool::copy_until(pool, active, "ABCD", 2, 16, 0) == svc_pool::Copy.Pending);
    assert(active.at == 0 && active.capacity == 4 && active.len == 2);
    svc_pool::replace(pool, other, "567890");
    assert(svc_pool::copy_until(pool, active, "ABCD", 2, 16, -1) == svc_pool::Copy.Ready);
    assert(svc_pool::view(pool, active) == "ABCD" && svc_pool::view(pool, other) == "567890");
    svc_pool::release(pool, active);
    svc_pool::release(pool, other);
    // Copy across the final free run and into new storage in one turn.
    assert(svc_pool::copy_until(pool, active, text, 6, 16, 0) == svc_pool::Copy.Pending);
    assert(svc_pool::copy_until(pool, active, text, 6, 16, -1) == svc_pool::Copy.Ready);
    assert(active.at == 0 && svc_pool::view(pool, active) == text);
    svc_pool::release(pool, active);
    // Keep an empty middle part, then resume a fragment across the old end.
    assert(svc_pool::copy_part(pool, active, "abc", 0, 15, 5, 16, 0) == svc_pool::Copy.Pending);
    assert(svc_pool::copy_part(pool, active, "abc", 0, 15, 5, 16, 0) == svc_pool::Copy.Ready);
    assert(svc_pool::copy_part(pool, active, "", 3, 15, 5, 16, 0) == svc_pool::Copy.Ready);
    assert(svc_pool::copy_part(pool, active, "defghijklmno", 3, 15, 5, 16, 0) == svc_pool::Copy.Pending);
    assert(svc_pool::view(pool, active) == "abcdefgh");
    assert(svc_pool::copy_part(pool, active, "defghijklmno", 3, 15, 5, 16, -1) == svc_pool::Copy.Ready);
    assert(svc_pool::view(pool, active) == "abcdefghijklmno");
    svc_pool::release(pool, active);
    assert_reusable(pool);
}

fn test_pool_replacement() {
    test_pool_copy();
    var pool = slice_pool<u8> {};
    let a = pooled::replace_bytes(pool, 0, 0, ["ab", "cdef"], 16);
    let b = pooled::replace_bytes(pool, 0, 0, ["g", "hi", "j"], 16);
    let c = pooled::replace_bytes(pool, 0, 0, ["klmnop"], 16);
    assert(a == 0 && b == 6 && c == 10 && pool.items == "abcdefghijklmnop");
    assert(pooled::replace_bytes(pool, b, 4, ["too", "wide"], 16) < 0);
    assert(pool.items == "abcdefghijklmnop");
    let empty: const u8[:][0] = [];
    assert(pooled::replace_bytes(pool, a, 6, empty, 16) >= 0);
    // Expanding the middle record now needs the released prefix. The
    // growth starts before the old run and must not overwrite the suffix.
    let moved = pooled::replace_bytes(pool, b, 4, ["0123", "", "456789"], 16);
    assert(moved == 0 && pool.items == "0123456789klmnop");
    assert(pooled::replace_bytes(pool, moved, 10, ["ST"], 16) == moved);
    let reused = pooled::replace_bytes(pool, 0, 0, ["UVW", "XYZ"], 16);
    assert(reused == 2 && pool.items[..8] == "STUVWXYZ" && pool.items[c..] == "klmnop");
    let tail = pooled::replace_bytes(pool, c, 6, ["ab", "cdefgh", "ijk"], 24);
    assert(tail == c && pool.items[c..] == "abcdefghijk");
}

fn compare_incoming(data: const u8[:]) {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(data, nodes, decoded);
    let id = incoming::claim(data.len);
    assert(id > 0);
    var result = incoming::Result.Pending;
    var steps = 0;
    while result == incoming::Result.Pending {
        result = incoming::step(data, 0);
        steps++;
        assert(steps <= data.len + 2);
    }
    assert((err.len == 0) == (result == incoming::Result.Ready));
    if err.len == 0 {
        assert(incoming::nodes.len == nodes.len);
        var original: u8[>..] = [];
        var fragment: u8[>..] = [];
        rpc::value(original, root);
        rpc::value(fragment, incoming::node(0));
        assert(original == fragment);
        assert(incoming::node(0) != null);
    }
    incoming::release(id);
}

fn test_deferred_completion() {
    fn decode(bytes: const u8[:], limit: i64) -> incoming::Result {
        let ticket = incoming::claim(bytes.len);
        assert(ticket > 0);
        incoming::packet.state.limit = limit;
        incoming::expect_completion(5);
        incoming::expect_completion(7);
        var state = incoming::Result.Pending;
        while state == incoming::Result.Pending { state = incoming::step(bytes, 0); }
        incoming::release(ticket);
        state
    }

    var item: u8[>..] = [];
    item.append("{\"label\":\"red\", \"kind\":16, \"deprecated\":true, \"tags\":[1], \"preselect\":true,\n");
    item.append("\"filterText\":\"r\", \"sortText\":\"x\", \"documentation\":{\"kind\":\"plaintext\",\"value\":\"#ff0000\"},\n");
    item.append("\"data\":[1,2,null,true,false,{\"escaped\":\"\\u00df\"}],\"insertText\":\"red()\",\"textEdit\":{\"x\":4}}");
    for form in 2 {
        var body: u8[>..] = [];
        if form == 0 { body.append("{\"id\":7.0,\"result\":["); }
        else { body.append("{\"result\":{\"items\":["); }
        format(body, item, ",  \n", item);
        if form == 0 { body.append("]}"); }
        else { body.append("],\"isIncomplete\":true},\"id\":5}"); }
        assert(!rpc::fits_nodes(body, 36));
        assert(decode(body, 36) == incoming::Result.Ready);
        assert(incoming::nodes.len < 36 && incoming::packet.report_offsets.len == 2);
        let option .= rpc::first(incoming::node(incoming::packet.state.report));
        assert(rpc::string(option, "label") == "red" && rpc::string(option, "sortText") == "x");
        assert(rpc::string(option, "filterText") == "r" && rpc::boolean(option, "preselect"));
        assert(lsp::completion_style(option, rpc::integer(option, "kind")) == 0x1ff0000);
        assert(json::member(option, "data") == null && json::member(option, "textEdit") == null);
        assert(incoming::array_item(body, 0) == item && incoming::array_item(body, 1) == item);
    }
    // A reply to another request can use the same result shape. In
    // either member order all of its fields must reach the consumer.
    for body in ["{\"result\":[{\"data\":[1,2]}],\"id\":6}", "{\"id\":6,\"result\":[{\"data\":[1,2]}]}"] {
        assert(decode(body, 16) == incoming::Result.Ready);
        let option .= rpc::first(incoming::node(incoming::packet.state.report));
        assert(rpc::number(rpc::nth(json::member(option, "data"), 1)) == 2);
    }
    for bad in ["[1,]", "false1", "1.2.3", "\"\\u123G\"", "[{\"x\":1} {}]", "[\"\\XX\"]"] {
        var bytes: u8[>..] = [];
        format(bytes, "{\"id\":5,\"result\":[{\"data\":", bad, "}]}");
        assert(decode(bytes, 32) == incoming::Result.Invalid);
    }
    assert(decode("{\"id\":5,\"result\":[{\"data\":[1,2,3,4,5,6]}]}", 7) == incoming::Result.Overflow);
}

fn test_diagnostic_fields() {
    // A provisional completion may turn out to be a pull report once
    // its ID arrives. The full replay must populate every item's spans.
    let packet = "{\"result\":{\"items\":[{\"data\":true,\"code\":0},{\"code\":null,\"data\":\"escaped\\n\"},{},";
    var bytes: u8[>..] = [];
    bytes.append(packet);
    bytes.append("{\"data\":[1,2],\"code\":\"A\"},{\"code\":-1,\"data\":0.125}]},\"id\":9}");
    let ticket = incoming::claim(bytes.len);
    incoming::expect_completion(10);
    var result = incoming::Result.Pending;
    while result == incoming::Result.Pending { result = incoming::step(bytes, 0); }
    assert(result == incoming::Result.Ready && incoming::packet.fields.len == 5);
    let code = ["0", "null", "", "\"A\"", "-1"];
    let data = ["true", "\"escaped\\n\"", "", "[1,2]", "0.125"];
    for field, i in incoming::packet.fields {
        assert(bytes[field.code..field.code_end] == code[i]);
        assert(bytes[field.data..field.data_end] == data[i]);
    }
    incoming::release(ticket);
}

fn test_incoming() {
    test_deferred_completion();
    test_diagnostic_fields();
    for lane in 8 {
        for byte in 256 {
            let word = (byte as u64) << (lane * 8);
            let bit = (128 as u64) << (lane * 8);
            const ALL: u64 = 0x8080808080808080;
            assert(lanes::control(word) == (if byte < 32 { ALL } else { ALL ^ bit }));
            assert(lanes::zero(word) == (if byte == 0 { ALL } else { ALL ^ bit }));
            var sample: u8[>..] = [];
            sample.append("\"01234567nnnnnnnnn\"");
            sample[1 + lane] = byte as u8;
            compare_incoming(sample);
        }
    }
    for s in ["", " ", "[]", " \n{ }\t", "1", "1.25", "-3.141e+28", "0e8", "false", "null", "true",
              "\"str\"", "\"abc\\n\\u01e7\\ud83d\\ude80\\\\\"", "0.12.1", "tru", "falsE", "nulx", "true,", "+1",
              "[1 2]", "nope", "0x1", "[1,]", "[}", "{\"key\"}", "{\"x\":true,}", "{\"x\" []}", "[,]",
              "{\"x\":1,\"x\":2}", "{}", "{:", "\"\\XX\"", "\"\\u1\"", "\"\\u123G\"", "\"xx\nab\"",
              "\"abc\\\"", "\"abc\\", "{ \"a\":2, \"\": [false, null, true, {\"x\\ny\":{\"z\":[]}}] }  "] {
        compare_incoming(s);
    }
    for k in 13 {
        var huge: u8[>..] = [];
        huge.append("[\"");
        huge.resize(incoming::QUANTUM + 2 - k, 'a');
        huge.append("\\ud83d\\ude80\\u1234\\n\\\"💚");
        huge.resize(2 * incoming::QUANTUM + k, 'x');
        huge.append("\",\"y\"]");
        compare_incoming(huge);
    }
    var large: u8[>..] = [];
    large.append("{\"outer\":[");
    for i in 4096 {
        if i > 0 { large.push(','); }
        format(large, "{\"item\":", i, ",\"name\":\"测试\\n\", \"values\":[3,4,0.5,-8]}");
    }
    large.append("]}");
    compare_incoming(large);
    large.pop_n(1);
    compare_incoming(large);
    large.clear();
    large.resize(70000, ' ');
    large.append("[1,2]");
    compare_incoming(large);
    large.clear();
    large.resize(16384, '[');
    large.resize(32768, ']');
    compare_incoming(large);
}

// Feed complete frames without touching an OS descriptor. An expired
// deadline makes one decode slice per call, even on very fast machines.
// Marks appear only for the servers of an open document.
fn serving_connection(id: i64) -> svc::Connection {
    let _ = svc::allocate_connection();
    let c = svc::connections[svc::connections.len - 1];
    c.client.id = id;
    svc::associate(svc::foreground, id);
    c
}

fn finish_large(c: svc::Connection) {
    var count = 0;
    loop {
        let _ = svc::next_frame(c, 0);
        count++;
        assert(count < 3000);
        if c.wire.decode_ticket == 0 { break; }
    }
    assert(!c.wire.failed && count > 1);
}

fn test_incoming_transport() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    var text: u8[>..] = [];
    var items: u8[>..] = [];
    items.append("[ \n");
    for i in 1024 {
        text.append("🚀abc ");
        if i > 0 { items.push(','); }
        format(items, "{\"range\":{\"start\":{\"line\":0,\"character\":", i * 6 + 2,
            "},\"end\":{\"line\":0,\"character\":", i * 6 + 5, "}},",
            "\"message\":\"item ", i, " \\ud83d\\ude80\",\"severity\":1}");
    }
    items.push(']');
    svc::sync("/large.rs", text, "rust", "/");
    var two = svc::Process {};
    let c = serving_connection(601);
    let other = svc::Connection { two.client, two.wire, two.files };
    c.client.encoding = lsp::OffsetEncoding.Utf16;
    c.wire.handle = 1;
    other.wire.handle = 2;
    let prefix = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///large.rs\",";
    let tail = "{\"jsonrpc\":\"2.0\",\"method\":\"fixture/check\",\"id\":77}";
    var message: u8[>..] = [];
    format(message, prefix, "\"diagnostics\":", items, "}}");
    var frames: u8[>..] = [];
    rpc::frame(frames, message);
    rpc::frame(frames, tail);
    rpc::restore_input(c.wire, frames);
    let revision = svc::report_counts.revision;
    assert(!svc::next_frame(c, 0));
    let ticket = c.wire.decode_ticket;
    assert(ticket != 0 && svc::transport_timeout(40) == 0 && c.wire.consumed == 0);
    // A second large frame waits for the arena, but an independent small
    // request still receives a reply while the first frame is unfinished.
    rpc::frame(frames, tail);
    rpc::frame(frames, message);
    rpc::restore_input(other.wire, frames);
    assert(svc::next_frame(other, 0) && queued_contains(other.wire, "\"id\":77"));
    assert(!svc::next_frame(other, 0) && other.wire.decode_ticket == 0);
    assert(incoming::packet.state.ticket == ticket);
    other.wire.handle = 0;
    rpc::disconnect(other.wire);
    // A blocking request can take over without losing or duplicating the
    // partial notification or the complete packet behind it.
    var raw: u8[>..] = [];
    assert(rpc::receive(c.wire, raw) && raw == message);
    assert(incoming::packet.state.ticket == 0 && c.wire.decode_ticket == 0);
    rpc::frame(frames, raw);
    rpc::restore_input(c.wire, frames);
    assert(!svc::next_frame(c, 0) && c.wire.decode_ticket != ticket);
    while svc::staging.work.ticket != c.wire.decode_ticket {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0 && c.wire.consumed == 0 && svc::report_counts.revision == revision);
    }
    assert(svc::staging.work.next > 0 && svc::diagnostic_records().entries.len == 0);
    // Unversioned reports restart on the latest document. A UTF-16 offset
    // inside the newly shifted surrogate pair maps to the leading byte.
    var changed: u8[>..] = [];
    changed.push('x');
    changed.append(text);
    svc::sync("/large.rs", changed, "rust", "/");
    finish_large(c);
    assert(svc::workspace_diagnostics() == [1024, 0, 0, 0]);
    assert(svc::diagnostic_records().entries.len == 1024 && svc::diagnostic_records().entries[0].start == 1);
    assert(svc::diagnostic_at(1) == "item 0 🚀");
    assert(svc::report_body(svc::reports[0]) == items);
    assert(svc::next_frame(c, 0) && queued_contains(c.wire, "\"id\":77"));
    assert(c.wire.consumed == c.wire.input.len);
    // A versioned frame that goes stale while mapping cannot restore the
    // old positions after an edit.
    message.clear();
    format(message, prefix, "\"version\":", svc::buffer.version, ",\"diagnostics\":", items, "}}");
    rpc::frame(frames, message);
    rpc::restore_input(c.wire, frames);
    let old = svc::report_counts.revision;
    assert(!svc::next_frame(c, 0));
    while svc::staging.work.ticket != c.wire.decode_ticket {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0);
    }
    svc::sync("/large.rs", text, "rust", "/");
    assert(!svc::next_frame(c, 0));
    assert(c.wire.decode_ticket == 0 && svc::report_counts.revision == old);

    // Pull publication preserves resultId and the normal cancellation guard.
    let index = svc::foreground;
    svc::associate(index, c.client.id);
    let slot = svc::pull_slot(index, c.client.id);
    assert(slot >= 0);
    for pass in 2 {
        let r = rpc::Request { subject: index, version: svc::buffer.version, .. };
        let request = rpc::request(c.wire, lsp::Method.DocumentDiagnostic, "{}", r);
        assert(request > 0);
        svc::providers(svc::documents[index])[slot].pull.pending = request;
        message.clear();
        format(message, "{\"jsonrpc\":\"2.0\",\"id\":", request, ",\"result\":{\"kind\":\"full\",\"resultId\":\"r",
                        pass, "\",\"items\":", items, "}}");
        rpc::frame(frames, message);
        rpc::restore_input(c.wire, frames);
        assert(!svc::next_frame(c, 0));
        if pass > 0 { svc::cancel_pull(c.client, c.wire, index); }
        finish_large(c);
        let state = svc::providers(svc::documents[index])[slot].pull;
        assert(state.pending == 0 && state.has_previous && svc::stored(state.previous) == "r0");
        assert(svc::diagnostic_records().entries.len == 1024 && svc::diagnostic_records().entries[0].start == 4);
    }
    svc::forget_provider(c.client.id);
    // Malformed large JSON produces a parse error, then resumes at the
    // next header. Disconnecting mid-frame also releases the decoder.
    message.pop_n(1);
    rpc::frame(frames, message);
    rpc::frame(frames, tail);
    rpc::restore_input(c.wire, frames);
    finish_large(c);
    assert(queued_contains(c.wire, "Parse error") && svc::next_frame(c, 0));
    rpc::frame(frames, message);
    rpc::restore_input(c.wire, frames);
    assert(!svc::next_frame(c, 0) && incoming::packet.state.ticket != 0);
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    assert(incoming::packet.state.ticket == 0 && svc::transport_timeout(40) == 40);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

// helix-term/src/application/diagnostic_batch.rs, including the wire
// boundaries between the interactive loop and synchronous requests.
fn test_ready_reports() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    svc::sync("/open", "abc", "rust", "/");
    let c = serving_connection(603);
    c.wire.handle = 1;
    var packet: u8[>..] = [];
    let request = "{\"jsonrpc\":\"2.0\",\"method\":\"fixture/check\",\"id\":77}";
    let note = "{\"jsonrpc\":\"2.0\",\"method\":\"fixture/other\"}";
    let invalid = "{\"method\":\"textDocument/publishDiagnostics\",\"params\":{}}";
    let malformed = "{\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///a\",\"version\":1,\"diagnostics\":[{\"message\":\"missing range\"}]}}";
    fn report(name: const u8[:], message: const u8[:], version: const u8[:] = "1", padding: i64 = 0) {
        var body: u8[>..] = [];
        format(body, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///", name, "\",");
        if version.len > 0 { format(body, "\"version\":", version, ","); }
        body.append("\"diagnostics\":[");
        if message.len != 0 {
            body.append("{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},");
            format(body, "\"message\":\"", message, "\"}");
        }
        body.append("]}}");
        if padding > 0 { body.resize(body.len + padding, ' '); }
        rpc::frame(packet, body);
    }
    fn step() {
        assert(svc::next_frame(c, 0));
        assert(!c.wire.failed);
    }
    fn contains_report(name: const u8[:], message: const u8[:]) -> bool {
        let id = svc::report_for(name, c.client.id, "");
        id >= 0 && find(svc::report_body(svc::reports[id]), message) >= 0
    }

    report("a", "old");
    report("b", "other");
    report("a", "newer", "2");
    report("a", "");
    rpc::restore_input(c.wire, packet);
    let initial = svc::report_counts.revision;
    step();
    assert(svc::report_counts.revision == initial && c.wire.reports.remaining == 3);
    step();
    assert(svc::reports.len == 1 && contains_report("/b", "other"));
    step();
    assert(contains_report("/a", "newer"));
    step();
    assert(svc::reports.len == 1 && c.wire.consumed == c.wire.input.len);
    // Absent and null versions share a key. An explicit -1 is distinct.
    report("a", "one", "");
    report("a", "two", "-1");
    report("\\u0061", "three", "null");
    rpc::restore_input(c.wire, packet);
    step();
    assert(svc::reports.len == 1);
    step();
    assert(contains_report("/a", "two"));
    step();
    assert(contains_report("/a", "three"));
    for barrier in [request, note, invalid, malformed] {
        report("a", "before");
        rpc::frame(packet, barrier);
        report("a", "after");
        rpc::restore_input(c.wire, packet);
        step();
        assert(contains_report("/a", "before"));
        step();
        assert(contains_report("/a", "before"));
        step();
        assert(contains_report("/a", "after"));
    }
    // A malformed replacement is also a barrier on either side of
    // different keys. It cannot remove a valid report.
    report("b", "left");
    rpc::frame(packet, malformed);
    report("b", "right");
    rpc::restore_input(c.wire, packet);
    step();
    assert(contains_report("/b", "left"));
    step();
    assert(contains_report("/a", "after"));
    step();
    assert(contains_report("/b", "right"));

    for _ in 63 { report("a", "hidden"); }
    report("a", "last");
    report("a", "next batch");
    rpc::restore_input(c.wire, packet);
    let before = svc::report_counts.revision;
    for _ in 63 { step(); assert(svc::report_counts.revision == before); }
    step();
    assert(contains_report("/a", "last"));
    step();
    assert(contains_report("/a", "next batch"));

    report("a", "delivered");
    report("b", "taken");
    report("b", "following");
    rpc::restore_input(c.wire, packet);
    step();
    assert(diagnostic_batch::discarded(c.wire.reports));
    var body: u8[>..] = [];
    assert(rpc::receive(c.wire, body) && find(body, "taken") > 0);
    assert(c.wire.reports.remaining == 0);
    rpc::frame(packet, body);
    rpc::frame(packet, note);
    rpc::restore_input(c.wire, packet);
    step();
    assert(contains_report("/b", "taken"));
    step();
    step();
    assert(contains_report("/b", "following"));

    // A large head yields to input during decoding. Its replacement
    // can still suppress the mapping, sorting and publication stages.
    report("open", "obsolete", "", 65536);
    report("open", "latest", "");
    rpc::restore_input(c.wire, packet);
    let start = svc::report_counts.revision;
    finish_large(c);
    assert(svc::report_counts.revision == start && svc::diagnostic_at(0) == "");
    step();
    assert(svc::diagnostic_at(0) == "latest" && c.wire.consumed == c.wire.input.len);
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

fn test_diagnostic_order() {
    var d = diagnostic::Diagnostics {};
    let id_z = diagnostic::store(d, "zz");
    let id_a = diagnostic::store(d, "aa");
    // Interleaved cycles, odd-length passes and exact ties. Optional
    // severities sort from None through Hint to Error, then provider.
    for i in 1025 {
        let start = (i * 17) % 1025;
        for kind in [0, 1, 2, 3, 4, 5, 6, 7] {
            d.entries.push(diagnostic::Diagnostic {
                start: start, end: start + 1, line: kind,
                level: if kind < 4 { kind + 1 } else { 1 }, level_present: kind != 4,
                server: if kind < 5 { 9 } else { 4 },
                identifier: if kind == 5 { id_z } else { id_a }, ..
            });
        }
    }
    var order = ordering::Order {};
    var turns = 0;
    while !diagnostic::order_until(d, order, 0) { turns++; assert(turns < 500); }
    assert(turns > 100);
    for i in 1025 {
        for kind, j in [4, 3, 2, 1, 6, 7, 5, 0] {
            let item = d.entries[i * 8 + j];
            assert(item.start == i && item.line == kind);
        }
    }
    ordering::reset(order);
    assert(diagnostic::order_until(d, order, -1) && order.width == 0);
}

fn test_large_diagnostic_merge() {
    var previous = diagnostic::Diagnostics {};
    var fresh = diagnostic::Diagnostics {};
    var retained = diagnostic::Diagnostics {};
    var state = diagnostic::Merge {};
    var payload: u8[>..] = [];
    payload.resize(2 * diagnostic::COPY_BYTES + 5, 'x');
    payload[diagnostic::COPY_BYTES] = 'y';
    let header = diagnostic::store(previous, "id");
    let file = diagnostic::store(previous, "/same");
    for i in [0, 2] {
        previous.entries.push(diagnostic::Diagnostic {
            start: i, end: i + 1, line: 0, server: 41, identifier: header, source_present: true, path: file,
            message: diagnostic::store(previous, payload),
            source: diagnostic::store(previous, "lint"),
            tags: diagnostic::store(previous, payload), ..
        });
    }
    fresh.entries.push(diagnostic::Diagnostic {
        start: 1, end: 2, line: 0, server: 42, path: diagnostic::store(fresh, "/same"),
        message: diagnostic::store(fresh, "hello"),
        code: diagnostic::store(fresh, payload), data: diagnostic::store(fresh, payload), ..
    });
    let pending = diagnostic::Publication.Pending;
    for _ in 2 {
        assert(diagnostic::combine(previous, "/same", 42, "", fresh, "", state, retained, 0) == pending);
        assert(state.partial == 0 && retained.entries.len == 0);
        diagnostic::reset(state, retained);
        assert(state.partial < 0 && retained.data.len == 0 && state.headers.count == 0);
    }
    var turns = 0;
    var status = pending;
    while status == pending {
        status = diagnostic::combine(previous, "/same", 42, "", fresh, "", state, retained, 0);
        turns++;
        assert(turns <= 24);
    }
    assert(turns >= 12 && status == diagnostic::Publication.Combined && retained.entries.len == 3);
    for row, i in retained.entries {
        assert(row.start == i && diagnostic::field(retained, row.path) == "/same");
        if i == 1 {
            assert(diagnostic::field(retained, row.message) == "hello");
            assert(diagnostic::field(retained, row.data) == payload);
            assert(diagnostic::field(retained, row.code) == payload);
        } else {
            assert(row.identifier == retained.entries[0].identifier && row.path == retained.entries[0].path);
            assert(diagnostic::field(retained, row.source) == "lint");
            assert(diagnostic::field(retained, row.message) == payload && diagnostic::field(retained, row.tags) == payload);
        }
    }
}

fn test_large_diagnostic_label() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    svc::sync("/label.txt", "a\n", "text", "/");
    let c = serving_connection(782);
    c.client.encoding = lsp::OffsetEncoding.Utf16;
    c.wire.handle = 1;

    var body: u8[>..] = [];
    var expected: u8[>..] = [];
    var raw: u8[>..] = [];
    var code_start = 0;
    var code_end = 0;
    body.append("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",");
    body.append("\"params\":{\"uri\":\"file:///label.txt\",\"diagnostics\":[{\"range\":{");
    body.append("\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"severity\":2");
    expected.append("WARN");
    for key in ["source", "code", "message"] {
        format(body, ",\"", key, "\":\"");
        if key == "code" { code_start = body.len - 1; }
        expected.push('\t');
        // A Unicode scalar and two newlines straddle successive yields.
        for i in 3 {
            var filler: u8[>..] = [];
            filler.resize(incoming::QUANTUM - 2, 'x');
            body.append(filler);
            body.append("🪿\\t\\r\\n\\u007f\\u001f");
            // Only the message keeps more than its first line.
            if key != "message" && i > 0 { continue; }
            expected.append(filler);
            if key == "message" {
                raw.append(filler);
                raw.append("🪿\t\r\n\x7f\x1f");
                expected.append(if i == 0 { "🪿\r\x01\x01" } else { "🪿 \x01\x01" });
            } else { expected.append("🪿\x01\x01"); }
        }
        body.push('"');
        if key == "code" { code_end = body.len; }
    }
    // Preserve integer precision, whitespace inside the payload and the
    // original escape spellings, including nested fields with the same keys.
    var opaque: u8[>..] = [];
    opaque.append("{ \"id\": 18446744073709551615, \"inner\": [ {\"data\": 42, \"code\": 17}, \"");
    opaque.resize(2 * diagnostic::COPY_BYTES + 10, 'x');
    opaque.append("\\u1234\\n\" ] }");
    body.append(",\"\\u0064ata\":  ");
    body.append(opaque);
    body.append(" \n}]}}");
    var packet: u8[>..] = [];
    rpc::frame(packet, body);
    rpc::restore_input(c.wire, packet);
    let version = svc::report_counts.revision;
    for part in [svc::LabelPart.Source, svc::LabelPart.Code, svc::LabelPart.Message] {
        for _ in 100 {
            let _ = svc::next_frame(c, 0);
            assert(c.wire.decode_ticket > 0 && svc::report_counts.revision == version);
            if svc::staged_table.label.part == part { break; }
        }
        assert(svc::staged_table.label.part == part && svc::staged_table.label.pos == incoming::QUANTUM);
        assert(svc::staged_table.rows.len == 0 && svc::staging.work.counts[1] == 0);
        rpc::rewind_decode(c.wire);
        assert(svc::staged_table.label.part == svc::LabelPart.Start && svc::staged_table.data.len == 0);
    }
    // The full mapped message is separate from the searchable picker
    // label. Its partial copy must not increment the warning total twice.
    for _ in 100 {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0 && svc::report_counts.revision == version);
        if svc::staging.work.ticket == c.wire.decode_ticket && svc::staging.work.partial >= 0 { break; }
    }
    assert(svc::staging.work.partial >= 0 && svc::staging.work.counts[1] == 1);
    assert(svc::pending_diagnostics().entries.len == 0 && svc::staged_table.rows.len == 1);
    assert(svc::pending_diagnostics().data.len == svc::staging.work.partial + diagnostic::COPY_BYTES);
    rpc::rewind_decode(c.wire);
    // A canceled partially copied frame must not leak its wire allocation.
    for _ in 100 {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0 && svc::report_counts.revision == version);
        if svc::staged_table.raw.len > 131072 { break; }
    }
    assert(svc::staged_table.raw.len > 131072 && svc::staged_table.raw.len < body.len);
    rpc::rewind_decode(c.wire);
    assert(svc::staged_table.raw.capacity == 0);
    assert_reusable(svc::report_bytes);
    finish_large(c);
    assert(svc::report_counts.revision == version + 1 && svc::diagnostic_at(0) == raw);
    let index = svc::report_for("/label.txt", c.client.id, "");
    assert(index >= 0 && svc::reports[index].counts[1] == 1);
    let table = svc::reports[index].table;
    assert(table.rows.len == 1 && svc_pool::view(svc::report_labels, table.data) == expected);
    let records .= svc::diagnostic_records();
    let row = records.entries[0];
    assert(diagnostic::field(records, row.data) == opaque);
    assert(diagnostic::field(records, row.code) == body[code_start..code_end]);
    var action: u8[>..] = [];
    lsp::diagnostic_to_lsp_diagnostic(action, svc::current_document(c), records, row);
    assert(find(action, opaque) >= 0 && find(action, body[code_start..code_end]) >= 0);
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

fn test_large_diagnostic_metadata() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    svc::sync("/notes.txt", "abc xyz\n", "text", "/");
    let c = serving_connection(690);
    c.client.encoding = lsp::OffsetEncoding.Utf16;
    c.wire.handle = 1;
    fn queue(text: const u8[:], count: i64, bad_tag: bool, bad_note: bool) {
        let span = "{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":3}}";
        var body: u8[>..] = [];
        body.append("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",");
        body.append("\"params\":{\"uri\":\"file:///notes.txt\",\"diagnostics\":[{\"range\":");
        format(body, span, ",\"message\":\"", text, "\",\"tags\":[");
        for i in count {
            if i > 0 { body.push(','); }
            body.push(('1' + i % 3) as u8);
        }
        if bad_tag { body.append(",true"); }
        body.append("],\"relatedInformation\":[");
        for i in 701 {
            if i > 0 { body.push(','); }
            let uri = if bad_note && i == 700 { "no scheme" } else { "file:///related.txt" };
            format(body, "{\"message\":\"example\",\"location\":{\"uri\":\"", uri, "\",\"range\":", span, "}}");
        }
        body.append("]}]}}");
        var packet: u8[>..] = [];
        rpc::frame(packet, body);
        rpc::restore_input(c.wire, packet);
    }
    queue("old", 3, false, false);
    finish_large(c);
    assert(svc::diagnostic_at(0) == "old");
    let version = svc::report_counts.revision;
    queue("bad tag", 512, true, false);
    finish_large(c);
    queue("bad location", 3, false, true);
    finish_large(c);
    assert(svc::report_counts.revision == version && svc::diagnostic_at(0) == "old");
    queue("new", 99003, false, false);
    for pause in 3 {
        var reached = false;
        for _ in 3000 {
            let _ = svc::next_frame(c, 0);
            assert(c.wire.decode_ticket > 0 && svc::report_counts.revision == version);
            if svc::staging.work.ticket != c.wire.decode_ticket || !svc::staging.work.metadata.started { continue; }
            let scan = svc::staging.work.metadata;
            if (pause == 0 && scan.tag >= 0) || (pause == 1 && scan.tag < 0 && scan.note >= 0) ||
               (pause == 2 && svc::staging.work.partial >= 0) {
                reached = true;
                break;
            }
        }
        assert(reached && svc::diagnostic_at(0) == "old");
        rpc::rewind_decode(c.wire);
    }
    finish_large(c);
    assert(svc::report_counts.revision == version + 1 && svc::diagnostic_at(0) == "new");
    let records .= svc::diagnostic_records();
    let row = records.entries[0];
    let tags = diagnostic::field(records, row.tags);
    assert(row.deprecated && row.unnecessary && tags.len == 66002);
    for tag, i in tags { assert(tag == 1 + i % 2); }
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

fn test_persistent_metadata_replay() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    let file = "/complex.rs";
    svc::sync(file, "abc xyz\n", "rust", "/");
    let c = serving_connection(695);
    c.client.encoding = lsp::OffsetEncoding.Utf16;
    c.wire.handle = 1;
    fn queue(reversed: bool, changed: bool) {
        var body: u8[>..] = [];
        body.append("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",");
        body.append("\"params\":{\"uri\":\"file:///complex.rs\",\"diagnostics\":[");
        let lint = "{\"range\":{\"start\":{\"line\":0,\"character\":4},\"end\":{\"line\":0,\"character\":7}},\"message\":\"lint\",\"source\":\"clippy\"}";
        if reversed { body.append(lint); body.push(','); }
        body.append("{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":3}},");
        body.append("\"source\":\"rustc\",\"message\":\"compiler\",\"data\":{\"text\":\"");
        body.resize(body.len + 2 * incoming::QUANTUM + 1, 'a');
        body.append("\",\"keys\":{");
        for i in 2048 {
            let k = if reversed { 2047 - i } else { i };
            format(body, "\"key-", k, "\":", k, ",");
        }
        // serde_json uses the final occurrence of a repeated object key.
        if !reversed { body.append("\"id\":false,"); }
        body.append(if changed { "\"id\":18446744073709551614" } else { "\"id\":18446744073709551615" });
        body.append("},\"array\":[");
        for i in 500 { format(body, i, ","); }
        body.append("null]}}");
        if !reversed { body.push(','); body.append(lint); }
        body.append("]}}");
        var packet: u8[>..] = [];
        rpc::frame(packet, body);
        rpc::restore_input(c.wire, packet);
    }
    queue(false, false);
    finish_large(c);
    svc::sync(file, "new row\nabc xyz\n", "rust", "/");
    let version = svc::report_counts.revision;
    queue(true, false);
    for phase in [report_values::Phase.Array, report_values::Phase.Keys,
                  report_values::Phase.Values, report_values::Phase.Text] {
        var reached = false;
        for _ in 3000 {
            let _ = svc::next_frame(c, 0);
            assert(c.wire.decode_ticket > 0 && svc::report_counts.revision == version);
            if svc::comparing.state.ticket == c.wire.decode_ticket && svc::comparing.state.comparing >= 0 &&
               report_values::values.walk.phase == phase {
                reached = true;
                break;
            }
        }
        assert(reached && svc::diagnostic_at(8) == "compiler" && svc::diagnostic_at(12) == "lint");
        rpc::rewind_decode(c.wire);
    }
    finish_large(c);
    assert(svc::report_counts.revision == version + 1 && svc::diagnostic_at(8) == "compiler");
    assert(svc::diagnostic_at(0) == "" && svc::diagnostic_at(12) == "lint");
    queue(false, true);
    finish_large(c);
    assert(svc::diagnostic_at(0) == "compiler" && svc::diagnostic_at(12) == "lint");
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

fn test_large_persistent_value() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    let file = "/long.rs";
    svc::sync(file, "abc xyz\n", "rust", "/");
    let c = serving_connection(683);
    c.client.encoding = lsp::OffsetEncoding.Utf16;
    c.wire.handle = 1;
    var message: u8[>..] = [];
    message.resize(incoming::QUANTUM * 5 + 13, 'z');
    var expected: u8[>..] = [];
    expected.append(message);
    expected.append("🚀\\\n");
    fn queue(escapes: bool, reversed: bool, lint: const u8[:]) {
        var body: u8[>..] = [];
        body.append("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",");
        body.append("\"params\":{\"uri\":\"file:///long.rs\",\"diagnostics\":[ ");
        for i in 2 {
            if i > 0 { body.append(" \t,\n "); }
            let compiler = (i == 0) != reversed;
            let col = if compiler { 0 } else { 4 };
            format(body, "{\"range\":{\"start\":{\"line\":0,\"character\":", col,
                   "},\"end\":{\"line\":0,\"character\":", col + 3, "}},\"message\":\"");
            if compiler {
                body.append(message);
                body.append(if escapes { "\\ud83d\\ude80" } else { "🚀" });
                body.append("\\\\\\n\",\"source\":\"rustc\"}");
            } else { format(body, lint, "\",\"source\":\"clippy\"}"); }
        }
        body.append(" ]}}");
        var packet: u8[>..] = [];
        rpc::frame(packet, body);
        rpc::restore_input(c.wire, packet);
    }
    queue(true, false, "lint");
    finish_large(c);
    assert(svc::diagnostic_at(0) == expected && svc::diagnostic_at(4) == "lint");
    svc::sync(file, "new row\nabc xyz\n", "rust", "/");
    let version = svc::report_counts.revision;
    // The aligned first item is identical including the array separator.
    // Abort and retry after comparing only a prefix of its raw bytes.
    queue(true, false, "changed");
    for _ in 300 {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0 && svc::report_counts.revision == version);
        if svc::comparing.state.ticket == c.wire.decode_ticket && svc::comparing.state.checked > 0 { break; }
    }
    assert(svc::comparing.state.checked == incoming::QUANTUM);
    rpc::rewind_decode(c.wire);
    finish_large(c);
    assert(svc::diagnostic_at(8) == expected && svc::diagnostic_at(4) == "changed");
    // Reordering and changing only JSON escapes must retain both groups.
    // Stop halfway through reading the old value while both trees are live.
    queue(false, true, "changed");
    for _ in 300 {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0);
        if svc::comparing.state.ticket == c.wire.decode_ticket && svc::comparing.state.reading &&
           incoming::prior.state.pos > incoming::QUANTUM { break; }
    }
    assert(incoming::prior.state.pos < message.len && incoming::prior.state.status == incoming::Result.Pending);
    assert(svc::diagnostic_at(8) == expected && svc::report_counts.revision == version + 1);
    rpc::rewind_decode(c.wire);
    finish_large(c);
    assert(svc::diagnostic_at(0) == "" && svc::diagnostic_at(8) == expected && svc::diagnostic_at(4) == "changed");
    queue(true, false, "again");
    finish_large(c);
    assert(svc::diagnostic_at(8) == expected && svc::diagnostic_at(4) == "again");
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

// Feed the small-report comparator and the incremental comparator exactly
// the same arrays. The Rust adapter compares each source after its stable
// severity and position sort.
fn diagnostic_source_case(line: const u8[:]) {
    let a, b, ok = split_once(line, '\t');
    assert(ok);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let left, err = json::parse(a, nodes, strings);
    assert(err.len == 0);
    var payload: u8[>..] = [];
    payload.append("{\"params\":{\"diagnostics\":");
    payload.append(b);
    payload.append("}}");
    let ticket = incoming::claim(payload.len);
    assert(ticket > 0);
    var state = incoming::Result.Pending;
    while state == incoming::Result.Pending { state = incoming::step(payload, 0); }
    assert(state == incoming::Result.Ready && incoming::packet.state.report >= 0);
    let at = pooled::replace_bytes(svc::report_bytes, 0, 0, [a], unix::document_limit());
    assert(at >= 0);
    let d = svc::Report { 1, lsp::OffsetEncoding.Utf16, at, at, at, at + a.len,
                          [0; 4], ticket, svc::ReportRows {} };
    let names = ["rustc", "clippy", "lint", "", "a\x00b", "\x00"];
    var persistent: u8[>..] = [];
    for name in names { token_list::add(persistent, name); }
    var turns = 0;
    while !svc::compare_reports(d, b, persistent, 0) {
        turns++;
        assert(turns <= a.len + b.len + 2);
    }
    let right .= incoming::node(incoming::packet.state.report);
    var out: u8[..12] = [];
    for source in names {
        out.push(if svc::same_source(left, right, source) { '1' } else { '0' });
    }
    for source in svc::comparing.sources {
        out.push(if !source.changed && source.missing == 0 { '1' } else { '0' });
    }
    print(out);
    free_slice(svc::report_bytes, svc::report_bytes.items[at..at + a.len]);
    incoming::release(ticket);
}

fn diagnostic_source_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') { if line.len > 0 { diagnostic_source_case(line); } }
}

fn test_persistent_batches() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    var text: u8[>..] = [];
    let file = "/checks.rs";
    let uri = "file:///checks.rs";
    let count = 1025;
    for _ in count { text.append("abc xyz\n"); }
    svc::sync(file, text, "rust", "/");
    let c = serving_connection(601);
    c.client.encoding = lsp::OffsetEncoding.Utf16;
    c.wire.handle = 1;

    fn start_report(n: i64, reversed: bool, changed: bool) {
        var msg: u8[>..] = [];
        format(msg, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",",
               "\"params\":{\"uri\":\"", uri, "\",\"diagnostics\":[ ");
        for i in n {
            let line = if reversed { n - i - 1 } else { i };
            for col in [0, 4] {
                if i > 0 || col > 0 { msg.append(",\n "); }
                format(msg, "{\"range\":{\"start\":{\"line\":", line, ",\"character\":", col,
                       "},\"end\":{\"line\":", line, ",\"character\":", col + 3,
                       "}},\"severity\":1,\"message\":\"", if col == 0 { "error" } else { "lint" },
                       line, "\",\"source\":\"", if col == 0 { "rustc" } else { "clippy" },
                       "\",\"data\":{\"related\":[", if changed && col > 0 && line == 1 { -1 } else { line },
                       ",\"line\\n\\u00e9\"]}}");
            }
        }
        msg.append(" ]}}");
        var packet: u8[>..] = [];
        rpc::frame(packet, msg);
        rpc::restore_input(c.wire, packet);
    }
    start_report(count, false, false);
    finish_large(c);
    assert(svc::report_counts.large == 1 && svc::diagnostic_at(0) == "error0" && svc::diagnostic_at(4) == "lint0");
    var shifted: u8[>..] = [];
    shifted.append("new row\n");
    shifted.append(text);
    svc::sync(file, shifted, "rust", "/");
    assert(svc::diagnostic_at(0) == "" && svc::diagnostic_at(8) == "error0");
    // Reordering different source positions preserves the entire mapped
    // list. Cancellation midway through comparison cannot publish it.
    start_report(count, true, false);
    let version = svc::report_counts.revision;
    loop {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0 && svc::report_counts.revision == version);
        if svc::comparing.state.ticket == c.wire.decode_ticket && svc::comparing.state.cursor > 5000 { break; }
    }
    rpc::rewind_decode(c.wire);
    assert(svc::report_counts.revision == version && svc::diagnostic_at(12) == "lint0");
    finish_large(c);
    assert(svc::diagnostic_at(0) == "" && svc::diagnostic_at(8) == "error0" && svc::diagnostic_at(12) == "lint0");
    // Cancel with an incomplete copy of a sorted report. No unpublished
    // storage can become visible in the picker on the next turn.
    start_report(count, true, true);
    for _ in 3000 {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0);
        if svc::staged_table.pending.rows.len > 0 { break; }
    }
    assert(svc::staged_table.pending.rows.len == 1024);
    svc::diagnostic_picker(false);
    assert(svc::menu.items.len == count * 2 && svc::menu.items[0].row == 0);
    assert(svc::menu.items[count * 2 - 1].row == count - 1 && svc::menu.items[count * 2 - 1].col == 4);
    svc::dismiss();
    svc::clear_result();
    rpc::rewind_decode(c.wire);
    assert(svc::staged_table.ticket == 0 && svc::staged_table.pending.rows.capacity == 0);
    assert(svc::staged_table.pending.data.capacity == 0 && svc::report_counts.revision == version + 1);
    // Changing only one data field remaps the whole Clippy group. Replace
    // a different provider during the merge to force a generation restart.
    loop {
        let _ = svc::next_frame(c, 0);
        assert(c.wire.decode_ticket > 0);
        if svc::staging.work.ticket == c.wire.decode_ticket && svc::staging.work.mapped >= 0 &&
           svc::staged_merge.previous > 0 { break; }
    }
    let extra = "[{\"range\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":4}},\"message\":\"other\"}]";
    publish_fixture(uri, extra, "different");
    assert(svc::diagnostic_at(3) == "other" && svc::diagnostic_at(12) == "lint0");
    finish_large(c);
    assert(svc::diagnostic_at(3) == "other" && svc::diagnostic_at(4) == "lint0");
    assert(svc::diagnostic_at(8) == "error0" && svc::diagnostic_at(12) == "lint1");
    assert(svc::diagnostic_records().entries.len == 2 * count + 1);
    // A small payload replacing a large publication still yields while
    // checking the old data, and removes only its own provider.
    start_report(1, false, false);
    finish_large(c);
    assert(svc::report_counts.large == 0 && svc::diagnostic_records().entries.len == 3);
    assert(svc::diagnostic_at(0) == "error0" && svc::diagnostic_at(4) == "lint0");
    start_report(count, true, false);
    finish_large(c);
    start_report(0, false, false);
    finish_large(c);
    assert(svc::report_counts.large == 0 && svc::diagnostic_records().entries.len == 1);
    assert(svc::workspace_diagnostics() == [0, 0, 0, 1] && svc::diagnostic_at(3) == "other");
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

fn test_staged_completion() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    svc::set_completion(false, false);
    svc::sync("/work/item.rs", "ab\n", "rust", "/work");
    if svc::connections.len == 0 { let _ = svc::allocate_connection(); }
    let c = svc::connections[0];
    c.wire.handle = 1;
    c.client.id = 800;
    c.client.initialized = true;
    let meta = rpc::Request { version: svc::buffer.version, cursor: 2, .. };
    let id = rpc::request(c.wire, lsp::Method.Completion, "{}", meta);
    assert(id > 0);
    var body: u8[>..] = [];
    format(body, "{\"id\":", id, ",\"result\":[");
    for i in 2048 {
        if i > 0 { body.push(','); }
        format(body, "{\"label\":\"", if i % 2 == 0 { "abx" } else { "aby" }, "文件🪿", i,
               "\",\"data\":[1,2,3,4],\"detail\":\"this payload spans several copy turns\"}");
    }
    body.append("]}");
    var packet: u8[>..] = [];
    rpc::frame(packet, body);
    rpc::restore_input(c.wire, packet);
    for pass in 2 {
        for _ in 3000 {
            let _ = svc::next_frame(c, 0);
            assert(c.wire.decode_ticket > 0 && svc::menu.items.len == 0);
            if svc::staged_queue.items.len > 0 { break; }
        }
        assert(svc::staged_queue.items.len > 0 && svc::staged_queue.items.len < 2048);
        if pass == 0 {
            // A synchronous request can rewind this packet before dispatch.
            rpc::rewind_decode(c.wire);
            assert(svc::staged_queue.ticket == 0);
            assert_reusable(svc::completion_items);
            assert_reusable(svc::completion_data);
        }
    }
    // A longer prefix arriving during the copy must invalidate old scores
    // even when a portion of the old list is in its final storage already.
    svc::update_buffer("/work/item.rs", "abx\n", "rust", "/work", false);
    rpc::pending(c.wire)[0].version = svc::buffer.version;
    rpc::pending(c.wire)[0].cursor = 3;
    finish_large(c);
    assert(svc::staged_queue.ticket == 0 && svc::menu.items.len == 1024);
    assert(tui::completion_columns() == [tui::text_width("abx文件🪿2046"), 0]);
    let queue = svc::completion_queues[0];
    // Restarting scoring must not count the cached widths twice.
    var measured = 0;
    for n in queue.widths.labels { measured += n; }
    assert(measured == 2048 && queue.widths.kinds[0] == 2048);
    for option in svc_pool::view(svc::completion_items, queue.items) {
        assert(option.cells == tui::text_width(svc::cached_field(queue, option.label)));
    }
    for entry in svc::menu.items { assert(find(svc::completion_payload(entry), "abx") > 0); }
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

fn test_large_provider_lists() {
    test_staged_completion();
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    svc::set_completion(false, false);
    svc::sync("/work/item.rs", "ab\n", "rust", "/work");
    while svc::connections.len < 2 { let _ = svc::allocate_connection(); }
    for i in 2 {
        let c = svc::connections[i];
        c.wire.handle = i + 1;
        c.client.id = i + 2000;
        c.client.initialized = true;
    }
    let count = 768;
    fn answer(i: i64, method: lsp::Method, generation: i64) {
        let c = svc::connections[i];
        let meta = rpc::Request { version: svc::buffer.version, cursor: 2, generation: generation, .. };
        let request = rpc::request(c.wire, method, "{}", meta);
        assert(request > 0);
        let completion = method == lsp::Method.Completion;
        let object = completion && i == 1;
        var body: u8[>..] = [];
        format(body, "{\"jsonrpc\":\"2.0\",\"id\":", request, ",\"result\":");
        if object { body.append("{\"isIncomplete\":true,\"items\":"); }
        body.append("[\n");
        for j in count {
            if j > 0 { body.append(" , \n"); }
            if completion {
                format(body, "{\"label\":\"ab\\u00e9", j, "\",\"kind\":3,\"detail\":\"test\",",
                       "\"data\": [", i, ",", j, ",\"retained \\\\ opaque payload\"],\"documentation\":\"Doc\"}");
            } else if method == lsp::Method.DocumentSymbol {
                format(body, "{\"name\":\"P", j, "\",\"kind\":5,",
                       "\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":2}},",
                       "\"selectionRange\":{\"start\":{\"line\":0,\"character\":0},",
                       "\"end\":{\"line\":0,\"character\":1}},\"children\":[{\"name\":\"C", j, "\",\"kind\":6,",
                       "\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":2}},",
                       "\"selectionRange\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":2}}}]}");
            } else {
                format(body, "{\"uri\":\"file:///work/src/", i, "/", j, ".rs\",",
                       "\"range\":{\"start\":{\"line\":", j, ",\"character\":1},",
                       "\"end\":{\"line\":", j, ",\"character\":4}}}");
            }
        }
        body.append(" \n]");
        if object { body.push('}'); }
        body.push('}');
        assert(body.len > incoming::THRESHOLD);
        var packet: u8[>..] = [];
        rpc::frame(packet, body);
        rpc::restore_input(c.wire, packet);
        finish_large(c);
    }
    // CompletionList and CompletionItem[] may arrive in the opposite order
    // to the configured providers. The opaque data must survive unchanged.
    answer(1, lsp::Method.Completion, 1);
    assert(svc::menu.items.len == 0 && svc::answers.len == 1);
    answer(0, lsp::Method.Completion, 1);
    svc::resume_group();
    assert(svc::menu.items.len == count * 2 && svc::completion_queues.len == 2);
    assert(!svc::completion_queues[0].incomplete && svc::completion_queues[1].incomplete);
    for item in svc::menu.items {
        let bytes = svc::completion_payload(item);
        assert(bytes[0] == '{' && bytes[bytes.len-1] == '}');
        assert(find(bytes, "ab\\u00e9") > 0 && find(bytes, "retained \\\\ opaque payload") > 0);
        assert(find(bytes, if item.provider == 2001 { "\"data\": [1," } else { "\"data\": [0," }) > 0);
    }
    svc::clear_result();
    svc::update_buffer("/work/item.rs", "abé7\n", "rust", "/work", false);
    svc::filter_word(5);
    svc::render_completions(5, true);
    assert(svc::menu.items.len > 0 && svc::menu.items.len < count * 2);
    svc::clear_result();
    svc::update_buffer("/work/item.rs", "ab\n", "rust", "/work", false);
    svc::filter_word(2);
    svc::render_completions(2, false);
    assert(svc::menu.items.len == count * 2);
    svc::dismiss();
    svc::clear_result();
    svc::clear_completion_cache();
    answer(1, lsp::Method.Completion, 2);
    svc::discard_group(lsp::Method.Completion);
    assert_reusable(svc::completion_items);
    assert_reusable(svc::completion_rows);
    assert_reusable(svc::completion_data);
    assert_reusable(svc::completion_shifts);

    answer(1, lsp::Method.References, 3);
    answer(0, lsp::Method.References, 3);
    svc::resume_group();
    assert(svc::menu.items.len == 2 * count && svc::result.preview);
    for entry, i in svc::menu.items {
        var path: u8[>..] = [];
        format(path, "/work/src/", i / count, "/", i % count, ".rs");
        assert(svc::menu.data[entry.a..entry.b] == path && entry.row == i % count);
    }
    assert_reusable(svc::waiting_items);
    assert_reusable(svc::waiting_paths);
    assert_reusable(svc::waiting_labels);
    svc::dismiss();
    svc::clear_result();

    svc::outlined.clear();
    svc::outlined.append(svc::buffer.uri);
    answer(0, lsp::Method.DocumentSymbol, 0);
    assert(svc::menu.items.len == 2 * count && svc::menu.items[1].col == 1);
    assert(starts_with(svc::result.menu, "class\tP0\t\nmethod\tC0\t\nclass\tP1\t\n"));
    svc::dismiss();
    svc::clear_result();
    // Two command groups can overlap. Hover pages preserve arrival order
    // and clearing them must leave the pending action payloads intact.
    fn large_dialog(i: i64, action: bool) {
        let c = svc::connections[i];
        let method = if action { lsp::Method.CodeAction } else { lsp::Method.Hover };
        let request = rpc::request(c.wire, method, "{}", rpc::Request {
            version: svc::buffer.version, generation: if action { 5 } else { 4 }, ..
        });
        var body: u8[>..] = [];
        format(body, "{\"jsonrpc\":\"2.0\",\"id\":", request, ",\"result\":");
        if action {
            format(body, "[{\"title\":\"skip\",\"disabled\":{\"reason\":\"disabled\"}},\n",
                   "{\"title\":\"Change ", i, "\",\"kind\":\"refactor\",\"data\": \"\\u00e9");
        } else { format(body, "{\"contents\":{\"kind\":\"markdown\",\"value\":\"doc ", i, " "); }
        body.resize(body.len + 70000, 't');
        if action { format(body, "\"}, {\"title\":\"Fix ", i, "\",\"kind\":\"quickfix\"}]}"); }
        else { body.append("\"}}}"); }
        var packet: u8[>..] = [];
        rpc::frame(packet, body);
        rpc::restore_input(c.wire, packet);
        finish_large(c);
    }
    large_dialog(1, false);
    large_dialog(1, true);
    large_dialog(0, false);
    large_dialog(0, true);
    svc::resume_group();
    assert(starts_with(svc::result.popup, "doc 1 ") && svc::waiting_hover.len == 0);
    svc::clear_result();
    assert(svc::move_hover(1) && starts_with(svc::result.popup, "doc 0 "));
    svc::clear_result();
    svc::resume_group();
    assert(svc::result.dialog && svc::result.menu == "Fix 1\nFix 0\nChange 1\nChange 0");
    assert(svc::menu.items[2].provider == 2001 && svc::menu.items[3].provider == 2000);
    let change = svc::menu.items[2];
    assert(find(svc::menu.data[change.a..change.b], "\"data\": \"\\u00e9") > 0);
    assert(svc::waiting_actions.entries.len == 0 && svc::waiting_actions.bytes.len == 0);
    for i in 2 {
        let c = svc::connections[i];
        c.wire.handle = 0;
        rpc::disconnect(c.wire);
        lsp::reset(c.client);
    }
    svc::dismiss();
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
    svc::set_completion(true);
}

fn test_completion_order() {
    svc::clear_completion_cache();
    for _ in 3 { svc::completion_queues.push(svc::CompletionQueue {}); }
    // Both the dense score histogram and sparse comparator must match
    // the editor's complete tuple ordering, including provider ties.
    var random = rng { 9876543 };
    for trial in 16 {
        let dense = trial % 2 == 0;
        var rows: svc::Ranked[>..] = [];
        for i in 2048 {
            let score = rand_int(random, if dense { 32 } else { 4096 });
            rows.push(svc::Ranked { score, score <= 10, rand_int(random, 5) == 0, (rand_int(random, 4) - 2) as i32, i as u32, .. });
        }
        var reference: svc::Ranked[>..] = [];
        reference.append(rows);
        sort(reference) { a, b => svc::better_completion(a, b) };
        var order: u32[>..] = [];
        svc::order_matches(rows, order);
        assert(order.len == (if dense { rows.len } else { 0 }));
        for expected, i in reference {
            let actual = rows[if order.len == 0 { i } else { order[i] as i64 }];
            assert(actual == expected);
        }
    }
    svc::clear_completion_cache();
    svc::clear_result();
    svc::update_buffer("", "ab", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse("[{\"label\":\"Later\",\"filterText\":\"ab\",\"sortText\":\"z\"},{\"label\":\"Same\",\"filterText\":\"ab\",\"sortText\":\"a\"},{\"label\":\"First\",\"filterText\":\"ab\",\"sortText\":\"a\"}]", nodes, decoded);
    assert(err.len == 0);
    svc::complete(list, 2);
    assert(svc::result.menu == "Same\nFirst\nLater");
    svc::clear_result();
    svc::dismiss();
}

// A long response can finish after a split loses focus. An independent
// provider's short update must be able to paint the same document while
// the larger packet is still being projected.
fn test_large_annotations() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    let count = 1024;
    var text: u8[>..] = [];
    for _ in count { text.append("💡abcdef"); }
    svc::sync("/work/item.rs", text, "rust", "/work");
    let index = svc::foreground;
    svc::sync("/work/elsewhere.rs", "x", "rust", "/work");
    assert(index >= 0 && svc::foreground != index);
    svc::preferences.colors = true;
    svc::preferences.inlay_hints = true;
    while svc::connections.len < 2 { let _ = svc::allocate_connection(); }
    for i in 2 {
        let c = svc::connections[i];
        c.wire.handle = i + 1;
        c.client.id = i + 3000;
        c.client.initialized = true;
        svc::associate(index, c.client.id, 2 - i);
    }
    let c = svc::connections[0];
    let other = svc::connections[1];
    fn packet(source: svc::Connection, method: lsp::Method, n: i64) {
        let slot = svc::pull_slot(index, source.client.id);
        let meta = rpc::Request { subject: index, version: svc::documents[index].version, .. };
        let id = rpc::request(source.wire, method, "{}", meta);
        let inlay = method == lsp::Method.InlayHint;
        let color = method == lsp::Method.DocumentColor;
        if inlay {
            svc::inlay_windows.clear();
            svc::inlay_windows.push(svc::InlayWindow {
                view: index, document: index, top: 0, height: 1, provider: source.client.id,
                limit: svc::preferences.inlay_limit, lines: 1, pending: id, requested_first: 0, requested_last: 1, ..
            });
        } else if color { svc::providers(svc::documents[index])[slot].details.colors = id; }
        else { svc::providers(svc::documents[index])[slot].details.links = id; }
        var body: u8[>..] = [];
        format(body, "{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"result\":[");
        for i in n {
            if i > 0 { body.push(','); }
            let k = (i * 5417) % n;
            let col = k * 8 + 2;
            if inlay {
                format(body, "{\"position\":{\"line\":0,\"character\":", col, "},",
                       "\"label\":[{\"value\":\"X\"},{\"value\":\"💡\"}],\"kind\":1,\"paddingRight\":true}");
            } else {
                format(body, "{\"range\":{\"start\":{\"line\":0,\"character\":", col, "},",
                       "\"end\":{\"line\":0,\"character\":", col + 3, "}}");
                if color { body.append(",\"color\":{\"red\":1,\"green\":0,\"blue\":1,\"alpha\":0.7}}"); }
                else if k == 35 { body.append(",\"data\": [\"\\u00e9\", 3]}"); }
                else { format(body, ",\"target\":\"https://example.com/", k, "\"}"); }
            }
        }
        body.append("]}");
        assert((n > 1) == (body.len > incoming::THRESHOLD));
        var frame: u8[>..] = [];
        rpc::frame(frame, body);
        rpc::restore_input(source.wire, frame);
    }
    fn begin_projection() {
        loop {
            let _ = svc::next_frame(c, 0);
            assert(c.wire.decode_ticket > 0);
            if svc::staged_notes.batch.ticket == c.wire.decode_ticket { break; }
        }
        assert(svc::staged_notes.batch.ordinal == 64 && !svc::staged_notes.batch.ready);
    }
    packet(c, lsp::Method.DocumentColor, count);
    begin_projection();
    packet(other, lsp::Method.DocumentColor, 1);
    assert(svc::next_frame(other, 0) && svc::colors.len == 1);
    finish_large(c);
    assert(svc::colors.len == count + 1 && svc::colors[0].server == other.client.id);
    for i in count {
        let color = svc::colors[i + 1];
        assert(color.document == index && color.start == 10 * i + 4 && color.end == 10 * i + 7);
    }

    packet(c, lsp::Method.DocumentLink, count);
    finish_large(c);
    assert(svc::link_cache.rows.len == count);
    for i in svc::ordered_links(index) {
        let item = svc::link_cache.rows[i];
        assert(item.start == i * 10 + 4 && item.end == i * 10 + 7);
        let data = svc::link_cache.data[item.a..item.b];
        if i == 35 { assert(!item.resolved && find(data, "\"data\": [\"\\u00e9\", 3]") > 0); }
        else { assert(item.resolved && starts_with(data, "https://example.com/")); }
    }
    packet(c, lsp::Method.InlayHint, count);
    begin_projection();
    svc::inlay_windows[0].lines = 10;
    svc::inlay_windows[0].top = 9;
    let _ = svc::next_frame(c, 0);
    assert(c.wire.decode_ticket == 0 && svc::hints.items.len == 0 && svc::inlay_windows[0].pending == 0);
    packet(c, lsp::Method.InlayHint, count);
    finish_large(c);
    assert(svc::hints.items.len == count);
    for item, i in svc::hints.items {
        assert(item.pos == i * 10 + 4 && item.view == index && item.kind == 1);
        assert(svc::hints.labels[item.a..item.b] == "X💡 ");
    }
    svc::reset_inlays();
    svc::preferences.inlay_hints = false;
    for i in 2 {
        let source = svc::connections[i];
        source.wire.handle = 0;
        rpc::disconnect(source.wire);
        lsp::reset(source.client);
    }
    svc::stop();
    svc::clear_result();
    svc::set_enabled(true);
}

fn test_highlight_views() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    let file = "/work/highlight.rs";
    let old = "αβ γδ 😀x\nend";
    svc::sync(file, old, "rust", "/work");
    let index = svc::foreground;
    while svc::connections.len == 0 { let _ = svc::allocate_connection(); }
    let c = svc::connections[0];
    c.wire.handle = 1;
    c.client.id = 3300;
    c.client.initialized = true;
    c.client.focused = true;
    c.client.offers = lsp::offer_bit(lsp::Method.DocumentHighlight);
    c.client.version = svc::buffer.version;
    svc::associate(index, c.client.id);
    svc::preferences.servers = true;
    svc::preferences.highlights = true;
    fn request(view: i64, pos: i64) -> i64 {
        svc::focus(pos, pos, pos, view);
        svc::poll_highlights();
        let slot = svc::highlight_window(index, view);
        assert(slot >= 0);
        let id = svc::highlight_windows[slot].pending;
        assert(id > 0);
        return id;
    }
    fn reply(id: i64, repeat: i64, ranges: const lsp::Range[:]) {
        var body: u8[>..] = [];
        format(body, "{\"jsonrpc\":\"2.0\",\"id\":", id, ",\"result\":[");
        for j in repeat {
            for span, i in ranges {
                if i > 0 || j > 0 { body.push(','); }
                body.append("{\"range\":");
                lsp::write_range(body, span);
                body.push('}');
            }
        }
        body.append("]}");
        var packet: u8[>..] = [];
        rpc::frame(packet, body);
        rpc::restore_input(c.wire, packet);
        if body.len > incoming::THRESHOLD { finish_large(c); }
        else { assert(svc::next_frame(c, 0)); }
    }
    let first = request(11, 0);
    let second = request(12, 16);
    assert(c.wire.pending.len == 2);
    let end = edit(1, 0, 1, 3, "").range;
    let word = edit(0, 0, 0, 2, "").range;
    reply(second, 1, [end]);
    assert(svc::document_highlights(index, 12) == [hx::range(16, 19)]);
    assert(svc::document_highlights(index, 11).len == 0);
    // Duplicate and touching ranges from the server are merged. A
    // zero-width range expands to a single full grapheme.
    reply(first, 220, [end, edit(0, 8, 0, 9, "").range, edit(0, 6, 0, 6, "").range,
                       edit(0, 3, 0, 5, "").range, word]);
    assert(svc::document_highlights(index, 11) ==
           [hx::range(0, 4), hx::range(5, 9), hx::range(10, 15), hx::range(16, 19)]);
    // An explicit selection keeps the current cursor's match primary
    // even if the user moved after sending the original request.
    assert(svc::send_request(c, lsp::Method.DocumentHighlight, "", 0, 0, 0));
    let manual = rpc::pending(c.wire)[0].id;
    svc::focus(16, 16, 17, 12);
    reply(manual, 1, [word, end]);
    assert(svc::result.primary == 1 && svc::result.selections == [hx::range(0, 4), hx::range(16, 19)]);
    svc::clear_result();
    // The cursor that moved in the other split gets an answer as well.
    svc::poll_highlights();
    assert(c.wire.pending.len == 1);
    reply(rpc::pending(c.wire)[0].id, 1, [end]);
    let obsolete = request(11, 5);
    let active = request(11, 10);
    assert(active != obsolete && c.wire.pending.len == 1);
    reply(obsolete, 1, [word]);
    assert(svc::document_highlights(index, 11).len == 4);
    // Port of document_highlights_batch_multicursor_edits_and_drop_deleted_ranges.
    let text = "界αβ  😀é\n";
    svc::map_document_diagnostics(file, old, text, [diff::Change { 0, 0, 0, 3 }, diff::Change { 5, 9, 8, 8 },
        diff::Change { 14, 15, 13, 16 }, diff::Change { 16, 19, 17, 17 }]);
    assert(svc::document_highlights(index, 11) == [hx::range(3, 7), hx::range(9, 16)]);
    assert(svc::document_highlights(index, 12).len == 0);
    svc::begin_views();
    svc::highlight_windows[svc::highlight_window(index, 12)].visible = true;
    svc::end_views();
    assert(c.wire.pending.len == 0 && svc::highlight_window(index, 11) < 0);
    svc::lsp_options();
    assert(svc::highlight_windows.len == 0);
    assert_reusable(svc::highlight_ranges);
    svc::focus(0, 0, 0);
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    lsp::reset(c.client);
    svc::stop();
    svc::clear_result();
}

fn test_diagnostic_positions() {
    var text: u8[>..] = [];
    // Long UTF-16 ranges, out-of-order rows and offsets in the middle of
    // surrogate pairs must all agree with a linear walk from the line start.
    for i in 38 {
        if i % 4 == 2 { text.append("short\n"); continue; }
        for j in 128 + i * 7 { text.append(if j % 3 == 2 { "🚀" } else { "ο漢é" }); }
        text.append(if i % 2 == 0 { "\n" } else { "\r\n" });
    }
    for compact in [0, 3] {
        var starts: i64[>..] = [];
        lsp::index_document(text, starts, compact);
        for mode in [lsp::OffsetEncoding.Utf8, lsp::OffsetEncoding.Utf16, lsp::OffsetEncoding.Utf32] {
            var cache = lsp::PositionCursor {};
            let doc = lsp::Document { text, starts, mode };
            for i in 1200 {
                let byte = (i * 21221) % (text.len + 17) - 8;
                let projected = lsp::cached_protocol_position(doc, byte, cache);
                assert(projected == lsp::pos_to_lsp_pos(doc, byte));
                let p = lsp::Position { (i * 13 + 5) % 42 - 1, (i * 83) % 1450 - 4 };
                let linear = lsp::lsp_pos_to_pos(doc, p);
                assert(lsp::cached_position(doc, p, cache) == linear);
                let exact = linear >= 0 && lsp::pos_to_lsp_pos(doc, linear) == p;
                assert(lsp::cached_position(doc, p, cache, true) == (if exact { linear } else { -1 }));
            }
            for i in 600 {
                let byte = lsp::indexed_start(text, starts, 7) + i * 2;
                let projected = lsp::cached_protocol_position(doc, byte, cache);
                assert(projected == lsp::pos_to_lsp_pos(doc, byte));
                let p = lsp::Position { 7, i + 122 };
                let linear = lsp::lsp_pos_to_pos(doc, p);
                assert(lsp::cached_position(doc, p, cache) == linear);
                let exact = lsp::pos_to_lsp_pos(doc, linear) == p;
                assert(lsp::cached_position(doc, p, cache, true) == (if exact { linear } else { -1 }));
            }
        }
    }
}

// What an edit makes of the diagnostics, without the order that lets most of
// them alone.
fn map_simply(entries: diagnostic::Diagnostic[>..]&, text: const u8[:], t: const hx::Transaction&) {
    var kept = 0;
    for entry in entries {
        var next = entry;
        next.start = hx::map_pos(text, t, entry.start, if entry.starts_at_word { hx::Assoc.BeforeWord } else { hx::Assoc.After });
        next.end = if entry.zero_width { next.start }
                   else { hx::map_pos(text, t, entry.end, if entry.ends_at_word { hx::Assoc.AfterWord } else { hx::Assoc.Before }) };
        if !entry.zero_width && next.start >= next.end { continue; }
        entries[kept] = next;
        kept++;
    }
    entries.pop_n(entries.len-kept);
    sort(entries) { a, b => if a.start != b.start { a.start < b.start } else if a.end != b.end { a.end < b.end }
                            else { a.server < b.server } };
}

// Edits of the synced document only look at the diagnostics that they
// touch. All of them must agree with a new index and with mapping them all.
fn test_diagnostic_lines() {
    var random = rng { 77 };
    var text: u8[>..] = [];
    for i in 60 { format(text, "line ", i, if i % 5 == 1 { "\r" } else if i % 5 == 3 { "\r\n\n" } else { "\n" }); }
    svc::set_enabled(false);
    var revision = 5000;
    hx::load_text(hx::live, text, unix::document_limit());
    svc::sync("/rows.txt", hx::live_text(), "text", "/", "", revision, -1, -1, true);
    let records .= svc::diagnostic_records();
    diagnostic::clear(records);
    let other = diagnostic::store(records, "/other.txt");
    let path = diagnostic::store(records, "/rows.txt");
    let third = diagnostic::store(records, "/third.txt");
    var starts: i64[>..] = [];
    lsp::index_document(text, starts);
    let doc = lsp::Document { text, starts, lsp::OffsetEncoding.Utf8 };
    var model: diagnostic::Diagnostic[>..] = [];
    for file in [other, path, third] {
        for at in text.len+1 {
            let end = min(text.len, at+(if at == 40 { 300 } else { at%4 }));
            records.entries.push(diagnostic::Diagnostic {
                start: at, end: end, line: lsp::pos_to_lsp_pos(doc, at).line,
                last_line: lsp::pos_to_lsp_pos(doc, end).line,
                starts_at_word: at != end && hx::char_is_word(text[at]),
                ends_at_word: at != end && hx::char_is_word(text[end-1]), zero_width: at == end,
                server: at, path: file, ..
            });
            if file == path { model.push(records.entries[records.entries.len-1]); }
        }
    }
    let elsewhere = records.entries.len-model.len;
    var typing = 0;
    for round in 500 {
        var t = hx::Transaction {};
        var from = if round%4 == 0 { 0 } else { typing };
        for i in 1+(if round%4 == 0 { round%3 } else { 0 }) {
            let start = from+rand_int(random, if round%4 == 0 { 1+text.len/(3+round%5) } else { 3 });
            let end = start+(if round%3 == 0 { rand_int(random, 1+5) } else { 0 });
            if end > text.len { break; }
            if !lsp::valid_boundary(text, start) || !lsp::valid_boundary(text, end) { continue; }
            hx::change(t, start, end, ["", "x", "\n", "a\r\nb", "\n\n\n", "yz\r"][rand_int(random, 6)]);
            from = end+1;
            typing = end;
        }
        if t.edits.len == 0 { continue; }
        map_simply(model, text, t);
        svc::record_change(t);
        hx::apply_text(text, t);
        hx::apply_text(hx::live, t);
        revision += 1;
        svc::sync("/rows.txt", hx::live_text(), "text", "/", "", revision, -1, -1, true);
        lsp::index_document(text, starts);
        let edited = lsp::Document { text, starts, lsp::OffsetEncoding.Utf8 };
        let run .= diagnostic::run_of(records, "/rows.txt");
        guard run else { assert(false); return; }
        assert(run.past-run.first == model.len && records.entries.len == elsewhere+model.len);
        for expected, i in model {
            let entry = diagnostic::located(records, run, run.first+i);
            assert(entry.start == expected.start && entry.end == expected.end && entry.server == expected.server);
            assert(entry.line == lsp::pos_to_lsp_pos(edited, entry.start).line);
            assert(entry.last_line == lsp::pos_to_lsp_pos(edited, entry.end).line);
        }
        let cursor = rand_int(random, text.len+1);
        var inside = -1;
        var before = -1;
        var after = -1;
        for entry, i in model {
            if inside < 0 && diagnostic::contains(entry, cursor) { inside = run.first+i; }
            if entry.start < cursor { before = run.first+i; }
            if after < 0 && entry.start > cursor { after = run.first+i; }
        }
        assert(diagnostic::at(records, "/rows.txt", cursor) == inside);
        assert(diagnostic::nearest(records, "/rows.txt", cursor, false) == before);
        assert(diagnostic::nearest(records, "/rows.txt", cursor, true) == after);
        if round%16 == 0 { assert(svc::diagnostic_records().entries[run.past-1].start == model[model.len-1].start); }
        // What the screen shows is the same as with a look at all of them.
        let top = rand_int(random, 40);
        var frame = tui::Frame {};
        svc::decorate_diagnostics(frame, "/rows.txt", top, 5, top+2);
        var visible = 0;
        for entry in model {
            let line = lsp::pos_to_lsp_pos(edited, entry.start).line;
            if lsp::pos_to_lsp_pos(edited, entry.end).line >= top-5 && line <= top+10 { visible++; }
        }
        assert(frame.diagnostics.len == visible && frame.document_diagnostics[1] == model.len);
    }
    assert(model.len > 50);
    svc::stop();
    svc::set_enabled(true);
    svc::clear_result();
}

fn test_diagnostic_viewport() {
    diagnostic::clear(svc::diagnostic_records());
    let path = diagnostic::store(svc::diagnostic_records(), "/sample");
    let other = diagnostic::store(svc::diagnostic_records(), "/other");
    let message = diagnostic::store(svc::diagnostic_records(), "problem");
    // "/other" comes before "/sample".
    for k in 1001 {
        let i = (k+1000) % 1001;
        let last = if i == 1 { 110 } else { i };
        svc::diagnostic_records().entries.push(diagnostic::Diagnostic {
            start: i * 10, end: last * 10 + 3, line: i, last_line: last,
            level: i % 4 + 1, level_present: i != 4,
            path: if i == 1000 { other } else { path }, message: message, ..
        });
    }
    assert(svc::large_diagnostics());
    var frame = tui::Frame {};
    svc::decorate_diagnostics(frame, "/sample", 100, 10, 800);
    assert(frame.diagnostics.len == 53);
    assert(frame.diagnostics[0].line == 1 && frame.diagnostics[1].line == 90);
    assert(frame.diagnostics[32].line == 790 && frame.diagnostics[52].line == 810);
    assert(frame.document_diagnostics == [249, 250, 250, 251]);
    var all = tui::Frame {};
    svc::decorate_diagnostics(all, "/sample");
    assert(all.diagnostics.len == 1000 && all.document_diagnostics[0] == -1);
    diagnostic::clear(svc::diagnostic_records());
}

fn test_diagnostics() {
    var records = diagnostic::Diagnostics {};
    var doc: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":2}},\"message\":\"broken\",\"severity\":1,\"tags\":[1,2],\"code\":9,\"source\":\"test\",\"data\":{\"a\":true}}]", doc, decoded);
    assert(err.len == 0);
    let starts = [0];
    let text = lsp::Document { "abc", starts, lsp::OffsetEncoding.Utf16 };
    lsp::diagnostics(root, text, "/a", 10, "", records);
    lsp::diagnostics(root, text, "/a", 10, "pull", records);
    lsp::diagnostics(root, text, "/b", 10, "", records);
    assert(records.entries.len == 3);
    lsp::diagnostics(null, text, "/a", 10, "", records);
    assert(records.entries.len == 2);
    let i = diagnostic::at(records, "/a", 1);
    assert(i >= 0 && diagnostic::at(records, "/a", 2) == -1);
    let d = records.entries[i];
    assert(d.unnecessary && d.deprecated && diagnostic::label(d.level) == "error");
    assert(diagnostic::field(records, d.message) == "broken");
    assert(diagnostic::nearest(records, "/a", 0, true) == i);
    var out: u8[>..] = [];
    lsp::diagnostic_to_lsp_diagnostic(out, text, records, d);
    assert(find(out, "\"tags\":[1,2]") > 0 && find(out, "\"data\":{\"a\":true}") > 0);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let metadata, error = json::parse("[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":2}},\"message\":\"warning\",\"tags\":[2,1,7,2],\"source\":\"\"}]", nodes, strings);
    assert(error.len == 0);
    lsp::diagnostics(metadata, text, "/extra", 11, "", records);
    lsp::diagnostics(root, text, "/other", 12, "", records);
    let at = diagnostic::at(records, "/extra", 1);
    assert(at >= 0);
    out.clear();
    lsp::diagnostic_to_lsp_diagnostic(out, text, records, records.entries[at]);
    assert(find(out, "\"tags\":[2,1,2]") > 0 && find(out, "\"source\":\"\"") > 0);
    assert(find(out, "\"severity\"") < 0);
    svc::begin_menu(pick::Table.Symbols);
    svc::add_item("a\nb", svc::Item { start: 1, end: 2, .. });
    svc::add_item("c", svc::Item {});
    assert(svc::present() && svc::result.menu == "ab\nc");
    svc::clear_result();
    svc::open_item(svc::menu.items[0], "");
    assert(svc::present() && svc::result.selections[0] == hx::range(1, 2));
    svc::clear_result();
    svc::dismiss();
    svc::status("message");
    assert(svc::present() && svc::result.status == "message");
    svc::clear_result();
}

fn snippet_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    var out: u8[>..] = [];
    for line in split(input, 0) {
        let options, source, ok = split_once(line, 1);
        if !ok { continue; }
        let ctx = snippet::Context { indent: options[3..], newline: if options[1] == 'c' { "\r\n" } else { "\n" },
            spaces: options[0] != 't', tab_width: 4, at_newline: options[2] == 'y', .. };
        var rendered = snippet::Rendered {};
        if snippet::render(source, ctx, rendered) {
            out.append(rendered.text);
            out.push(1);
            var prev = -1;
            for stop in rendered.stops {
                if prev >= 0 && prev != stop.id { out.push('/'); }
                format(out, stop.start, ",", stop.end, ";");
                prev = stop.id;
            }
            if prev >= 0 { out.push('/'); }
        } else { out.push(2); }
        out.push(0);
    }
    write_stdout(out);
}

fn test_snippet_parser() {
    var nodes: snippet::Element[>..] = [];
    let src = "$1 ${1:foo ${2:bar}}$0";
    assert(snippet::parse(src, nodes));
    snippet::elaborate(src, nodes);
    assert(nodes[0].definition == 0 && nodes[2].definition == 0);
    assert(nodes[2].past == nodes.len - 1);
    nodes.clear();
    assert(snippet::parse("${1:broken", nodes) && nodes[0].kind == snippet::Kind.Text);
    nodes.clear();
    let transform = "${TM_FILENAME/(.*)\\.rs$/${1:/pascalcase}/}";
    assert(snippet::parse(transform, nodes));
    assert(nodes.len == 1 && nodes[0].kind == snippet::Kind.Transform);
    var result: u8[>..] = [];
    snippet::transform(result, transform, nodes[0], "my-file.rs");
    assert(result == "MyFile");
    result.clear();
    snippet::capture(result, "ΟΣ", "/downcase");
    assert(result == "οσ");
    result.clear();
    snippet::choices("first,second\\,third,\\|") { choice => result.append(choice); };
    assert(result == "firstsecond,third|");
}

fn test_snippets() {
    var result = snippet::Rendered {};
    let ctx = snippet::Context { indent: "\t", .. };
    let src = "macro_rules! ${1:name} {\n\t($3) => {\n\t\t$2\n\t};\n}";
    assert(snippet::render(src, ctx, result));
    assert(result.text == "macro_rules! name {\n\t    () => {\n\t        \n\t    };\n\t}");
    assert(result.stops.len == 4 && result.stops[0].start == 13 && result.stops[0].end == 17);
    assert(result.stops[1].start == 42 && result.stops[2].start == 26 && result.stops[3].start == 53);
    var zero = snippet::Rendered {};
    assert(snippet::render("sizeof(${0:expression-or-type})", ctx, zero));
    assert(zero.text == "sizeof()" && zero.stops.len == 1 && zero.stops[0].start == 7);
    var nested = snippet::Rendered {};
    let options = snippet::Context { resolve_variables: true, path: "/source/my-file.rs", .. };
    assert(snippet::render("${TM_FILENAME_BASE/(.*)/${1:/pascalcase}/}(${1:foo ${2:bar}} $1)", options, nested));
    assert(nested.text == "MyFile(foo bar foo bar)");
    assert(nested.stops.len == 5 && nested.stops[2].parent == 1);
    var active = snippet::Active {};
    snippet::insert(active, nested, 4);
    snippet::activate(active);
    assert(snippet::valid(active, 4));
    var sels: hx::Range[>..] = [];
    snippet::selections(active, sels);
    assert(sels.len == 2 && sels[0] == hx::range(11, 18));
    assert(snippet::advance(active, true) && snippet::advance(active, false));
    assert(!snippet::advance(active, false));
    var old: u8[>..] = [];
    old.append("    ");
    old.append(nested.text);
    snippet::map_changes(active, old.len, [diff::Change { 4, 4 + nested.text.len, 0, 0 }], "");
    assert(!snippet::running(active) && !snippet::valid(active, 4));
    snippet::insert(active, nested, 4);
    snippet::insert(active, nested, 64);
    snippet::activate(active);
    assert(snippet::valid_selection(active, [hx::range(6, 4), hx::range(67, 70)]));
    assert(snippet::valid_selection(active, [hx::range(74, 76)]));
    assert(!snippet::valid_selection(active, [hx::range(4, 5), hx::range(63, 65)]));
    assert(!snippet::valid_selection(active, [hx::range(6, 67)]));
    assert(!snippet::valid_selection(active, [hx::point(4 + nested.text.len)]));
    assert(snippet::primary(active, 74) == 2);
    // Initial stop ends stay before an insertion at the end. Once activated
    // by navigation, the selected stop and its parent expand together.
    while old.len < 64 { old.push(' '); }
    old.append(nested.text);
    snippet::map_changes(active, old.len, [diff::Change { 18, 18, 0, 1 }], "x");
    assert(active.stops[0].end == 18 && active.stops[4].end == 18);
    assert(snippet::advance(active, true));
    var edited: u8[>..] = [];
    edited.append(old[..18]);
    edited.push('x');
    edited.append(old[18..]);
    snippet::map_changes(active, edited.len, [diff::Change { 18, 18, 0, 1 }], "x");
    assert(active.stops[0].end == 19 && active.stops[4].end == 19);
    edited.clear();
    edited.append(old[..18]);
    edited.append("xx");
    edited.append(old[18..]);
    snippet::map_changes(active, edited.len, [diff::Change { 11, 19, 0, 3 }], "abc");
    assert(active.stops[0].start == 11 && active.stops[0].end == 14);
    var cyclic = snippet::Rendered {};
    assert(snippet::render("${1:self $1}", ctx, cyclic) && cyclic.text.len == 0);
    var multi = snippet::Rendered {};
    assert(snippet::render("${DUMMY:fallback}\n\t$TM_FILENAME", snippet::Context {
        resolve_variables: true, path: "/x.rs", indent: "  ", newline: "\r\n", tab_width: 2, ..
    }, multi));
    assert(multi.text == "fallback\r\n    x.rs");
}

// Git and DAP count LF bytes. LSP includes standalone CR too.
// Both must see absolute offsets with either sign of the dense row shift.
fn test_git_shifted_lines() {
    var text: u8[>..] = [];
    text.append("xy");
    for _ in 5000 { text.append("a\rb\r\nc\n"); }
    svc::update_buffer("/file", text, "rust", "/", true);
    // Edits only shift an index that exists.
    assert(lsp::row_shift(svc::snapshot_rows()) == 0);
    for extra in ["more", "", "xy"] {
        var next: u8[>..] = [];
        next.append(extra);
        next.append(text[2..]);
        let old_len = svc::snapshot_text().len - (text.len - 2);
        svc::update_buffer("/file", next, "rust", "/", false, [diff::Change { 0, old_len, 0, extra.len }]);
        assert(lsp::row_shift(svc::snapshot_rows()) == extra.len - 2);
        assert(svc::git_line_starts().len == 10001);
        hx::index_lines(next, svc::buffer.version);
        assert(svc::git_line_pos(0) == 0);
        for i in 5000 {
            let at = extra.len + 7*i;
            assert(svc::git_line_pos(2*i+1) == at+5);
            assert(svc::git_line_pos(2*i+2) == at+7);
            assert(svc::git_line_index(at+2) == 2*i);
            assert(svc::git_line_index(at+5) == 2*i+1);
            assert(lsp::indexed_start(next, svc::snapshot_rows(), 3*i+1) == at+2);
            assert(dap::frame_position(next, 2*i+1, 0, -1, svc::buffer.version) == at+5);
        }
    }
    hx::invalidate_lines();
}

fn test_git_commands() {
    let text = "a\nB\nc\ne\nf\n";
    svc::update_buffer("/file", text, "rust", "/", true);
    assert(svc::document().text == text && svc::head().len == 0);
    vcs::update_diff_base(svc::git_diff, "a\nb\nc\nd\ne\n", 0);
    svc::selections([hx::range(0, 1), hx::range(5, 6)], 0, false, 1);
    svc::goto_change(svc::Step.Next, 0);
    assert(svc::result.selections.len == 2);
    assert(svc::result.selections[0] == hx::range(2, 4));
    assert(svc::result.selections[1] == hx::range(6, 7));
    svc::clear_result();
    svc::selections([hx::range(2, 4)], 0, false, 1);
    svc::reset_change(2, 4);
    assert(svc::result.edits.len == 1 && svc::result.data == "b\n");
    svc::clear_result();
    svc::update_buffer("", "demo", "text", "/", true);
    assert(!svc::tabstop(true, 0));
}

fn test_completions() {
    var edits: hx::Range[>..] = [];
    completion::word_edits("prin\n", [hx::point(2), hx::point(4)], 0, edits);
    assert(edits.len == 1 && edits[0] == hx::range(0, 2));
    edits.clear();
    completion::word_edits("éx\nhi \nhi.\n", [hx::point(3), hx::point(7), hx::point(11)], 0, edits);
    assert(edits.len == 3 && edits[0] == hx::range(0, 3) && edits[1] == hx::point(7) && edits[2] == hx::point(11));
    assert(completion::source_filename_len("file:///a%2fb.rs") == 4);
    svc::update_buffer("", "print print pr", "rust", "/", true);
    svc::complete(null, 14);
    assert(svc::result.menu == "print\tword" && svc::menu.items.len == 1);
    let word = svc::menu.items[0];
    svc::clear_result();
    svc::local_completion(word, "print");
    assert(svc::result.edits[0].start == 12 && svc::result.selections[0] == hx::point(17));
    svc::clear_result();

    svc::update_buffer("/test.rs", "pr pr", "rust", "/", true);
    svc::selections([hx::point(2), hx::point(5)], 0, false, 1);
    var doc: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("{\"items\":[{\"label\":\"print\",\"kind\":3,\"insertTextFormat\":2,\"insertText\":\"print(${1:arg})$0\"}]}", doc, decoded);
    assert(err.len == 0);
    svc::complete(root, 2);
    assert(svc::result.menu == "print\tfunction" && svc::result.completion);
    svc::clear_result();
    svc::apply_completion(rpc::first(json::member(root, "items")), 2);
    assert(svc::result.edits.len == 2 && svc::result.data == "print(arg)print(arg)");
    assert(svc::result.selections.len == 2 && svc::result.selections[1] == hx::range(17, 20));
    svc::clear_result();
    svc::update_buffer("/test.rs", "print(arg) print(arg)", "rust", "/", false);
    assert(svc::tabstop(true, 7));
    assert(svc::result.selections[0] == hx::point(10) && svc::result.selections[1] == hx::point(21));
    svc::clear_result();
}

fn test_server_config() {
    // An explicitly empty provider is distinct from restarting all
    // providers. The stopped set must preserve the same boundaries.
    assert(svc::matches_server("", "first"));
    assert(!svc::matches_server("\xff", "first") && svc::matches_server("\xff", ""));
    assert(svc::matches_server("a\0b\xffsecond\xff", "a\0b"));
    assert(!svc::matches_server("a\0b\xffsecond\xff", "b"));
    svc::block_provider("");
    svc::block_provider("a\0b");
    assert(svc::blocked("") && svc::blocked("a\0b"));
    assert(!svc::blocked("a") && !svc::blocked("b"));
    svc::unblock_provider("a\0b");
    assert(!svc::blocked("a\0b") && svc::blocked(""));
    svc::unblock_provider("");
    assert(!svc::blocked(""));

    var user = toml::Tree {};
    service_source(user, "[[language]]\nname = 'foo'\nlanguage-servers = [ { name = 'my-lsp' }, 'second']\n[language-server.my-lsp]\ncommand = 'fake'\nargs = ['--stdio','foo bar']\ntimeout = 11\n[language-server.my-lsp.config.editor]\ncheck = true\nrules = [1,2,3]\n");
    var names: u8[>..] = [];
    lsp::server_names(user, "foo", names);
    assert(names == "my-lsp\xffsecond\xff");
    var plan = lsp::ServerConfig {};
    lsp::configure(user, "my-lsp", plan);
    assert(plan.name == "my-lsp" && plan.program == "fake");
    assert(plan.arguments == "--stdio\x00foo bar\0" && plan.timeout == 11);
    assert(plan.settings == "{\"editor\":{\"check\":true,\"rules\":[1,2,3]}}");
    var inline_plan = lsp::ServerConfig {};
    var inline_server = toml::Tree {};
    service_source(inline_server, "[language-server]\nhello = { command = 'example', args=['ok'], config={one='foo'} }");
    lsp::configure(inline_server, "hello", inline_plan);
    assert(inline_plan.program == "example" && inline_plan.arguments == "ok\0");
    assert(inline_plan.settings == "{\"one\":\"foo\"}");

    var layers = toml::Tree {};
    service_source(layers, "[language-server.'tool.v1']\ncommand='run'\nargs=['old']\nconfig.removed=true\ntimeout=9223372036854775807\n");
    service_source(layers, "[language-server.'tool.v1']\nargs=['']\nconfig.'a.b'=0xA\nconfig.a.b=1.5\n");
    var dotted = lsp::ServerConfig {};
    lsp::configure(layers, "tool.v1", dotted);
    assert(dotted.program == "run" && dotted.arguments == "\0");
    assert(dotted.settings == "{\"a\":{\"b\":1.5},\"a.b\":10}");
    assert(dotted.timeout == 9223372036854775807 && lsp::timeout_ms(dotted.timeout) > 0);
    assert(lsp::timeout_ms(0) == 0 && lsp::timeout_ms(7200) == 7200000);
    service_source(layers, "[[language]]\nname='markdown'\nword-completion=[true]\npath-completion=true\n");
    let words, paths, trigger = svc::completion_options(layers, "markdown");
    assert(words == 1 && paths == 1 && trigger == 0);

    var workspace: u8[>..] = [];
    lsp::find_workspace("/a/b/file.txt", "/a", "", workspace);
    assert(workspace == "/a");
}

fn test_client() {
    var client = lsp::Client {};
    var wire = rpc::Transport {};
    wire.handle = 1;
    svc_pool::add(client.cwd, "/workspace");
    svc_pool::add(client.folder, "file:///workspace");
    svc_pool::add(client.settings, "{\"editor\":{\"check\":true}}");
    assert(lsp::initialize(client, wire));
    let first = rpc::packet_data(rpc::packets(wire)[0]);
    let p, len = rpc::read_frame(first);
    check_kind(first[p..p + len], rpc::Kind.Request);
    var doc: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let init, _ = json::parse("{\"capabilities\":{\"textDocumentSync\":{\"change\":2,\"save\":{\"includeText\":true}},\"hoverProvider\":true,\"completionProvider\":{\"triggerCharacters\":[\".\"]}}}", doc, strings);
    assert(lsp::initialized(client, wire, init));
    assert(client.sync == lsp::TextSync.Incremental && client.save_text && svc_pool::bytes(client.triggers) == ".\x00");
    assert(lsp::supports(client, lsp::Method.Hover) && !lsp::supports(client, lsp::Method.Rename));
    assert(lsp::did_open(client, wire, "file:///test", "rust", "😀a\r\n", 1));
    assert(lsp::did_change(client, wire, "😀b\r\n", 2, 0, [diff::Change { 4, 5, 4, 5 }], "a"));
    assert(queued_contains(wire, "\"character\":2"));
    assert(queued_contains(wire, "\"text\":\"b\""));
    assert(lsp::did_save(client, wire, "😀b\r\n"));
    lsp::notify_close(wire, svc_pool::bytes(client.uri));
    lsp::detach(client);
    assert(wire.packets.len == 7 && client.uri.len == 0);
    for packet in rpc::packets(wire) {
        let data = rpc::packet_data(packet);
        let start, size = rpc::read_frame(data);
        assert(start > 0 && start + size == data.len);
        let body = data[start..];
        check_kind(body, if packet.request > 0 { rpc::Kind.Request } else { rpc::Kind.Notification });
    }
    var params: json::WireNode[>..] = [];
    var bytes: u8[>..] = [];
    let query, _ = json::parse("{\"items\":[{\"section\":\"editor.check\"},{\"section\":\"missing\"}]}", params, bytes);
    var out: u8[>..] = [];
    lsp::configuration(client, query, out);
    assert(out == "[true,null]");
    wire.handle = 0;
    lsp::shutdown(client, wire);
}

fn test_file_events() {
    assert(lsp::glob("*.rs", "src/main.rs", false));
    assert(!lsp::glob("*.rs", "src/main.rs", false, true));
    assert(lsp::glob("**/*.{rs,{toml,txt}}", "src/Cargo.toml", false, true));
    assert(lsp::glob("src/??.rs", "src/π.rs", false, true));
    assert(!lsp::glob("src/?.rs", "src/π.rs", false, true));
    assert(!lsp::glob("[broken", "[broken", false));
    var doc: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("{\"watchers\":[{\"globPattern\":{\"baseUri\":\"file:///src\",\"pattern\":\"**/*.{rs,toml}\"},\"kind\":3}],\"filters\":[{\"scheme\":\"file\",\"pattern\":{\"glob\":\"**/*.rs\",\"matches\":\"file\",\"options\":{\"ignoreCase\":true}}}]}", doc, decoded);
    assert(err.len == 0 && lsp::has_interest(root, "src/MAIN.RS", false));
    assert(!lsp::has_interest(root, "src/main.rs", true));
    var watchers = lsp::Watchers {};
    lsp::register(watchers, "a", root);
    lsp::register(watchers, "b", root);
    lsp::unregister(watchers, "a");
    assert(lsp::watched(watchers, "/src/main.rs", lsp::FileChange.Created));
    assert(lsp::watched(watchers, "/src/main/Cargo.toml", lsp::FileChange.Changed));
    assert(!lsp::watched(watchers, "/src/main.rs", lsp::FileChange.Deleted));
    assert(!lsp::watched(watchers, "/other/main.rs", lsp::FileChange.Changed));
    var wire = rpc::Transport {};
    wire.handle = 1;
    lsp::file_event(wire, watchers, "/src/foo.rs", lsp::FileChange.Changed);
    assert(queued_contains(wire, "workspace/didChangeWatchedFiles"));
    lsp::unregister(watchers, "b");
    assert(watchers.watchers.len == 0 && watchers.bytes.len == 0);
    wire.handle = 0;
    rpc::disconnect(wire);
    lsp::register(watchers, "main", root);
    assert(lsp::watched(watchers, "/src/foo.rs", lsp::FileChange.Created));
    let count = lsp::watch_rules.patterns.len;
    for _ in 100 { assert(lsp::watched(watchers, "//src/./bar.rs", lsp::FileChange.Changed)); }
    assert(count > 0 && lsp::watch_rules.patterns.len == count);

    // Invalidate a different server's matcher and reuse the arena.
    // The old ticket for /src/*.rs must not point at the new rule.
    var other = lsp::Watchers {};
    let query, err2 = json::parse("{\"watchers\":[{\"globPattern\":\"**/*.txt\"}]}", doc, decoded);
    assert(err2.len == 0);
    lsp::register(other, "other", query);
    assert(lsp::watched(other, "/src/foo.txt", lsp::FileChange.Changed));
    lsp::unregister(other, "other");
    lsp::register(other, "other", query);
    assert(lsp::watched(other, "/src/test.txt", lsp::FileChange.Changed));
    assert(!lsp::watched(watchers, "/src/test.txt", lsp::FileChange.Changed));
    assert(lsp::watched(watchers, "/src/saved.rs", lsp::FileChange.Created));
    lsp::reset(other);
    lsp::reset(watchers);
    assert(lsp::watch_rules.patterns.len == 0 && lsp::watch_rules.cost == 0);
}

fn test_progress() {
    var tasks = svc_pool::Span {};
    var doc: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse("{\"progressId\":\"1\",\"title\":\"Compile\",\"message\":\"file\",\"percentage\":40}", doc, decoded);
    var message: u8[>..] = [];
    dap::update_progress(tasks, dap_types::Event.ProgressStart, root, message, 1024);
    assert(tasks.len == 1 && message == "Debug: Compile - file (40%)");
    message.clear();
    let end, _ = json::parse("{\"progressId\":\"1\"}", doc, decoded);
    dap::update_progress(tasks, dap_types::Event.ProgressEnd, end, message, 1024);
    assert(tasks.len == 0 && message == "Debug: Compile - file");
    dap::reset_progress(tasks);
}

fn notify_work(client: lsp::Client&, data: const u8[:]) {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(data, nodes, decoded);
    assert(err.len == 0);
    if json::member(root, "value") == null { assert(svc::create_progress(client.id, root)); }
    else { svc::work_done(client, root); }
}

fn test_work_done() {
    var first = lsp::Client { id: 401, offers: lsp::offer_bit(lsp::Method.DocumentDiagnostic), .. };
    var second = lsp::Client { id: 402, .. };
    svc_pool::set(first.name, "rust");
    svc_pool::set(second.name, "lint");
    let file = svc::new_document("/app.rs", "/", "rust", default_services, 4);
    let helper = svc::new_document("/lib.rs", "/", "rust", default_services, 5);
    svc::associate(file, first.id, 0);
    svc::associate(file, second.id, 1);
    svc::associate(helper, second.id, 0);
    svc::clear_result();
    while event::pending(svc::messages) > 0 { let _ = svc::present(); svc::clear_result(); }
    assert(svc::spinner_ms("/app.rs") < 0);
    notify_work(first, "{\"token\":5}");
    assert(svc::spinner_ms("/app.rs") >= 0 && svc::spinner_ms("/lib.rs") < 0);
    let started = svc::progress[0].started;
    notify_work(first, "{\"token\":\"5\"}");
    notify_work(second, "{\"token\":5}");
    assert(svc::progress.len == 3 && svc::progress[1].started == started);
    assert(svc::spinner_ms("/lib.rs") >= 0);
    svc::preferences.progress = true;
    notify_work(first, "{\"token\":5,\"value\":{\"kind\":\"begin\",\"title\":\"Analysis\",\"message\":\"Checking\",\"percentage\":7}}");
    assert(svc::present() && svc::result.status == "rust:  7% Analysis ⋅ Checking");
    svc::clear_result();
    notify_work(first, "{\"token\":5,\"value\":{\"kind\":\"report\",\"percentage\":40}}");
    assert(svc::present() && svc::result.status == "rust: 40% Analysis");
    svc::clear_result();
    notify_work(first, "{\"token\":5,\"value\":{\"kind\":\"end\",\"message\":\"Done\"}}");
    assert(svc::present() && svc::result.status == "rust: Analysis ⋅ Done");
    assert(svc::progress.len == 2 && first.all_pulls.deadline < 0);
    svc::clear_result();
    svc::prompt_active(true);
    notify_work(first, "{\"token\":\"5\",\"value\":{\"kind\":\"end\"}}");
    svc::prompt_active(false);
    assert(svc::progress.len == 2 && event::pending(svc::messages) == 0);
    svc::preferences.progress = false;
    notify_work(first, "{\"token\":\"5\",\"value\":{\"kind\":\"end\"}}");
    assert(svc::present() && svc::result.clear_status && svc::result.status.len == 0);
    svc::clear_result();
    assert(!svc::result.clear_status && event::due(first.all_pulls, rpc::now()));
    assert(svc::spinner_ms("/app.rs") >= 0 && svc::spinner_ms("/lib.rs") >= 0);
    svc::clear_progress(second.id);
    assert(svc::spinner_ms("/app.rs") < 0 && svc::spinner_ms("/lib.rs") < 0);
    assert_reusable(svc::work_bytes);
    lsp::reset(first);
    lsp::reset(second);
    svc::close_documents();
}

fn test_connections() {
    svc::update_buffer("", "demo", "text", "/", true);
    svc::set_enabled(false);
    svc::stop_servers();
    assert(svc::diagnostic_at(0) == "");
    // Unit tests can address disconnected transports without launching a peer.
    assert(svc::allocate_connection() == 0);
    svc::set_enabled(true);
}

fn test_service_responses() {
    var doc: json::WireNode[>..] = [];
    var bytes: u8[>..] = [];
    let root, err = json::parse("{\"contents\":[{\"language\":\"rust\",\"value\":\"fn aa()\"},\"doc\"],\"signatures\":[{\"label\":\"abc()\"}],\"hints\":[{\"position\":{\"line\":0,\"character\":2},\"label\":[{\"value\":\": int\"}]}],\"changes\":{\"file:///test\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":2}},\"newText\":\"xy\"}]}}", doc, bytes);
    assert(err.len == 0);
    var out: u8[>..] = [];
    lsp::hover(root, out);
    assert(find(out, "fn aa()") > 0 && ends_with(out, "doc"));
    out.clear();
    lsp::signature_help(root, out);
    assert(out == "abc()");
    svc::update_buffer("/test", "abc", "rust", "/", true);
    let c = svc::connections[0];
    lsp::remove_hints(svc::hints, c.client.id);
    lsp::append_inlay_hints(svc::document(), json::member(root, "hints"), c.client.id, svc::hints, 0);
    assert(svc::hints.labels == ": int");
    assert(svc::workspace_edit(c, root) && svc::has_workspace_edits());
    var staged: u8[>..] = [];
    assert(svc::take_workspace_edit(staged) == c.client.id && !svc::has_workspace_edits());
    assert(find(staged, "\"changes\":{\"file:///test\"") >= 0);
    assert(!svc::workspace_edit(c, json::member(root, "hints")) && !svc::busy());
    assert(svc::document_edits(c, "file:///test", rpc::first(json::member(root, "changes"))));
    assert(svc::result.edits.len == 1 && svc::result.data == "xy");
    svc::clear_result();
    svc::receive_diagnostics(c, "file:///test", diagnostic_batch::UNVERSIONED, "", json::member(root, "hints"));
    svc::goto_diagnostic(svc::Step.Next, 0);
}

fn test_symbols() {
    svc::set_enabled(false);
    svc::sync("/test.rs", "fn abc() { }\n", "rust", "/");
    svc::syntax_picker(false, "no tree");
    assert(svc::present() && svc::result.menu == "" && svc::result.status == "no tree");
    svc::clear_result();
    var doc: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"name\":\"abc\",\"kind\":12,\"selectionRange\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":6}},\"location\":{\"uri\":\"file:///test.rs\",\"range\":{\"start\":{\"line\":0,\"character\":3},\"end\":{\"line\":0,\"character\":6}}}}]", doc, decoded);
    assert(err.len == 0);
    svc::outlined.append(svc::buffer.uri);
    svc::receive_rows(svc::connections[0], rpc::Request { method: lsp::Method.DocumentSymbol, .. }, root);
    assert(svc::result.menu == "function\tabc\t");
    svc::clear_result();
    svc::receive_rows(svc::connections[0], rpc::Request { method: lsp::Method.GotoDefinition, .. },
                      json::member(rpc::first(root), "location"));
    assert(svc::result.path == "/test.rs" && svc::result.row == -1 && svc::result.center);
    assert(svc::result.selections[0] == hx::range(6, 3));
    svc::clear_result();
    svc::closed("/test.rs");
    svc::set_enabled(true);
}

fn saved_hidden(file: const u8[:], text: const u8[:], language: const u8[:], cwd: const u8[:],
                encoding_name: const u8[:] = "", local: bool = false, servers: bool = true) {
    svc::sync_hidden(file, text, language, cwd, encoding_name, local, servers);
    if svc::document_index(file) < 0 { return; }
    svc::wrote(svc::writing(file, text), true);
    svc::file_written(file);
}

fn saved() {
    svc::wrote(svc::writing(svc::buffer.path, svc::snapshot_text()), true);
    svc::file_written(svc::buffer.path);
}

fn wait_service(kind: const u8[:], timeout: i64 = 3000) {
    let until = rpc::now() + timeout;
    while rpc::now() < until {
        let _ = svc::poll();
        if kind == "response" && svc::busy() { return; }
        if kind == "saved" && svc::result.status == "Saved" { return; }
        if kind == "diagnostics" && svc::diagnostic_records().entries.len == 2 &&
           svc::hints.items.len == 1 && svc::link_cache.rows.len == 7 { return; }
        if svc::result.status.len > 0 {
            print("service status: ", svc::result.status);
            svc::result.status.clear();
        }
        sleep_ms(1);
    }
    print("timed out waiting for ", kind);
    assert(false);
}

fn wait_ready(timeout: i64 = 5000) {
    let until = rpc::now() + timeout;
    while initializing() && rpc::now() < until {
        // Some fixtures never answer one of the servers.
        if until - rpc::now() < timeout - 500 {
            for c in svc::connections { if c.client.focused && c.client.initialized { return; } }
        }
        let _ = svc::poll();
        sleep_ms(1);
    }
    assert(!initializing());
}

// The fixture offers "No" and "Yes".
fn answer_yes() {
    let until = rpc::now() + 3000;
    while svc::questions.len == 0 && rpc::now() < until { let _ = svc::poll(); sleep_ms(1); }
    assert(svc::questions.len == 1 && svc::questions[0].count == 2);
    svc::questions[0].choice = 1;
    svc::answer_question(true);
}

// A command asks the servers that are ready. It does not wait for others.
fn issue(command: svc::Command, arg: const u8[:] = "", cursor: i64 = 5, timeout: i64 = 3000) {
    svc::clear_result();
    wait_ready();
    svc::command(command, arg, cursor, 5, 7);
    wait_service("response", timeout);
}

fn test_language_server(root: const u8[:]) {
    var file: u8[>..] = [];
    format(file, root, "/💡 test.rs");
    svc::set_enabled(true, true);
    svc::clear_result();
    svc::sync(file, "💡 pr\npr\n", "rust", root);
    svc::begin_views();
    svc::track_view(0, svc::foreground, 0, 24);
    svc::end_views();
    issue(svc::Command.Hover);
    assert(svc::result.popup == "💡 help");
    var names: u8[>..] = [];
    svc::prompt_names(keys::Completer.WorkspaceCommand, names);
    assert(names == "fixture.apply\xff");
    names.clear();
    svc::prompt_names(keys::Completer.ActiveServers, names);
    assert(names == "rust\xff");
    svc::clear_result();
    wait_service("diagnostics");
    assert(svc::diagnostic_at(6) == "Check pr");
    assert(svc::diagnostic_at(9) == "Pull diagnostic");
    svc::focus(5, 5, 7);
    assert(!svc::action_hint(true));
    let hint_timeout = rpc::now() + 2000;
    while !svc::action_hint(true) && rpc::now() < hint_timeout {
        let _ = svc::poll();
        sleep_ms(1);
    }
    assert(svc::action_hint(true) && !svc::busy());
    svc::focus(8, 8, 9);
    assert(!svc::action_hint(true));
    let _ = svc::poll();
    assert(!svc::action_hint(false));
    assert(svc::hints.items[0].pos == 7 && svc::hints.labels == ": u32");
    svc::clear_result();
    var urls: u8[>..] = [];
    var matched: bool[>..] = [];
    svc::document_links([hx::range(0, 5), hx::range(7, 5), hx::point(7), hx::point(8), hx::range(9, 10)],
                        tui::Split.Horizontal, matched, urls);
    assert(matched.len == 5 && !matched[0] && matched[1] && !matched[2] && matched[3] && matched[4]);
    assert(ends_with(urls, "/second.rs\x00https://example.invalid/\x00"));
    assert(svc::resolution.requests.len == 3);
    wait_service("response");
    assert(svc::result.url == svc::buffer.uri && svc::result.split == tui::Split.Horizontal);
    svc::clear_result();
    wait_service("response");
    assert(ends_with(svc::result.url, "/second.rs") && svc::result.split == tui::Split.Horizontal);
    assert(svc::resolution.requests.len == 0);
    issue(svc::Command.SignatureHelp);
    assert(svc::result.popup == "pr(input)\n\nShow input");
    issue(svc::Command.Goto { svc::Place.Definition });
    assert(svc::result.selections[0] == hx::range(7, 5));
    issue(svc::Command.Goto { svc::Place.Declaration });
    assert(ends_with(svc::result.path, "second.rs") && svc::result.row == -1);
    assert(svc::result.selections[0] == hx::range(7, 5));
    issue(svc::Command.References);
    assert(svc::menu.items.len == 2);
    svc::clear_result();
    svc::accept(1);
    assert(svc::result.selections[0] == hx::range(10, 8));
    issue(svc::Command.SelectReferences, "", 8);
    assert(svc::result.selections.len == 2 && svc::result.primary == 1);
    svc::clear_result();
    svc::lsp_options(true, false, true);
    svc::focus(5, 5, 6);
    let wait = rpc::now() + 2000;
    while svc::document_highlights(svc::foreground, -1).len == 0 && rpc::now() < wait {
        let _ = svc::poll();
        sleep_ms(1);
    }
    assert(svc::result.selections.len == 0);
    assert(svc::document_highlights(svc::foreground, -1) == [hx::range(5, 7), hx::range(8, 10)]);
    issue(svc::Command.References);
    assert(svc::result.selections.len == 1 && svc::result.selections[0] == hx::range(10, 8));
    svc::lsp_options();
    assert(svc::document_highlights(svc::foreground, -1).len == 0);
    var renamed: u8[>..] = [];
    format(renamed, root, "/renamed test.rs");
    svc::did_create(file);
    svc::did_create("/unrelated.py");
    svc::did_move(file, renamed, false, true);
    svc::did_delete(renamed);
    issue(svc::Command.PrepareRename);
    assert(svc::result.ask == (svc::Ask.Value { svc::Command.Rename }) && svc::result.prompt == "original");
    issue(svc::Command.Rename, "print");
    assert(svc::has_workspace_edits() && svc::result.renaming);
    var staged: u8[>..] = [];
    let _ = svc::take_workspace_edit(staged);
    var updated: u8[>..] = [];
    updated.append(svc::snapshot_text());
    staged_text(staged, file, updated);
    assert(starts_with(updated, "💡 print"));
    var second: u8[>..] = [];
    format(second, root, "/second.rs");
    updated.clear();
    updated.append("💡 pr\n");
    staged_text(staged, second, updated);
    assert(updated == "💡 print\n");
    issue(svc::Command.Format);
    assert(svc::result.data == "PR");
    issue(svc::Command.FormatSelection);
    assert(svc::result.data == "PR");
    issue(svc::Command.Symbols { workspace: false, from: svc::SymbolSource.Server });
    assert(svc::result.menu == "function\tpr\t");
    svc::command(svc::Command.Symbols { workspace: true, from: svc::SymbolSource.Server }, "", 5, 5, 7);
    svc::clear_result();
    svc::workspace_query("p");
    wait_service("response");
    assert(svc::result.menu == "function\tpr\t\tsecond.rs");
    issue(svc::Command.CodeAction);
    assert(svc::result.menu == "Fix pr\nPrefer\nExtract\nFirst\nSecond\nFallback\nOrganize");
    assert(svc::result.dialog && svc::result.table == pick::Table.Menu);
    svc::clear_result();
    svc::accept(0);
    wait_service("response");
    take_staged(file, svc::snapshot_text(), updated);
    assert(starts_with(updated, "💡 print"));
    issue(svc::Command.CodeAction);
    svc::clear_result();
    svc::accept(5);
    take_staged(file, svc::snapshot_text(), updated);
    assert(starts_with(updated, "💡 original"));
    issue(svc::Command.WorkspaceCommand);
    assert(svc::result.menu == "fixture.apply");
    svc::clear_result();
    svc::accept(0);
    answer_yes();
    svc::clear_result();
    svc::command(svc::Command.WorkspaceCommand, "fixture.apply 10 true \"hello world\" [1, 2] {\"a\":\"x\"}", 5, 5, 7);
    answer_yes();
    issue(svc::Command.Complete { .. }, "", 7);
    assert(starts_with(svc::result.menu, "print\tfunction"));
    svc::clear_result();
    var docs: u8[>..] = [];
    assert(!svc::completion_documentation(1, docs));
    let ready = svc::menu.resolve_due.deadline;
    assert(ready > 0 && svc::menu.resolve_index == 1);
    svc::poll_resolution(ready - 1);
    assert(svc::menu.items[1].pending == 0);
    svc::poll_resolution(ready);
    assert(svc::menu.items[1].pending > 0);
    svc::accept(1);
    wait_service("response");
    assert(svc::result.data == "println()");
    issue(svc::Command.Complete { .. }, "", 7);
    svc::clear_result();
    assert(!svc::completion_documentation(0, docs));
    let preview_end = rpc::now() + 1000;
    while !svc::menu.items[0].resolved && rpc::now() < preview_end {
        let _ = svc::poll();
        sleep_ms(1);
    }
    assert(svc::completion_documentation(0, docs) && docs == "Print a line");
    assert(!svc::has_workspace_edits());
    svc::accept(0);
    wait_service("response");
    assert(svc::result.edits[0].start == 5 && svc::result.edits[0].end == 7);
    assert(svc::result.data == "print(input)" && svc::result.selections[0] == hx::range(11, 16));
    svc::clear_result();
    svc::command(svc::Command.SignatureHelp, "", 5, 5, 7);
    let _ = svc::poll();
    // The next request cancels this one. The answer that still comes is ignored.
    svc::command(svc::Command.SignatureHelp, "", 5, 5, 7);
    svc::sync(file, "💡 print(input)\npr\n", "rust", root);
    svc::command(svc::Command.GotoTabstop { forward: true }, "", 11, 11, 16);
    assert(svc::result.selections[0] == hx::point(17));
    assert(svc::diagnostic_at(9) == "Check pr");
    svc::clear_result();
    saved();
    wait_service("saved");
    assert(svc::result.popup.len == 0);
    svc::stop();
    svc::clear_result();
    print("Language server integration passed");
}

// Compare :debug-remote argument parsing without opening a socket.
fn debug_address_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    var out: u8[>..] = [];
    for text in split(input, 0) {
        if text.len == 0 { continue; }
        var config = dap::Config {};
        if !dap::parse_address(config, text) { out.append("-\n"); continue; }
        var bytes: u8[..16] = [];
        let scope = net::address(config.host, bytes);
        format(out, config.port, "/", scope);
        for b in bytes { format(out, "/", b as i64); }
        out.push('\n');
    }
    assert(unix::write_all(1, out));
}

fn debug_template_cases() {
    var cwd: u8[>..] = [];
    assert(path::working_dir(cwd));
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::WireNode[>..] = [];
        var bytes: u8[>..] = [];
        let root, err = json::parse(line, nodes, bytes);
        assert(err.len == 0);
        var config = dap::Config {};
        config.configured = true;
        config.program.append("test");
        config.transport.append("stdio");
        config.templates.push('[');
        rpc::value(config.templates, json::member(root, "template"));
        config.templates.push(']');
        var args: u8[>..] = [];
        cmdline::push_quoted(args, "trial");
        var item .= rpc::first(json::member(root, "params"));
        while item {
            let text, valid = json::as_string(item);
            assert(valid);
            cmdline::push_quoted(args, text);
            item .= item.next;
        }
        assert(dap::start_params(config, args, false, "", cwd));
        print(config.params);
    }
}

fn test_adapter_config() {
    var values = dap::Params {};
    dap::add_param(values, "{1}{1}");
    dap::add_param(values, "{2}{2}");
    dap::add_param(values, "four");
    var expanded: u8[>..] = [];
    assert(!dap::substitute("{0}", values, expanded, 15));
    expanded.clear();
    assert(dap::substitute("{0}", values, expanded, 16));
    assert(expanded == "fourfourfourfour");
    var c = dap::Config {};
    configure_adapter(c, "rust", "");
    assert(dap::start_params(c, "binary '/bin/demo app'", false, "/test.rs", "/project"));
    assert(c.request == dap_types::Command.Launch && c.params == "{\"cwd\":\"/project\",\"program\":\"/bin/demo app\"}");
    var d = dap::Config {};
    configure_adapter(d, "rust", "");
    assert(dap::start_params(d, "127.0.0.1:12345 attach 187", true, "/test.rs", "/project"));
    assert(d.tcp && d.host == "127.0.0.1" && d.port == 12345 && d.request == dap_types::Command.Attach);
    assert(d.params == "{\"cwd\":\"/project\",\"pid\":187}");
    var go = dap::Config {};
    configure_adapter(go, "go", "");
    var args: u8[>..] = [];
    dap::tcp_args(go, 2345, args);
    assert(args == "dap\x00-l\x00127.0.0.1:2345\x00");
    go.port_arg.clear();
    args.clear();
    dap::tcp_args(go, 2345, args);
    assert(args == "dap\x00\x00");
    go.port_arg.append("  {{}:{{}}-{}\t{}   ");
    args.clear();
    dap::tcp_args(go, 8080, args);
    assert(args == "dap\x00\x00\x00{8080:{8080}-8080\t8080\x00\x00\x00\x00");
    var user = dap::Config {};
    configure_adapter(user, "custom", "[[language]]\nname='custom'\nscope='source.custom'\nfile-types=[]\n[language.debugger]\nname='custom'\ncommand='fixture'\ntransport='stdio'\nargs=['debug']\n[[language.debugger.templates]]\nname='run'\nrequest='launch'\ncompletion=['binary']\n[language.debugger.templates.args]\ncommands=['load {0}', 'run']\n");
    assert(user.program == "fixture" && user.arguments == "debug\0");
    assert(dap::start_params(user, "run main", false, "/test.rs", "/project"));
    assert(user.params == "{\"cwd\":\"/project\",\"commands\":[\"load main\",\"run\"]}");

    var layers = toml::Tree {};
    var err: u8[>..] = [];
    assert(langconfig::add(layers, "[[language]]\nname='go'\ndebugger={name='prior',command='old',transport='tcp',args=['old'],templates=[]}", err));
    var source: u8[>..] = [];
    format(source, "[[language]]\nname='go'\n[language.debugger]\nname='fixture'\ntransport='stdio'\ncommand='run'\n",
        "templates=[['local','launch',[['binary','pid','1']],",
        "{'a.b'='{0}',a.b=0x40,flags=[true,nan,1979-05-27]}]]\n");
    assert(langconfig::add(layers, source, err));
    var merged = dap::Config {};
    dap::configure(merged, "go", layers);
    assert(merged.name == "fixture" && merged.program == "run" && !merged.tcp && !merged.has_port_arg);
    assert(merged.arguments.len == 0 && merged.port_arg.len == 0);
    assert(dap::start_params(merged, "local 17", false, "/test.go", "/project"));
    assert(merged.params == "{\"cwd\":\"/project\",\"a\":{\"b\":64},\"a.b\":17,\"flags\":[true,null,\"1979-05-27\"]}");
    var invalid = dap::Config {};
    configure_adapter(invalid, "go", "[[language]]\nname='go'\ndebugger={name='incomplete',transport='stdio'}");
    assert(!dap::start_params(invalid, "", false, "/test.go", "/project"));
    assert(ends_with(invalid.error, "missing field \x60templates\x60\nin \x60debugger\x60\n"));
}

fn check_evaluation(expression: const u8[:], expected: const u8[:]) {
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.Evaluate }, expression, 0, 0, 0);
    let deadline = rpc::now() + 3000;
    while rpc::now() < deadline {
        let _ = svc::poll();
        assert(!svc::busy());
        if svc::result.status == expected { return; }
        svc::clear_result();
        sleep_ms(1);
    }
    assert(false);
}

fn test_adapter(root: const u8[:]) {
    var terminal: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_TERMINAL", terminal) {
        dap::terminal(terminal, "--test-terminal\x00--");
        assert(dap::terminal_available());
    }
    svc::set_enabled(false);
    var file: u8[>..] = [];
    format(file, root, "/💡 test.rs");
    svc::sync(file, "💡 pr\npr\n", "rust", root);
    svc::clear_result();
    issue(svc::Command.Debug { dap::Command.Launch });
    assert(starts_with(svc::result.menu, "binary"));
    svc::clear_result();
    svc::accept(0);
    assert(svc::result.ask == (svc::Ask.Value { svc::Command.Debug { dap::Command.Parameter } }) && svc::result.title == "binary: ");
    assert(dap::parameter_completer() == keys::Completer.Filename);
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.ToggleBreakpoint }, "", 8, 8, 9);
    svc::command(svc::Command.Debug { dap::Command.EditBreakpoint { dap::BreakpointText.Condition } }, "x > 0", 8, 8, 9);
    svc::command(svc::Command.Debug { dap::Command.EditBreakpoint { dap::BreakpointText.LogMessage } }, "x={x}", 8, 8, 9);
    assert(dap::points.entries.len == 1 && dap::breakpoint_value(dap::BreakpointText.LogMessage, 8) == "x={x}");
    issue(svc::Command.Debug { dap::Command.PrepareBreakpoint { dap::BreakpointText.LogMessage } }, "", 8);
    assert(svc::result.ask == (svc::Ask.Value { svc::Command.Debug { dap::Command.EditBreakpoint { dap::BreakpointText.LogMessage } } }) && svc::result.prompt == "x={x}");
    issue(svc::Command.Debug { dap::Command.PrepareBreakpoint { dap::BreakpointText.Condition } }, "", 8);
    assert(svc::result.ask == (svc::Ask.Value { svc::Command.Debug { dap::Command.EditBreakpoint { dap::BreakpointText.Condition } } }) && svc::result.prompt == "x > 0");
    issue(svc::Command.Debug { dap::Command.Parameter }, file);
    assert(dap::stopped() && dap::session().thread == 11 && dap::session().frames.len == 2);
    assert(svc::result.selections[0] == hx::range(8, 9) && dap::current_line(file) == 1);
    assert(dap::points.entries[0].verified && dap::points.entries[0].id == 99);
    assert(dap::session().progress.len == 0);
    issue(svc::Command.Debug { dap::Command.Frames });
    assert(svc::result.preview && svc::menu.items.len == 2 && find(svc::result.menu, "inner") >= 0);
    svc::clear_result();
    svc::accept(1);
    assert(svc::result.selections[0] == hx::range(6, 7) && dap::current_line(file) == 0);
    issue(svc::Command.Debug { dap::Command.Threads });
    assert(svc::result.preview && svc::menu.items.len == 2 && svc::result.menu == "main\tbreakpoint\nsecond\tunknown");
    svc::clear_result();
    svc::accept(1);
    wait_service("response");
    assert(dap::session().thread == 12 && dap::session().selected == 0);
    issue(svc::Command.Debug { dap::Command.Variables });
    assert(svc::result.popup_kind == tui::PopupKind.Variables && svc::result.popup == "▸ Locals\nvalues: list = [42]");
    issue(svc::Command.Debug { dap::Command.Variables });
    var expected: u8[>..] = [];
    for i in 20..29 {
        if i > 20 { expected.push('\n'); }
        format(expected, "▸ group", i);
        if i != 22 { format(expected, "\nn = ", i); }
    }
    assert(svc::result.popup == expected);
    check_evaluation("x * 2", "84");
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.Exceptions { stop: true } }, "", 8, 8, 9);
    svc::command(svc::Command.Debug { dap::Command.Exceptions { stop: false } }, "", 8, 8, 9);
    svc::command(svc::Command.Debug { dap::Command.Evaluate }, "stale", 8, 8, 9);
    for cmd in [dap::Command.Next, dap::Command.StepIn, dap::Command.StepOut, dap::Command.Restart] {
        issue(svc::Command.Debug { cmd });
        assert(svc::result.popup.len == 0 && svc::result.selections.len == 1);
    }
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.Continue }, "", 8, 8, 9);
    let until = rpc::now() + 3000;
    while rpc::now() < until && dap::session().stage != dap::Stage.Running {
        let _ = svc::poll();
        sleep_ms(1);
    }
    assert(dap::session().stage == dap::Stage.Running);
    issue(svc::Command.Debug { dap::Command.Pause });
    assert(svc::menu.items.len == 2 && svc::menu.items[0].pause);
    svc::clear_result();
    svc::accept(0);
    wait_service("response");
    assert(dap::stopped() && dap::session().thread == 11);
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.ToggleBreakpoint }, "", 8, 8, 9);
    assert(dap::points.entries.len == 0);
    svc::command(svc::Command.Debug { dap::Command.Terminate }, "", 8, 8, 9);
    let timeout = rpc::now() + 3000;
    while rpc::now() < timeout && dap::running() {
        let _ = svc::poll();
        sleep_ms(1);
    }
    assert(!dap::running());
    svc::stop();
    svc::clear_result();
    dap::terminal("", "");
    print("Debug adapter integration passed");
}

fn test_debugpy(arg: const u8[:]) {
    var file: u8[>..] = [];
    var cwd: u8[>..] = [];
    assert(env("GOOSE_HELIX_TEST_DAP_PATH", file));
    var text: u8[>..] = [];
    assert(read_file(file, text));
    cwd.append(path::parent(file));
    svc::set_enabled(false);
    svc::sync(file, text, "python", cwd);
    let at = hx::line_pos(text, 1);
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.ToggleBreakpoint }, "", at, at, at + 1);
    issue(svc::Command.Debug { dap::Command.Connect }, arg, 5, 10000);
    assert(dap::stopped() && dap::current_line(file) == 1);
    assert(dap::points.entries[0].verified);
    check_evaluation("x + 1", "42");
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.Continue }, "", at, at, at + 1);
    let until = rpc::now() + 5000;
    while rpc::now() < until && dap::running() {
        let _ = svc::poll();
        svc::clear_result();
        sleep_ms(1);
    }
    assert(!dap::running());
    svc::stop();
    print("Debugpy loopback integration passed");
}

// helix-term/tests/test/dap_background.rs
fn test_breakpoint_revisions() {
    dap::reset();
    dap::points.data.clear();
    dap::points.sources.clear();
    dap::points.entries.clear();
    let a = dap::ensure_source("/tmp/one.rs");
    let b = dap::ensure_source("/tmp/two.rs");
    dap::points.entries.push(dap::Breakpoint { source: a, line: 0, .. });
    dap::points.entries.push(dap::Breakpoint { source: b, line: 1, .. });
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::session().stage = dap::Stage.Launching;
    dap::session().can_configure = true;
    dap::configure_breakpoints();
    assert(dap::session().pending_configuration == 2 && dap::wire().pending.len == 2);
    dap::points.entries[0].line = 1;
    dap::set_breakpoints(a);
    dap::points.entries[0].line = 2;
    dap::set_breakpoints(a);
    assert(dap::wire().seq == 2 && dap::source_sync(a).queued);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":1,\"success\":true,\"body\":{\"breakpoints\":[{\"id\":22,\"line\":1,\"verified\":true}]}}");
    assert(dap::points.entries[0].line == 2 && !dap::points.entries[0].has_id);
    assert(dap::wire().seq == 3 && dap::session().pending_configuration == 2);
    assert(queued_contains(dap::wire(), "\"line\":3"));
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":3,\"success\":true,\"body\":{\"breakpoints\":[{\"id\":25,\"line\":4,\"column\":8,\"verified\":true}]}}");
    assert(dap::points.entries[0].column == 8 && dap::points.entries[0].line == 3);
    assert(dap::points.entries[0].id == 25 && dap::points.entries[0].verified);
    assert(dap::wire().seq == 3 && dap::session().pending_configuration == 1);
    while event::pending(svc::messages) > 0 { svc::clear_result(); let _ = svc::present(); }
    svc::clear_result();
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":2,\"success\":false,\"message\":\"Unavailable\"}");
    let _ = svc::present();
    assert(svc::result.error && svc::result.status == "Failed to set breakpoints: None");
    svc::clear_result();
    assert(dap::wire().seq == 4 && dap::session().pending_configuration == 0);
    assert(rpc::pending(dap::wire())[0].command == dap_types::Command.ConfigurationDone);
    assert(dap::session().stage == dap::Stage.Running);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":4,\"success\":false}");
    let _ = svc::present();
    assert(svc::result.error && svc::result.status == "Debugger configuration failed: None");
    svc::clear_result();
    dap::dispatch("{\"type\":\"event\",\"event\":\"breakpoint\",\"body\":{\"reason\":\"changed\",\"breakpoint\":{\"id\":25,\"message\":\"Moved\",\"verified\":false}}}");
    let point = dap::points.entries[0];
    assert(!point.verified && point.column == 8 && dap::field(dap::points.data, point.message) == "Moved");
    let _ = svc::present();
    assert(!svc::result.error && svc::result.status == "Breakpoint: Moved");
    svc::clear_result();
    // A reply with a malformed trailing breakpoint must not apply the
    // valid prefix. The failed request still leaves the queue.
    dap::set_breakpoints(a);
    assert(dap::source_sync(a).pending && dap::wire().seq == 5);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":5,\"success\":true,\"body\":{\"breakpoints\":[{\"id\":11,\"line\":5,\"verified\":true},{\"id\":99}]}}");
    assert(!dap::source_sync(a).pending && dap::points.entries[0] == point);
    let _ = svc::present();
    assert(svc::result.error && starts_with(svc::result.status, "Failed to set breakpoints: "));
    svc::clear_result();
    dap::dispatch("{\"type\":\"event\",\"event\":\"breakpoint\",\"body\":{\"reason\":\"removed\",\"breakpoint\":{\"id\":25}}}");
    assert(dap::points.entries.len == 2 && dap::points.entries[0] == point);
    dap::dispatch("{\"type\":\"event\",\"event\":\"breakpoint\",\"body\":{\"reason\":\"removed\",\"breakpoint\":{\"id\":25,\"verified\":false}}}");
    assert(dap::points.entries.len == 1);
    dap::wire().handle = 0;
    dap::reset();
    dap::points.data.clear();
    dap::points.sources.clear();
    dap::points.entries.clear();
}

fn test_dap_generation() {
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::begin_stop(5, true);
    assert(dap::wire().pending.len == 2 && rpc::pending(dap::wire())[0].command == dap_types::Command.StackTrace);
    dap::step(dap_types::Command.Next);
    assert(dap::session().stage == dap::Stage.Resuming);
    dap::begin_stop(7);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":1,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":20,\"name\":\"frame\",\"line\":1,\"column\":1}]}}");
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":3,\"success\":true}");
    assert(dap::session().stage == dap::Stage.Paused && dap::session().thread == 7 && dap::session().frames.len == 0);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":4,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":21,\"name\":\"frame\",\"line\":1,\"column\":1}]}}");
    assert(dap::session().frames.len == 1 && svc_pool::view(dap::frame_pool, dap::session().frames)[0].id == 21);
    dap::wire().handle = 0;
    dap::session().stage = dap::Stage.Initializing;
    dap::terminate();
    assert(!dap::running() && dap::wire().pending.len == 0 && dap::session().frames.len == 0);
}

fn test_dap_wire_response() {
    while event::pending(svc::messages) > 0 { svc::clear_result(); let _ = svc::present(); }
    svc::clear_result();
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::begin_stop(7);
    // A malformed trailing row must not leave the first row in the cache.
    dap::dispatch("{\"type\":\"response\",\"command\":\"stackTrace\",\"request_seq\":1,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":5,\"name\":\"fn\",\"line\":1,\"column\":1},{\"id\":9}]}}");
    assert(dap::session().frames.len == 0 && dap::session().stacks.len == 0 && dap::session().cached_frames.len == 0);
    let _ = svc::present();
    assert(svc::result.error && starts_with(svc::result.status, "Failed to get stack frames: "));
    svc::clear_result();
    dap::stack_trace(7);
    dap::dispatch("{\"type\":\"response\",\"command\":\"stackTrace\",\"request_seq\":2,\"success\":true,\"body\":[1,[[5,\"fn\",null,1,1,null,null,null,null,null,null]]]}");
    assert(dap::session().selected == 0 && svc_pool::view(dap::frame_pool, dap::session().frames)[0].id == 5);
    let selection = dap::session().generation;
    dap::evaluate("count");
    dap::request_variables();
    dap::request_variables();
    assert(dap::session().generation == selection);
    dap::dispatch("{\"type\":\"response\",\"command\":\"scopes\",\"request_seq\":4,\"success\":true,\"body\":{\"scopes\":[{}]}}");
    assert(event::pending(svc::messages) == 0 && dap::session().scope_sent == 0);
    dap::dispatch("{\"type\":\"response\",\"command\":\"evaluate\",\"request_seq\":3,\"success\":true,\"body\":[\"42\",null,null,0,null,null,null]}");
    let _ = svc::present();
    assert(svc::result.status == "42" && !svc::result.error);
    svc::clear_result();
    dap::dispatch("{\"type\":\"response\",\"command\":\"scopes\",\"request_seq\":5,\"success\":true,\"body\":{\"scopes\":[[\"Locals\",null,0,null,null,false,null,null,null,null,null]]}}");
    assert(dap::session().scope_sent == 1);
    dap::dispatch("{\"type\":\"response\",\"command\":\"variables\",\"request_seq\":6,\"success\":true,\"body\":{\"variables\":[{\"name\":\"count\",\"value\":\"0\",\"value\":\"42\",\"variablesReference\":0}]}}");
    assert(svc::result.popup == "▸ Locals\ncount = 42");
    svc::clear_result();
    dap::evaluate("count");
    dap::select_frame(0);
    dap::dispatch("{\"type\":\"response\",\"command\":\"evaluate\",\"request_seq\":7,\"success\":true,\"body\":{\"result\":\"stale\",\"variablesReference\":0}}");
    assert(event::pending(svc::messages) == 0 && dap::wire().pending.len == 0);
    dap::wire().handle = 0;
    dap::reset();
}

fn adapter_stage(stage: dap::Stage) {
    let deadline = rpc::now() + 3000;
    while dap::session().stage != stage && rpc::now() < deadline {
        dap::poll();
        sleep_ms(1);
    }
    assert(dap::session().stage == stage);
}

// Real TCP tests mirror helix-term/tests/test/dap_background.rs. The server
// is tests/services/background.py, where each expected request acts as a
// barrier instead of using a sleep to race the receive loop.
fn test_background_dap(address: const u8[:], refused: const u8[:], busy: const u8[:]) {
    var unavailable = dap::Config {};
    assert(dap::parse_address(unavailable, refused));
    assert(dap::connect(unavailable, "."));
    let start = rpc::now();
    adapter_stage(dap::Stage.Offline);
    assert(rpc::now() - start < 1000);
    var error: u8[>..] = [];
    let level, found = event::receive(svc::messages, error);
    assert(found && level == event::Severity.Error);
    assert(error == "Failed to start debug adapter: IO Error: Connection refused (os error 111)");

    var blocked = dap::Config {};
    assert(dap::parse_address(blocked, busy));
    assert(dap::connect(blocked, "."));
    let before = rpc::now();
    dap::poll();
    assert(rpc::now() - before < 500 && dap::session().stage == dap::Stage.Connecting);
    let handle = dap::wire().handle;
    assert(proc::alive(handle));
    dap::terminate();
    assert(!dap::running() && !proc::alive(handle));

    var config = dap::Config {};
    assert(dap::parse_address(config, address));
    config.name.append("background");
    config.params.append("{\"program\":\"test program\"}");
    for prepared in 2 {
        dap::start_adapter(config, ".");
        adapter_stage(dap::Stage.Initializing);
        let connection = dap::wire().handle;
        assert(proc::alive(connection));
        if prepared == 1 { assert(unix::hx_poll(proc::children[connection - 1].io, -1, 1, 2000) > 0); }
        dap::terminate();
        assert(!dap::running() && !proc::alive(connection) && dap::wire().pending.len == 0);
    }

    let a = dap::ensure_source("/tmp/one.rs");
    let b = dap::ensure_source("/tmp/two.rs");
    dap::points.entries.push(dap::Breakpoint { source: a, line: 0, .. });
    dap::points.entries.push(dap::Breakpoint { source: b, line: 1, .. });
    dap::start_adapter(config, ".");
    adapter_stage(dap::Stage.Configuring);
    assert(dap::session().pending_configuration == 2);
    dap::remove_point(0);
    dap::set_breakpoints(a);
    dap::points.entries.push(dap::Breakpoint { source: a, line: 2, .. });
    dap::set_breakpoints(a);
    dap::set_exceptions(false);
    let deadline = rpc::now() + 3000;
    while dap::session().pending_configuration != 1 && rpc::now() < deadline {
        dap::poll();
        sleep_ms(1);
    }
    let ack = dap::points.entries[1];
    assert(dap::session().stage == dap::Stage.Configuring);
    assert(ack.id == 20 && ack.line == 4 && ack.verified && dap::field(dap::points.data, ack.message) == "Relocated");
    dap::set_exceptions(false);
    adapter_stage(dap::Stage.Paused);
    assert(dap::points.entries[0].id == 21 && dap::points.entries[0].verified);
    while event::pending(svc::messages) > 0 {
        var message: u8[>..] = [];
        let severity, ok = event::receive(svc::messages, message);
        assert(ok && severity != event::Severity.Error && message != "Relocated");
    }
    assert(dap::session().thread == 7 && dap::wire().pending.len == 2);
    dap::select_thread(7);
    assert(dap::wire().pending.len == 2);
    dap::step(dap_types::Command.Next);
    assert(dap::session().stage == dap::Stage.Resuming);
    let limit = rpc::now() + 3000;
    while dap::session().selected < 0 && rpc::now() < limit {
        dap::poll();
        sleep_ms(1);
    }
    assert(dap::stopped() && dap::session().thread == 9 && dap::session().selected == 0);
    assert(dap::session().stacks.len == 1 && dap::session().cached_frames.len == 1);
    let frame = svc_pool::view(dap::frame_pool, dap::session().frames)[0];
    assert(frame.id == 2 && dap::field(svc_pool::bytes(dap::session().frame_data), frame.name) == "current");

    dap::start_adapter(config, ".");
    let until = rpc::now() + 2000;
    while dap::adapters[1].state.stage == dap::Stage.Connecting && rpc::now() < until {
        dap::poll();
        sleep_ms(1);
    }
    assert(dap::active_adapter == 0 && dap::adapters[1].state.stage == dap::Stage.Initializing);
    dap::terminate();
    assert(dap::stopped() && dap::session().thread == 9 && dap::adapters[1].state.stage == dap::Stage.Offline);
    check_evaluation("counter", "in frame nine");
    dap::terminate();
    adapter_stage(dap::Stage.Offline);
    for child in proc::children { assert(child.pid == 0); }
    print("Debugger background launch, cancellation, breakpoint coalescing and stop races passed");
}

fn test_reverse_dap(arg: const u8[:]) {
    svc::set_enabled(false);
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.Connect }, arg, 0, 0, 0);
    let until = rpc::now() + 4000;
    while rpc::now() < until && dap::session().selected < 0 {
        let _ = svc::poll();
        svc::clear_result();
        sleep_ms(1);
    }
    assert(dap::stopped() && dap::active_adapter == 1 && dap::session().thread == 11);
    check_evaluation("counter", "42");
    svc::clear_result();
    svc::command(svc::Command.Debug { dap::Command.Terminate }, "", 0, 0, 0);
    while rpc::now() < until && dap::active_adapter == 1 {
        let _ = svc::poll();
        svc::clear_result();
        sleep_ms(1);
    }
    assert(dap::active_adapter == 0 && dap::session().stage == dap::Stage.Running);
    svc::stop();
    print("Reverse DAP child attach integration passed");
}

fn test_language_filters() {
    var builtin = lsp::ServerConfig {};
    lsp::configure(default_services, "hare-lsp", builtin);
    lsp::language_features(default_services, "hare", builtin);
    assert(starts_with(builtin.excluded, "code-action\x00completion"));
    var user = toml::Tree {};
    service_source(user, "[[language]]\nlanguage-servers = [{name='paired', only-features=['hover','completion'], except-features=['hover']}]\nname='foo'\n[language-server.paired]\ncommand='fixture'\n[language-server.paired.environment]\nEXAMPLE='two words'\nN='9'\n");
    var paired = lsp::ServerConfig {};
    lsp::configure(user, "paired", paired);
    lsp::language_features(user, "foo", paired);
    assert(paired.only == "hover\x00completion" && paired.excluded == "hover");
    assert(paired.environment == "EXAMPLE=two words\x00N=9\x00");
    var client = lsp::Client {};
    client.features = lsp::plan_features(paired);
    var required = lsp::ServerConfig {};
    var root_patterns = toml::Tree {};
    service_source(root_patterns, "[language-server.gopls]\nrequired-root-patterns=['go.mod','go.*']");
    lsp::configure(root_patterns, "gopls", required);
    assert(required.require_root && required.required_roots == "go.mod\x00go.*\0");
    assert(!lsp::has_feature(client.features, lsp::Feature.Hover) &&
           !lsp::has_feature(client.features, lsp::Feature.Diagnostics));
    assert(lsp::has_feature(client.features, lsp::Feature.Completion));
}

fn check_hover_pages() {
    let index, count = svc::hover_index();
    assert(index == 0 && count == 2);
    let first = svc::hover_server() == "first";
    assert(svc::hover_server() == "first" || svc::hover_server() == "second");
    assert(svc::result.popup == (if first { "First" } else { "Second" }));
    svc::clear_result();
    assert(svc::move_hover(-1));
    let next, total = svc::hover_index();
    assert(next == 1 && total == 2);
    assert(svc::hover_server() == (if first { "second" } else { "first" }));
    assert(svc::result.popup == (if first { "Second" } else { "First" }));
    svc::clear_result();
    assert(svc::move_hover(1));
    assert(svc::result.popup == (if first { "First" } else { "Second" }));
}

fn test_multiple_providers(directory: const u8[:]) {
    var file: u8[>..] = [];
    format(file, directory, "/main.test");
    svc::sync(file, "💡 pr\npr\n", "paired", directory);
    issue(svc::Command.Hover);
    check_hover_pages();
    assert(svc::diagnostic_records().entries.len == 1 && svc::diagnostic_at(6) == "Second");
    var names: u8[>..] = [];
    svc::prompt_names(keys::Completer.ConfiguredServers, names);
    assert(names == "first\xffsecond\xff");
    names.clear();
    svc::prompt_names(keys::Completer.ActiveServers, names);
    assert(names == "first\xffsecond\xff");
    issue(svc::Command.Goto { svc::Place.Definition });
    assert(svc::menu.items.len == 2);
    svc::clear_result();
    svc::accept(1);
    assert(svc::result.selections[0] == hx::range(10, 8));
    issue(svc::Command.References);
    assert(svc::result.selections[0] == hx::range(7, 5));
    issue(svc::Command.CodeAction);
    assert(svc::result.menu == "First\nSecond");
    svc::clear_result();
    svc::accept(1);
    var fixed: u8[>..] = [];
    take_staged(file, svc::snapshot_text(), fixed);
    assert(fixed == "💡 Second\npr\n");
    issue(svc::Command.Complete { .. }, "", 7);
    assert(svc::menu.items.len == 2);
    assert(svc::menu.items[0].provider != svc::menu.items[1].provider);
    // helix-term request.rs assigns -(priority as i8) to completion providers.
    assert(svc::result.menu == "prSecond\nprFirst");
    svc::clear_result();
    svc::accept(0);
    assert(svc::result.edits[0].start == 5 && svc::result.edits[0].end == 7 && svc::result.data == "prSecond");
    issue(svc::Command.Symbols { workspace: false, from: svc::SymbolSource.Server });
    assert(svc::result.menu == "function\tFirst\t\nfunction\tSecond\t");
    issue(svc::Command.Format);
    assert(svc::result.data == "Second");
    let keep = svc::connections[0].client.id;
    var reversed: u8[>..] = [];
    format(reversed, directory, "/other.test");
    svc::sync(reversed, "💡 pr\npr\n", "reversed", directory);
    issue(svc::Command.Hover);
    check_hover_pages();
    svc::sync(file, "💡 pr\npr\n", "paired", directory);
    issue(svc::Command.Hover);
    check_hover_pages();
    svc::clear_result();
    svc::command(svc::Command.RestartServers, "second", 0, 0, 0);
    assert(svc::connections[0].client.id == keep);
    let until = rpc::now() + 2000;
    while initializing() && rpc::now() < until { let _ = svc::poll(); sleep_ms(1); }
    issue(svc::Command.Hover);
    check_hover_pages();
    svc::clear_result();
    svc::command(svc::Command.StopServers, "second", 0, 0, 0);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "First");
    let index, count = svc::hover_index();
    assert(index == 0 && count == 1 && svc::hover_server() == "first");
    svc::sync(reversed, "💡 pr\npr\n", "reversed", directory);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "First");
    svc::sync(file, "💡 pr\npr\n", "paired", directory);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "First");
    // A name stopped before a new document is opened stays stopped.
    var fresh: u8[>..] = [];
    format(fresh, directory, "/third.test");
    svc::sync(fresh, "💡 pr\npr\n", "paired", directory);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "First");
    assert(svc::blocked("second"));
    svc::stop();
    assert(!svc::blocked("second"));
    print("Multiple language server integration passed");
}

fn test_nested_completions() {
    svc::clear_result();
    svc::update_buffer("/source", "f", "rust", "/", true);
    svc::insert_completion(1, hx::range(0, 1), "foo(${1:bar}, ${3:baz})$0", true, true, null);
    assert(svc::result.data == "foo(bar, baz)");
    svc::clear_result();
    svc::update_buffer("/source", "foo(bar, baz)", "rust", "/", false);
    svc::insert_completion(7, hx::range(4, 7), "print(${1:x})$0", true, true, null);
    assert(svc::result.selections[0] == hx::range(10, 11));
    svc::clear_result();
    svc::update_buffer("/source", "foo(print(x), baz)", "rust", "/", false);
    assert(svc::tabstop(true, 10) && svc::result.selections[0] == hx::point(12));
    svc::clear_result();
    assert(svc::tabstop(true, 12) && svc::result.selections[0] == hx::range(14, 17));
    svc::clear_result();
    assert(svc::before_insert([hx::range(14, 17)], 0, true));
    assert(svc::result.edits.len == 1 && svc::result.edits[0].start == 14 && svc::result.edits[0].end == 17);
    svc::clear_result();
    svc::update_buffer("/source", "foo(print(x), )", "rust", "/", false);
    assert(svc::tabstop(true, 14) && svc::result.selections[0] == hx::point(15));
    assert(!snippet::running(svc::active));
    svc::clear_result();
    svc::update_buffer("/source", "ab ab", "rust", "/", true);
    svc::selections([hx::point(2), hx::point(5)], 1, false, 1);
    svc::insert_completion(5, hx::range(3, 5), "${1:foo} $1 $0", true, true, null);
    assert(svc::result.primary == 2 && svc::result.selections.len == 4);
    svc::clear_result();
    svc::update_buffer("/source", "foo foo  foo foo ", "rust", "/", false);
    assert(svc::tabstop(true, 9) && svc::result.primary == 1 && svc::result.selections.len == 2);
    svc::clear_result();
    // Adjacent edits share an insertion boundary. The primary cursor
    // remains in the second snippet and its backward direction is retained.
    svc::update_buffer("/source", "abab\n", "rust", "/", true);
    svc::selections([hx::range(3, 2), hx::range(5, 4)], 1, false, 1);
    svc::insert_completion(4, hx::range(2, 4), "${1:foo} $1 $0", true, true, null);
    assert(svc::result.data == "foo foo foo foo " && svc::result.edits.len == 2);
    assert(svc::result.primary == 2 && svc::result.selections.len == 4);
    assert(svc::result.selections[0] == hx::range(3, 0) && svc::result.selections[2] == hx::range(11, 8));
    svc::clear_result();
    // Directed ranges survive an ordinary completion, including an
    // anchor before the replaced word. A point would lose that extent.
    svc::update_buffer("/source", "pr\npr\n", "rust", "/", true);
    svc::selections([hx::range(0, 3), hx::range(3, 6)], 1, false, 1);
    svc::insert_completion(5, hx::range(3, 5), "print", false, true, null);
    assert(svc::result.primary == 1 && svc::result.selections.len == 2);
    assert(svc::result.selections[0] == hx::range(0, 6) && svc::result.selections[1] == hx::range(6, 12));
    svc::clear_result();
    svc::update_buffer("/source", "ababa\n", "rust", "/", true);
    svc::selections([hx::point(3), hx::point(5)], 1, false, 1);
    svc::insert_completion(5, hx::range(2, 5), "foo", false, true, null);
    assert(svc::result.edits.len == 1 && svc::result.edits[0].start == 0 && svc::result.edits[0].end == 3);
    assert(svc::result.primary == 0 && svc::result.selections[0] == hx::point(3));
    svc::clear_result();
}

fn test_pylsp(file: const u8[:]) {
    var text: u8[>..] = [];
    assert(read_file(file, text));
    let offset = find(text, "identity(42)");
    assert(offset > 0);
    svc::sync(file, text, "python", path::parent(file));
    issue(svc::Command.Hover, "", offset + 2, 10000);
    assert(find(svc::result.popup, "Return argument unchanged") >= 0);
    issue(svc::Command.Goto { svc::Place.Definition }, "", offset + 2, 10000);
    assert(svc::result.selections.len == 1 && svc::result.selections[0] == hx::range(12, 4));
    issue(svc::Command.Symbols { workspace: false, from: svc::SymbolSource.Server }, "", 0, 10000);
    assert(find(svc::result.menu, "identity") >= 0);
    issue(svc::Command.Complete { .. }, "", offset + 4, 10000);
    assert(find(svc::result.menu, "identity") >= 0 && svc::menu.items[0].provider > 0);
    svc::stop();
    print("Python language server integration passed");
}

fn test_saved_documents() {
    svc::set_enabled(false);
    svc::sync("/first.name", "one\n", "text", "/");
    let v = svc::buffer.version;
    svc::sync_hidden("/second.name", "two\n", "text", "/");
    saved_hidden("/second.name", "two!\n", "text", "/");
    var text: u8[>..] = [];
    assert(svc::cached_text("/second.name", text) && text == "two!\n");
    svc::sync("/second.name", "two!\n", "text", "/");
    text.clear();
    assert(svc::cached_text("/first.name", text) && text == "one\n");
    svc::sync("/first.name", "one\n", "text", "/");
    assert(svc::buffer.version == v);
    svc::closed("/second.name");
    assert(!svc::cached_text("/second.name", text));
    for _ in 100 {
        svc::sync_hidden("/temp.name", "scratch\n", "text", "/");
        svc::closed("/temp.name");
    }
    assert(svc::documents.len == 2);
    // Keep an unrelated snapshot between two holes. A larger revision
    // must fit after repacking while the next over-budget edit must fail
    // without replacing either retained snapshot.
    let a = svc::new_document("/a", "/", "text", default_services, 4);
    let b = svc::new_document("/b", "/", "text", default_services, 5);
    let c = svc::new_document("/c", "/", "text", default_services, 6);
    assert(svc::store_snapshot(a, "aaa", 9));
    assert(svc::store_snapshot(b, "bbb", 9));
    assert(svc::store_snapshot(c, "ccc", 9));
    assert(svc::store_snapshot(a, "", 9));
    assert(svc::store_snapshot(c, "cccccc", 9));
    assert(!svc::store_snapshot(a, "a", 9));
    assert(svc::stored(svc::documents[b].text) == "bbb");
    assert(svc::stored(svc::documents[c].text) == "cccccc");
    svc::stop();
    assert_reusable(svc::document_text);
    assert(svc::documents.len == 0 && svc::foreground == -1);
    svc::set_enabled(true);
}

fn wait_cached_link(file: const u8[:], expected: hx::Range) {
    svc::clear_result();
    let index = svc::document_index(file);
    var ranges: hx::Range[>..] = [];
    let deadline = rpc::now() + 2000;
    while rpc::now() < deadline {
        let _ = svc::poll();
        svc::document_link_ranges(index, ranges);
        if ranges.len == 1 && ranges[0] == expected { return; }
        sleep_ms(1);
    }
    print("Document link timeout for ", file);
    assert(false);
}

fn test_open_documents(root: const u8[:]) {
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    var extra: u8[>..] = [];
    var other: u8[>..] = [];
    format(first, root, "/first.rs");
    format(second, root, "/second.rs");
    format(extra, root, "/extra.rs");
    format(other, root, "/other.py");
    svc::sync(first, "old\n", "rust", root);
    let server = svc::connections[0].client.id;
    svc::sync(second, "use a\n", "rust", root);
    let second_version = svc::buffer.version;
    issue(svc::Command.Hover);
    assert(svc::result.popup == "first.rs, second.rs");
    assert(svc::connections[0].client.id == server);
    wait_cached_link(first, hx::range(2, 3));
    wait_cached_link(second, hx::range(0, 1));
    svc::sync(first, "old\n", "rust", root);
    svc::sync(first, "💡 unsaved\n", "rust", root);
    // Before the new response, the old link follows its text through the edit.
    var ranges: hx::Range[>..] = [];
    svc::document_link_ranges(svc::foreground, ranges);
    assert(ranges.len == 1 && ranges[0] == hx::range(11, 12));
    // Focus changes flush a debounced edit without closing either document.
    svc::sync(second, "use a\n", "rust", root);
    assert(svc::buffer.version == second_version);
    issue(svc::Command.Rename, "other");
    var changed: u8[>..] = [];
    take_staged(first, "💡 unsaved\n", changed);
    assert(changed == "💡 other\n");
    svc::clear_result();
    svc::sync_hidden(first, "💡 other\n", "rust", root);
    saved_hidden(first, "💡 other\n", "rust", root);
    svc::sync_hidden(extra, "hidden\n", "rust", root);
    wait_cached_link(first, hx::range(5, 10));
    wait_cached_link(extra, hx::range(0, 1));
    issue(svc::Command.Hover);
    assert(svc::result.popup == "extra.rs, first.rs, second.rs");
    svc::sync(other, "x = 0\n", "python", root);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "other.py");
    svc::sync(first, "💡 other\n", "rust", root);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "extra.rs, first.rs, second.rs");
    assert(svc::diagnostic_at(6) == "current");
    assert(svc::connections[0].client.id == server);
    let previous = svc::document_index(extra);
    svc::closed(extra);
    svc::document_link_ranges(previous, ranges);
    assert(ranges.len == 0);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "first.rs, second.rs");
    svc::clear_result();
    svc::command(svc::Command.RestartServers, "", 0, 0, 0);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "first.rs, second.rs");
    svc::sync(other, "x = 0\n", "python", root);
    issue(svc::Command.Hover);
    assert(svc::result.popup == "other.py");
    svc::stop();
    print("Multiple open document integration passed");
}

fn wait_pull(first: const u8[:], second: const u8[:]) {
    svc::clear_result();
    let until = rpc::now() + 3000;
    while rpc::now() < until {
        let _ = svc::poll();
        var a = false;
        var b = false;
        for d in svc::diagnostic_records().entries {
            let path = diagnostic::field(svc::diagnostic_records(), d.path);
            let message = diagnostic::field(svc::diagnostic_records(), d.message);
            if ends_with(path, "first.rs") && message == first { a = true; }
            if ends_with(path, "second.rs") && message == second { b = true; }
        }
        if a && b { return; }
        sleep_ms(1);
    }
    print("timed out waiting for diagnostics ", first, " ", second, " ", svc::result.status);
    assert(false);
}

fn test_pull(root: const u8[:]) {
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    format(first, root, "/first.rs");
    format(second, root, "/second.rs");
    svc::sync(first, "one\n", "rust", root);
    svc::sync_hidden(second, "two\n", "rust", root);
    wait_pull("first", "second");
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == "Refreshing");
    wait_pull("first", "refreshed");
    svc::sync(first, "edited\n", "rust", root);
    svc::sync(second, "two\n", "rust", root);
    let until = rpc::now() + 2000;
    while rpc::now() < until && svc::result.status.len == 0 { let _ = svc::poll(); sleep_ms(1); }
    assert(svc::result.status == "Pull waiting");
    svc::sync_hidden(first, "new\n", "rust", root);
    wait_pull("hidden", "refreshed");
    wait_pull("hidden", "dependent");
    assert(svc::diagnostic_at(0) == "dependent");
    svc::sync(first, "new\n", "rust", root);
    assert(svc::diagnostic_at(0) == "hidden");
    svc::stop();
    print("Background pull diagnostics integration passed");
}

fn test_signature_labels() {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("{\"signatures\":[{\"label\":\"f(💡, name)\",\"documentation\":\"Call docs\",\"parameters\":[{\"label\":[2,4]},{\"label\":[6,10],\"documentation\":\"User\"}],\"activeParameter\":1}]}", parsed, decoded);
    assert(err.len == 0);
    var out: u8[>..] = [];
    lsp::signature_help(root, out);
    assert(out == "f(💡, name)\n\nCall docs");
    out.clear();
    lsp::signature_help(root, out, false);
    assert(out == "f(💡, name)");
    let sig .= rpc::first(json::member(root, "signatures"));
    let label .= json::member(rpc::first(json::member(sig, "parameters")), "label");
    assert(lsp::parameter_label("f(💡, name)", label) == "💡");
    assert(lsp::parameter_label("f(a💡)", label).len == 0);
}

fn test_terminal_disabled() {
    dap::terminal("", "");
    assert(!dap::terminal_available());
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse("{\"seq\":9,\"type\":\"request\",\"command\":\"runInTerminal\",\"arguments\":{\"cwd\":\"/\",\"args\":[\"test\"]}}", parsed, decoded);
    var t = rpc::Transport {};
    t.handle = 1;
    dap::run_terminal(t, root);
    assert(queued_contains(t, "\"success\":false") && queued_contains(t, "No external terminal defined"));
    assert(dap::terminals.len == 0);
}

fn test_language_options() {
    var wire = rpc::Transport {};
    wire.handle = 1;
    var client = lsp::Client {};
    svc::lsp_options(false, false, false, false, true, 3);
    assert(lsp::initialize(client, wire));
    assert(queued_contains(wire, "\"snippetSupport\":false"));
    assert(svc::preferences.progress && !svc::preferences.messages && !svc::preferences.declarations);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"position\":{\"line\":0,\"character\":1},\"label\":[{\"value\":\"a\"},{\"value\":\"💡b\"}],\"paddingLeft\":true,\"paddingRight\":true}]", nodes, decoded);
    assert(err.len == 0);
    svc::update_buffer("", "x́", "text", "/", true);
    lsp::remove_hints(svc::hints, 1);
    lsp::append_inlay_hints(svc::document(), root, 1, svc::hints, svc::preferences.inlay_limit);
    assert(svc::hints.labels == " a💡… " && svc::hints.items[0].pos == 0);
    lsp::remove_hints(svc::hints, 1);
    lsp::append_inlay_hints(svc::document(), root, 1, svc::hints, 2);
    assert(svc::hints.labels == " a… ");
    lsp::remove_hints(svc::hints, -1);
    svc::lsp_options();
}

// Only the text close to each edit reaches the word index. The counts have
// to stay those of the whole document.
fn test_word_context() {
    var random = rng { 4096 };
    var text: u8[>..] = [];
    for i in 9000 { format(text, ["alpha", "βήτα", "x", "this_is_a_name", "ábc", "👩‍💻"][rand_int(random, 6)], if i % 97 == 0 { "\n" } else { " " }); }
    for _ in 6000 { text.append("́a"); }
    hx::load_text(hx::live, text, unix::document_limit());
    svc::refresh_snapshot(hx::live_text(), [], 0, true);
    word_index::adjust(text, 1);
    for round in 200 {
        var t = hx::Transaction {};
        var from = 0;
        for _ in 1+round % 5 {
            let start = hx::floor_char(text, from+rand_int(random, 1+(text.len-from)/2));
            let end = hx::floor_char(text, min(text.len, start+rand_int(random, 40)));
            hx::change(t, start, end, ["", "gamma", " ", "b", "x y", "́"][rand_int(random, 6)]);
            from = min(text.len, end+rand_int(random, 12000));
            if end == text.len { break; }
        }
        if !hx::prepare(t, text.len) { continue; }
        svc::record_change(t);
        hx::apply_text(text, t);
        hx::apply_text(hx::live, t);
        svc::begin_transaction(false);
        if svc::exact_changes().len > 0 {
            var old: u8[>..] = [];
            var fresh: u8[>..] = [];
            var edits: diff::Change[>..] = [];
            svc::edit_context(old, fresh, edits);
            word_index::update(old, fresh, edits);
        }
        svc::refresh_snapshot(hx::live_text(), svc::exact_changes(), 0, true);
        if round % 10 == 9 {
            word_index::adjust(text, -1);
            assert(word_index::words.distinct == 0);
            word_index::adjust(text, 1);
        }
    }
    word_index::adjust(text, -1);
}

fn test_word_index() {
    let before = "alpha βήτα alpha\n99 xy this_is_a_name\nzzzzz\nábc";
    let after = "alpha\nalpha βήτα\n99\nzzzzz\nábc";
    word_index::adjust(before, 1);
    assert(word_index::count("alpha") == 2 && word_index::count("βήτα") == 1);
    assert(word_index::count("xy") == 0 && word_index::count("ábc") == 1);
    word_index::update(before, after);
    assert(word_index::count("alpha") == 2 && word_index::count("this_is_a_name") == 0);
    var out: u8[>..] = [];
    word_index::matches("al") { word => out.append(word); };
    assert(out == "alpha");
    word_index::adjust(after, -1);
    assert(word_index::words.distinct == 0);
    // Alternating holes require a repack when longer words replace them.
    var word: u8[>..] = [];
    for i in 40 {
        word.clear();
        format(word, "old", i + 100);
        word_index::adjust_word(word, 1, 256);
    }
    for i in 20 {
        word.clear();
        format(word, "old", 2 * i + 100);
        word_index::adjust_word(word, -1, 256);
    }
    for i in 16 {
        word.clear();
        format(word, "other", i + 100);
        word_index::adjust_word(word, 1, 256);
    }
    assert(word_index::words.distinct == 36 && word_index::words.labels.len == 248);
    for i in 40 {
        word.clear();
        format(word, "old", i + 100);
        assert(word_index::count(word) == i % 2);
        word_index::adjust_word(word, -1, 256);
    }
    for i in 16 {
        word.clear();
        format(word, "other", i + 100);
        assert(word_index::count(word) == 1);
        word_index::adjust_word(word, -1, 256);
    }
    assert(word_index::words.distinct == 0 && word_index::words.labels.len == 0);
}

fn test_scratch_words() {
    svc::set_enabled(false);
    svc::set_completion(true, false, 7, true);
    svc::sync("", "\n", "markdown", "/", "", -1, 21);
    let first = svc::active_scratch;
    assert(first >= 0 && svc::foreground == -1 && svc::word_threshold() == 4);
    assert(svc::documents[first].uri.b == 0 && !svc::documents[first].servers);
    svc::sync("", "sharedFirst\n", "markdown", "/", "", -1, 21);
    svc::sync("", "shar", "text", "/", "", -1, 22);
    let second = svc::active_scratch;
    assert(first != second && svc::word_threshold() == 7);
    svc::complete(null, 4);
    assert(svc::result.menu.len == 0 && word_index::count("sharedFirst") == 0);
    // Saving a scratch under a real name retains the delayed change
    // and all previous word counts, even when it is hidden.
    svc::sync_hidden("/saved.name", "sharedFirst\n", "text", "/", "", false, false, 21);
    assert(svc::scratch_index(21) == -1 && svc::document_index("/saved.name") == first);
    assert(word_index::count("sharedFirst") == 0);
    svc::expire_words(word_delay::waiting.deadline);
    assert(word_index::count("sharedFirst") == 1);
    svc::complete(null, 4);
    assert(svc::result.menu == "sharedFirst\tword");
    svc::clear_result();
    svc::closed("/saved.name");
    assert(word_index::count("sharedFirst") == 0);

    svc::sync_hidden("", "sharedNext\n", "text", "/", "", false, false, 23);
    svc::complete(null, 4);
    assert(svc::result.menu == "sharedNext\tword");
    svc::clear_result();
    svc::sync("", "sharedNext\n", "text", "/", "", -1, 23);
    svc::sync("", "sharedLast\n", "text", "/", "", -1, 23);
    assert(word_index::count("sharedNext") == 1 && word_index::count("sharedLast") == 0);
    svc::prune_scratches() { id => id == 22 };
    assert(svc::scratch_owner() == -1 && word_delay::waiting.deadline < 0);
    assert(word_index::count("sharedNext") == 0 && word_index::count("sharedLast") == 0);
    svc::sync("", "shar", "text", "/", "", -1, 22);
    assert(svc::active_scratch == second && word_index::count("shar") == 1);
    svc::sync("/new.name", "shar\n", "text", "/", "", -1, 22);
    assert(svc::active_scratch == -1 && svc::foreground == second);
    svc::stop();
    svc::set_enabled(true);
    svc::set_completion(true);
    assert(word_index::words.distinct == 0);
}

fn test_document_words() {
    svc::set_enabled(false);
    svc::set_completion(true, true, 7);
    svc::sync("/first.name", "shar", "markdown", "/");
    svc::sync_hidden("/other.name", "sharedword\nsharedword\n", "text", "/");
    assert(svc::word_threshold() == 4);
    // completion/word.rs counts the letters after the cursor too.
    assert(!svc::long_word("sha", 3, 4) && svc::long_word("a shar", 5, 4));
    assert(!svc::long_word("a s.har", 3, 4) && !svc::long_word("a. ", 0, 1));
    assert(!svc::typed_letters("a.b", 3, 2) && svc::typed_letters("b", 1, 2));
    svc::complete(null, 4, true);
    assert(svc::result.menu == "sharedword\tword" && word_index::count("sharedword") == 2);
    svc::clear_result();
    svc::sync_hidden("/other.name", "sharedword\nchanged\n", "text", "/");
    assert(word_index::count("sharedword") == 1 && word_index::count("changed") == 1);
    svc::sync("/other.name", "sharedword\nchanged\n", "text", "/");
    svc::sync("/other.name", "sharedsecond\nchanged\n", "text", "/");
    assert(word_index::count("sharedword") == 0 && word_index::count("sharedsecond") == 1);
    svc::sync("/first.name", "shar", "markdown", "/");
    svc::complete(null, 4);
    assert(svc::result.menu == "sharedsecond\tword");
    svc::clear_result();
    svc::closed("/other.name");
    svc::complete(null, 4, true);
    assert(svc::result.menu.len == 0 && word_index::count("sharedsecond") == 0);
    svc::stop();
    svc::set_enabled(true);
    assert(word_index::words.distinct == 0);
    var config = toml::Tree {};
    service_source(config, "[[language]]\nname='custom'\npath-completion=false\n[language.word-completion]\nenable=true\ntrigger-length=6\n");
    let w, p, k = svc::completion_options(config, "custom");
    assert(w == 1 && p == 0 && k == 6);
    var word_settings = toml::Tree {};
    service_source(word_settings, "[[language]]\nname='custom'\npath-completion=true\nword-completion={enable=false,trigger-length=3}");
    let a, b, c = svc::completion_options(word_settings, "custom");
    assert(a == 0 && b == 1 && c == 3);
}

fn test_spawned_adapter(root: const u8[:], program: const u8[:]) {
    svc::set_enabled(false);
    var file: u8[>..] = [];
    format(file, root, "/first.rs");
    svc::sync(file, "prefix\npr\n", "test", root);
    var config = dap::Config {};
    config.name.append("spawned");
    config.program.append(program);
    config.arguments.append("slow");
    config.tcp = true;
    config.port_arg.append("--listen 127.0.0.1:{}  --twice={}:{}  ");
    config.params.append("{}");
    assert(dap::connect(config, root));
    assert(dap::session().stage == dap::Stage.Connecting);
    // Launching a TCP subprocess must not block local editor commands.
    issue(svc::Command.Complete { .. }, "", 9);
    assert(svc::result.menu == "prefix\tword" && dap::session().stage == dap::Stage.Connecting);
    svc::clear_result();
    wait_service("response");
    assert(dap::stopped() && dap::session().selected == 0);
    assert(svc::result.selections[0] == hx::range(0, 1));
    svc::clear_result();
    dap::terminate();
    let until = rpc::now() + 2000;
    while dap::running() && rpc::now() < until {
        let _ = svc::poll();
        svc::clear_result();
        sleep_ms(1);
    }
    assert(!dap::running());
    config.arguments.clear();
    config.arguments.append("exit");
    assert(dap::connect(config, root));
    let deadline = rpc::now() + 2000;
    var exited = false;
    while dap::running() && rpc::now() < deadline {
        let _ = svc::poll();
        if svc::result.error {
            assert(svc::result.status == "Failed to start debug adapter: Debug adapter exited before accepting a connection: exit status: 9");
            exited = true;
        }
        svc::clear_result();
        sleep_ms(1);
    }
    assert(!dap::running() && dap::session().launcher == 0 && exited);
    config.arguments.clear();
    config.arguments.append("slow");
    assert(dap::connect(config, root));
    let launcher = dap::session().launcher;
    assert(launcher > 0 && proc::alive(launcher));
    dap::terminate();
    assert(!dap::running() && !proc::alive(launcher));
    svc::stop();
    print("Spawned TCP debugger integration passed");
}

fn valid_change(change: const u8[:], expected: bool) {
    var p: u8[>..] = [];
    format(p, "{\"documentChanges\":[", change, "]}");
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(p, parsed, decoded);
    assert(err.len == 0);
    assert(lsp::workspace_edit(root) == expected);
}

fn test_change_records() {
    let span = "\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}";
    var edit: u8[>..] = [];
    for version in ["null", "4", "4294967296", "\"4\""] {
        edit.clear();
        format(edit, "{\"textDocument\":{\"uri\":\"file:///a\",\"version\":", version, "},\"edits\":[{", span,
               ",\"newText\":\"b\",\"annotationId\":\"x\"}]}");
        valid_change(edit, version == "null" || version == "4");
    }
    valid_change("{\"textDocument\":{\"uri\":\"file:///a\"},\"edits\":[{\"newText\":\"b\"}]}", false);
    for kind in ["create", "delete", "rename", "copy"] {
        edit.clear();
        format(edit, "{\"kind\":\"", kind, "\",\"uri\":\"file:///a\",\"oldUri\":\"file:///a\",\"newUri\":\"file:///b\"}");
        valid_change(edit, kind != "copy");
    }
    valid_change("{\"kind\":\"rename\",\"oldUri\":\"file:///a\"}", false);
    valid_change("{\"kind\":\"create\",\"uri\":\"file:///a\",\"options\":{\"overwrite\":1}}", false);
    valid_change("{\"kind\":\"delete\",\"uri\":\"file:///a\",\"options\":{\"recursive\":true}}", true);
}

// Apply the part of a staged workspace edit that belongs to one file.
fn staged_text(staged: const u8[:], file: const u8[:], out: u8[>..]&) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(staged, parsed, decoded);
    let documents .= json::member(root, "documentChanges");
    let ordered = rpc::array(documents);
    var change .= rpc::first(if ordered { documents } else { json::member(root, "changes") });
    while change {
        var name: u8[>..] = [];
        let target = if ordered { rpc::string(json::member(change, "textDocument"), "uri") } else { change.key };
        if lsp::decode_uri(target, name) && name == file {
            var edits: lsp::TextEdit[>..] = [];
            var updated: u8[>..] = [];
            assert(lsp::read_edits(if ordered { json::member(change, "edits") } else { change }, edits));
            assert(svc::apply_to_text(out, lsp::OffsetEncoding.Utf16, edits, updated));
            out.clear();
            out.append(updated);
        }
        change .= change.next;
    }
}

fn take_staged(file: const u8[:], text: const u8[:], out: u8[>..]&) {
    var staged: u8[>..] = [];
    let _ = svc::take_workspace_edit(staged);
    out.clear();
    out.append(text);
    staged_text(staged, file, out);
}

fn test_save_chain(root: const u8[:]) {
    assert(svc::allocate_connection() == 0);
    var file: u8[>..] = [];
    var helper: u8[>..] = [];
    format(file, root, "/save.rs");
    format(helper, root, "/helper.rs");
    svc::sync(file, "value\n", "rust", root);
    svc::sync_hidden(helper, "helper\n", "rust", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == "ready");
    svc::clear_result();
    let _ = svc::begin_save(true, true, 4, true);
    var edits = 0;
    while svc::save_step() {
        if !svc::has_workspace_edits() { continue; }
        let expected = ["fixed\n", "fixed2\n", "ordered\n", "ORDERED\n"];
        var updated: u8[>..] = [];
        updated.append(svc::snapshot_text());
        if svc::result.workspace.len > 0 {
            var staged: u8[>..] = [];
            let _ = svc::take_workspace_edit(staged);
            staged_text(staged, file, updated);
            if edits == 0 {
                var helped: u8[>..] = [];
                helped.append("helper\n");
                staged_text(staged, helper, helped);
                assert(helped == "fixedhelper\n");
            }
        } else {
            assert(svc::result.edits.len == 1);
            let edit = svc::result.edits[0];
            updated.clear();
            updated.append(svc::snapshot_text()[..edit.start]);
            updated.append(svc::result.data[edit.a..edit.b]);
            updated.append(svc::snapshot_text()[edit.end..]);
        }
        assert(updated == expected[edits]);
        svc::clear_result();
        svc::sync(file, updated, "rust", root);
        if edits == 0 { svc::sync_hidden(helper, "fixedhelper\n", "rust", root); }
        edits++;
    }
    assert(edits == 4 && svc::snapshot_text() == "ORDERED\n");
    svc::release_save();
    let _ = svc::begin_save(false, false, 4, true);
    assert(!svc::save_step());
    svc::release_save();
    saved();
    svc::stop();
    print("Pre-save language server integration passed");
}

fn wait_save_status(message: const u8[:]) {
    let deadline = rpc::now() + 2000;
    while rpc::now() < deadline {
        let _ = svc::poll();
        assert(!svc::has_workspace_edits());
        if svc::result.status == message { svc::clear_result(); return; }
        svc::clear_result();
        sleep_ms(1);
    }
    print("Timed out waiting for ", message);
    assert(false);
}

fn test_async_save(root: const u8[:]) {
    var file: u8[>..] = [];
    var helper: u8[>..] = [];
    format(file, root, "/main.rs");
    format(helper, root, "/helper.rs");
    svc::sync(file, "value\n", "rust", root);
    svc::sync_hidden(helper, "helper\n", "rust", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == "editing");
    svc::clear_result();
    assert(svc::save_available(true, false) && svc::save_available(false, true, file));
    assert(!svc::save_available(false, false) && !svc::save_available(true, true, "/missing"));
    let _ = svc::begin_save(true, true, 6, false);
    assert(svc::save_pending() && svc::save_step(false) && !svc::busy());
    // Switch before the first action reply. Both action resolution and
    // formatting must target the now-hidden buffer and its own indentation.
    svc::sync(helper, "helper\n", "rust", root);
    svc::indentation(2, true);
    var edits = 0;
    var accepted = false;
    var applied = false;
    var done = false;
    let deadline = rpc::now() + 3000;
    while rpc::now() < deadline {
        let _ = svc::poll();
        if svc::questions.len > 0 {
            assert(!accepted && svc::questions[0].count == 1);
            accepted = true;
            svc::answer_question(true);
        } else if svc::has_workspace_edits() {
            assert(svc::result.workspace_provider > 0);
            var updated: u8[>..] = [];
            take_staged(helper, "helper\n", updated);
            assert(updated == "updated\n");
            svc::edits_applied(true);
            svc::sync(helper, "updated\n", "rust", root);
        }
        if svc::result.status == "APPLIED" { applied = true; }
        svc::clear_result();
        done = !svc::save_step(false);
        if svc::has_workspace_edits() {
            let expected = ["fixed\n", "ordered\n", "ORDERED\n"];
            assert(svc::result.workspace_provider == 0 && svc::result.edits.len == 0 && edits < expected.len);
            if svc::result.workspace.len > 0 {
                var updated: u8[>..] = [];
                take_staged(file, if edits == 0 { "value\n" } else { expected[edits - 1] }, updated);
                assert(updated == expected[edits]);
            } else { assert(svc::result.file == file && svc::result.updated == expected[edits]); }
            svc::edits_applied(true);
            svc::clear_result();
            svc::sync_hidden(file, expected[edits], "rust", root);
            edits++;
        }
        if done && applied { break; }
        sleep_ms(1);
    }
    assert(accepted && applied && done && !svc::save_pending());
    svc::release_save();
    assert(edits == 3 && svc::snapshot_text() == "updated\n");
    saved_hidden(file, "ORDERED\n", "rust", root);
    wait_save_status("SAVEDMAIN");
    // A user formatting the active document must not cancel a save's
    // request of the same method to the same process on a different file.
    let _ = svc::begin_save(true, false, 6, false, file);
    assert(svc::save_step(false));
    wait_save_status("FORMATWAIT");
    issue(svc::Command.Format, "", 0);
    assert(svc::result.edits.len == 1);
    let manual = svc::result.edits[0];
    assert(svc::result.data[manual.a..manual.b] == "manual");
    svc::clear_result();
    svc::sync(helper, "manual\n", "rust", root);
    assert(svc::save_step(false) && !svc::busy());
    svc::sync_hidden(file, "changed\n", "rust", root);
    // The answer for the older text ends the wait without an edit.
    let limit = rpc::now() + 2000;
    while svc::save_step(false) {
        assert(rpc::now() < limit && !svc::has_workspace_edits());
        let _ = svc::poll();
        sleep_ms(1);
    }
    assert(!svc::busy());
    svc::release_save();
    // No delayed reply may surface in the editor. Drain the next save synchronously, as :write-quit does.
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == "editing");
    svc::clear_result();
    let _ = svc::begin_save(true, false, 6, false, file);
    assert(svc::save_step(false));
    var count = 0;
    while svc::save_step() {
        if !svc::has_workspace_edits() { continue; }
        assert(svc::result.file == file && svc::result.updated == "NEW\n" && svc::result.edits.len == 0);
        count++;
        svc::clear_result();
        svc::sync_hidden(file, "NEW\n", "rust", root);
    }
    assert(count == 1 && !svc::save_pending());
    svc::release_save();
    let saved = svc::writing(file, "NEW\n");
    let failed = svc::writing(helper, "manual\n");
    assert(saved > 0 && failed > 0 && saved != failed);
    svc::sync_hidden(file, "new unsaved\n", "rust", root);
    svc::wrote(failed, false);
    svc::wrote(saved, true);
    svc::wrote(saved, true);
    wait_save_status("SNAPSHOT");
    var large: u8[>..] = [];
    for _ in rpc::STREAM_THRESHOLD { large.push('x'); }
    let aborted = svc::writing(file, large);
    let revoked = svc::writing(file, large);
    assert(rpc::shared_texts.len == 1 && rpc::shared_texts[0].refs == 2);
    svc::wrote(aborted, false);
    assert(rpc::shared_texts[0].refs == 1);
    assert(svc::save_notices.len == 1);
    svc::closed(file, true);
    svc::wrote(revoked, true);
    assert(svc::save_notices.len == 0 && rpc::shared_texts.len == 0);
    svc::stop();
    print("Interleaved pre-save requests passed");
}

fn test_save_options() {
    var kinds: u8[>..] = [];
    svc::configured_save_actions(default_services, "go", kinds);
    assert(kinds == "source.organizeImports\xff");
    kinds.clear();
    var no_actions = toml::Tree {};
    service_source(no_actions, "[[language]]\nname='go'\ncode-actions-on-save=[]");
    svc::configured_save_actions(no_actions, "go", kinds);
    assert(kinds.len == 0);
    assert(svc::action_matches("source.fixAll.test", "source.fixAll"));
    assert(!svc::action_matches("source.fixAllExtra", "source.fixAll"));
    let _ = svc::begin_save(true, true, 4, true);
    assert(!svc::save_step());
    svc::release_save();
}

fn test_apply_results() {
    svc::clear_result();
    svc::update_buffer("/test", "abc", "rust", "/", true);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse("{\"id\":\"a/1\",\"edit\":{\"changes\":{\"file:///test\":[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":2}},\"newText\":\"X\"}]}},\"command\":{\"command\":\"after\",\"arguments\":[4]}}", nodes, strings);
    assert(err.len == 0);
    let slot = svc::allocate_connection();
    let c = svc::connections[slot];
    assert(c.wire.handle == 0);
    c.wire.handle = 100;
    c.client.id = 101;
    c.client.initialized = true;
    c.client.offers = lsp::offer_bit(lsp::Method.ExecuteCommand);
    for ok in [false, true] {
        let start = c.wire.packets.len;
        svc::language_request(c, json::member(root, "id"), "workspace/applyEdit", root);
        assert(svc::has_workspace_edits() && c.wire.packets.len == start);
        assert(svc::result.workspace_id == "\"a/1\"");
        if !ok { svc::edit_failed(3, "document has changed"); }
        svc::edits_applied(ok);
        let message = rpc::packet_data(rpc::packets(c.wire)[start]);
        assert(find(message, "\"id\":\"a/1\"") >= 0);
        assert(find(message, if ok { "{\"applied\":true}" } else {
            "{\"applied\":false,\"failureReason\":\"document has changed\",\"failedChange\":3}"
        }) >= 0);
        svc::clear_result();
        let before = c.wire.packets.len;
        svc::perform_action(c, root);
        assert(svc::has_workspace_edits() && c.wire.packets.len == before);
        svc::edits_applied(ok);
        svc::clear_result();
        svc::send_prepared_command();
        // The fork runs an action's command even if its edit failed.
        assert(queued_contains(c.wire, "workspace/executeCommand", before));
    }
    c.wire.handle = 0;
    c.client.id = 0;
    rpc::disconnect(c.wire);
}

fn test_language_previews() {
    svc::clear_result();
    svc::update_buffer("/test.rs", "pr", "rust", "/", true);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse("{\"items\":[{\"label\":\"print\",\"detail\":\"fn print()\",\"documentation\":{\"kind\":\"markdown\",\"value\":\"A **line**\"}}],\"signatures\":[{\"label\":\"x(💡)\",\"parameters\":[{\"label\":[2,4]}]},{\"label\":\"x(item, item)\",\"parameters\":[{\"label\":\"item\"},{\"label\":\"item\"}]}],\"activeSignature\":1,\"activeParameter\":1}", nodes, strings);
    assert(err.len == 0);
    svc::complete(root, 2);
    var out: u8[>..] = [];
    assert(!svc::completion_documentation(-1, out));
    assert(svc::completion_documentation(0, out));
    assert(out == "\x60\x60\x60rust\nfn print()\n\x60\x60\x60\nA **line**");
    svc::dismiss();
    svc::clear_result();
    out.clear();
    svc::receive_signature(root, out);
    assert(out == "x(item, item)");
    let a, b = svc::signature_parameter();
    let idx, n = svc::signature_index();
    assert(idx == 1 && n == 2 && a == 2 && b == 6);
    assert(svc::move_signature(1));
    assert(svc::result.popup == "x(💡)");
    let x, y = svc::signature_parameter();
    assert(x == -1 && y == -1);
    svc::clear_result();
    assert(svc::move_signature(-1));
    assert(svc::result.popup == out);
    svc::clear_result();
}

fn test_preview_replacement() {
    svc::clear_result();
    svc::update_buffer("/test.rs", "prEnd prEnd", "rust", "/", true);
    svc::selections([hx::point(2), hx::point(8)], 1, false, 1);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse("[{\"label\":\"print\",\"insertTextFormat\":2,\"textEdit\":{\"insert\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":8}},\"replace\":{\"start\":{\"line\":0,\"character\":6},\"end\":{\"line\":0,\"character\":11}},\"newText\":\"print(${1:input})$0\"}}]", nodes, strings);
    assert(err.len == 0);
    svc::complete(root, 8);
    var out: u8[>..] = [];
    var edits: svc::Edit[>..] = [];
    svc::completion_options(false, false);
    assert(svc::completion_preview(0, out, edits) < 0);
    assert(out.len == 0 && edits.len == 0);
    svc::completion_options(false, true);
    let a, b = svc::completion_preview(0, out);
    assert(a == 6 && b == 8 && out == "print(input)");
    out.clear();
    svc::completion_options(true, true);
    assert(svc::completion_preview(0, out, edits) == 1);
    assert(edits.len == 2 && edits[0].start == 0 && edits[0].end == 5 && edits[1].end == 11);
    assert(out == "print(input)print(input)" && edits[1].a == 12);
    out.clear();
    edits.clear();
    var selections: hx::Range[>..] = [];
    assert(svc::completion_preview(0, out, edits, selections) == 1);
    assert(selections.len == 2 && selections[0] == hx::range(6, 11) && selections[1] == hx::range(19, 24));
    svc::selections([hx::range(3, 2), hx::range(9, 8)], 1, false, 1);
    out.clear();
    edits.clear();
    selections.clear();
    assert(svc::completion_preview(0, out, edits, selections) == 1);
    assert(selections.len == 2 && selections[0] == hx::range(11, 6) && selections[1] == hx::range(24, 19));
    assert(svc::result.edits.len == 0 && !snippet::running(svc::active));
    svc::clear_result();
    svc::apply_completion(rpc::first(root), 8);
    assert(svc::result.edits.len == 2 && svc::result.data == out);
    for e, i in svc::result.edits {
        assert(e.start == edits[i].start && e.end == edits[i].end);
    }
    svc::completion_options(false, true);
    svc::clear_result();
    svc::dismiss();
}

fn test_parameter_prompts() {
    svc::clear_result();
    svc::update_buffer("/test.rs", "main", "rust", "/", true);
    dap::choose_template("{\"name\":\"target name\", \"completion\":[{\"name\":\"server\",\"default\":\"localhost:1234\"},{\"name\":\"program\",\"completion\":\"filename\"},\"pid\"]}");
    assert(svc::result.title == "server: " && svc::result.prompt.len == 0);
    svc::clear_result();
    dap::submit_parameter("");
    assert(svc::result.title == "program: " && dap::parameter_completer() == keys::Completer.Filename);
    svc::clear_result();
    dap::submit_parameter("bin/O'Reilly file");
    assert(svc::result.title == "pid: " && dap::parameter_completer() == keys::Completer.None);
    assert(dap::parameters.words == "'target name' 'localhost:1234' 'bin/O''Reilly file'");
    dap::cancel_parameters();
    svc::clear_result();
}

fn initializing() -> bool {
    for c in svc::connections {
        if c.client.focused && c.wire.handle > 0 && !c.wire.sealed && !c.client.initialized { return true; }
    }
    false
}

fn test_dialog_menu() {
    svc::clear_result();
    svc::workspace_commands("");
    assert(svc::result.empty_menu && svc::busy() && svc::result.table == pick::Table.WorkspaceCommands);
    svc::clear_result();
    assert(!svc::result.empty_menu && !svc::busy());
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("{\"id\":12,\"message\":\"Pick a target\",\"actions\":[{\"title\":\"first\"},{\"title\":\"second\",\"data\":42}]}", nodes, decoded);
    assert(err.len == 0);
    let c = svc::connections[0];
    let previous = c.client.id;
    c.client.id = 42;
    assert(svc::show_message(c, json::member(root, "id"), root));
    assert(svc::questions[0].provider == 42 && svc_pool::bytes(svc::questions[0].id) == "12");
    svc::questions[0].choice = 1;
    var message: u8[>..] = [];
    var options: u8[>..] = [];
    var answer: u8[>..] = [];
    svc::read_question(svc::questions[0], message, options, answer);
    assert(svc::questions[0].count == 2 && message == "Pick a target" && options == "first\nsecond");
    assert(answer == "{\"title\":\"second\",\"data\":42}");
    svc::answer_question(true);
    c.client.id = previous;
    assert(svc::questions.len == 0 && !svc::busy());
}

fn test_word_preview() {
    svc::clear_result();
    svc::update_buffer("", "alphtest\nalphabetical\n", "text", "/", true);
    svc::selections([hx::point(4)], 0, false, 1);
    svc::complete(null, 4);
    assert(svc::result.menu == "alphabetical\tword\nalphtest\tword");
    svc::clear_result();
    svc::update_buffer("", "Al\nalpha ALPHA Alpine álpha\n", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    svc::complete(null, 2);
    assert(svc::result.menu == "Alpine\tword");
    svc::clear_result();
    svc::update_buffer("", "xpr\npr\nprefix\n", "text", "/", true);
    svc::selections([hx::point(3), hx::point(6)], 1, false, 1);
    svc::complete(null, 6);
    assert(starts_with(svc::result.menu, "prefix\tword"));
    var edits: svc::Edit[>..] = [];
    var out: u8[>..] = [];
    assert(svc::completion_preview(0, out, edits) == 1);
    assert(edits.len == 2 && edits[0].start == 0 && edits[0].end == 3 && edits[1].start == 4 && edits[1].end == 6);
    assert(out == "prefixprefix");
    svc::clear_result();
    svc::accept(0);
    assert(svc::result.data == out && svc::result.primary == 1 && svc::result.selections.len == 2);
    assert(svc::result.selections[0] == hx::point(6) && svc::result.selections[1] == hx::point(13));
    svc::clear_result();
}

fn test_completion_styles() {
    svc::clear_result();
    svc::update_buffer("", "pr", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"label\":\"pr1\",\"kind\":16,\"documentation\":\"#a0ff0c\"},{\"label\":\"pr2\",\"deprecated\":true},{\"label\":\"pr3\",\"tags\":[7,1]},{\"label\":\"pr4\",\"kind\":16,\"documentation\":{\"kind\":\"markdown\",\"value\":\"#010203\"},\"deprecated\":true},{\"label\":\"pr5\",\"kind\":16,\"documentation\":\"#xyzzyz\"}]", nodes, decoded);
    assert(err.len == 0);
    svc::complete(root, 2);
    assert(svc::result.menu == "pr1\tcolor\npr2\npr3\npr4\tcolor\npr5\tcolor");
    assert(svc::completion_styles() == [0xa0ff0c, -2, -2, 0x1010203, -1]);
    svc::clear_result();
    assert(svc::completion_styles().len == 5);
    svc::dismiss();
    assert(svc::completion_styles().len == 0);
}

fn test_resolution_debounce() {
    svc::stop();
    svc::clear_result();
    svc::set_completion(false, false);
    svc::update_buffer("", "pr", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    while svc::connections.len < 2 { let _ = svc::allocate_connection(); }
    for i in 2 {
        let c = svc::connections[i];
        c.wire.handle = i + 1;
        c.client.id = i + 711;
        c.client.initialized = true;
        c.client.resolve_completion = true;
    }
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse("[[{\"label\":\"pr0\"}],[{\"label\":\"pr1\"}]]", nodes, decoded);
    assert(err.len == 0);
    svc::completions([svc::Response {711, rpc::nth(list, 0)}, svc::Response {712, rpc::nth(list, 1)}], 2, false);
    svc::clear_result();
    var docs: u8[>..] = [];
    assert(!svc::completion_documentation(0, docs));
    let first = svc::menu.resolve_due.deadline;
    assert(first > 0 && svc::menu.resolve_index == 0);
    // Redrawing an unchanged option does not postpone its request.
    assert(!svc::completion_documentation(0, docs) && svc::menu.resolve_due.deadline == first);
    assert(!svc::completion_documentation(1, docs) && svc::menu.resolve_index == 1);
    let at = svc::menu.resolve_due.deadline;
    svc::poll_resolution(at - 1);
    assert(svc::menu.items[0].pending == 0 && svc::menu.items[1].pending == 0);
    svc::poll_resolution(at);
    let request = svc::menu.items[1].pending;
    assert(request > 0 && svc::menu.items[0].pending == 0);
    assert(!svc::completion_documentation(0, docs) && svc::menu.resolve_index == 0);
    // Moving back before the next deadline keeps the earlier request.
    assert(!svc::completion_documentation(1, docs) && svc::menu.resolve_index == -1);
    svc::poll_resolution(at + 200);
    assert(svc::menu.items[1].pending == request);
    assert(!svc::completion_documentation(0, docs));
    svc::poll_resolution(svc::menu.resolve_due.deadline);
    assert(svc::menu.items[0].pending > 0 && svc::menu.items[1].pending == 0);
    assert(!svc::completion_documentation(1, docs));
    svc::dismiss();
    assert(svc::menu.resolve_due.deadline < 0);
    for c in svc::connections { c.wire.handle = 0; }
    svc::stop();
    svc::clear_result();
}

fn test_resolved_completion() {
    test_resolution_debounce();
    svc::clear_result();
    svc::update_buffer("", "pr", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    var peer = svc::Process {};
    let c = svc::Connection { peer.client, peer.wire, peer.files };
    c.client.id = 31;
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"label\":\"pr_longest\",\"kind\":4,\"preselect\":true},{\"label\":\"pr2\",\"kind\":16}]", nodes, decoded);
    assert(err.len == 0);
    svc::complete(root, 2, false, 31);
    assert(tui::completion_columns() == [10, 11]);
    svc::select_completion(0);
    svc::clear_result();
    var resolved: json::WireNode[>..] = [];
    var bytes: u8[>..] = [];
    let reply, problem = json::parse("{\"label\":\"pr1\",\"kind\":16,\"documentation\":\"Color #123abc\",\"tags\":[1]}", resolved, bytes);
    assert(problem.len == 0);
    svc::menu.items[0].pending = 9;
    var request = rpc::Request { id: 8, purpose: rpc::Purpose.Automatic, version: svc::menu.version, .. };
    svc::resolved_preview(c, request, reply);
    assert(svc::result.menu.len == 0 && !svc::menu.items[0].resolved);
    request.id = 9;
    svc::resolved_preview(c, request, reply);
    assert(svc::result.menu == "pr1\tcolor" && svc::result.completion_row == 0);
    assert(svc::completion_styles() == [0x1123abc, -1]);
    assert(tui::completion_columns() == [3, 7]);
    var preview: u8[>..] = [];
    let _ = svc::completion_preview(0, preview);
    assert(preview == "pr_longest");
    assert(find(svc::completion_payload(svc::menu.items[0]), "pr1") >= 0);
    preview.clear();
    svc::select_completion(0);
    let _ = svc::completion_preview(0, preview);
    assert(preview == "pr1");
    svc::clear_result();
    svc::filter_word(2);
    svc::render_completions(2, true);
    // The resolved response removed preselect. Tied scores now follow
    // the initial sort keys ("pr2", "pr_longest"), even after renaming.
    assert(svc::result.menu == "pr2\tcolor\npr1\tcolor" && svc::result.completion_row == -1);
    assert(svc::menu.items[1].resolved && svc::completion_styles()[1] == 0x1123abc);
    var docs: u8[>..] = [];
    assert(svc::completion_documentation(1, docs) && docs == "Color #123abc");
    svc::clear_result();
    svc::dismiss();
}

fn test_completion_rank() {
    svc::clear_result();
    svc::update_buffer("", "PR", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"label\":\"prefix\",\"sortText\":\"02\"},{\"label\":\"printer\",\"sortText\":\"01\"},{\"label\":\"hidden\",\"filterText\":\"pr\",\"preselect\":true},{\"label\":\"prompt\",\"filterText\":\"abc\"}]", nodes, decoded);
    assert(err.len == 0);
    svc::complete(root, 2);
    assert(svc::result.menu == "hidden\nprinter\nprefix");
    svc::clear_result();
    svc::dismiss();
}

// Menu::replace_option can shrink a column when the last widest
// label or swatch disappears. Cross-check each change with a full scan.
fn test_completion_width_counts() {
    var widths = svc::CompletionWidths {};
    var random = rng { 837001 };
    var items: svc::CachedCompletion[>..] = [];
    var bytes: u8[>..] = [];
    var nodes: json::WireNode[>..] = [];
    let root, err = json::parse("{\"label\":\"x\"}", nodes, bytes);
    assert(err.len == 0);
    var data: u8[>..] = [];
    let base = svc::cache_option(data, root, "x");
    for i in 1500 {
        var item = base;
        item.cells = rand_int(random, if i % 127 == 0 { 9000 } else { 96 });
        item.kind = rand_int(random, 26);
        item.style = if item.kind == 16 && i % 2 == 0 { 0xabcdef } else { -1 };
        if items.len < 37 { items.push(item); }
        else {
            let at = rand_int(random, items.len);
            svc::measure_option(widths, items[at], false);
            items[at] = item;
        }
        svc::measure_option(widths, item, true);
        var expected: i64[2] = [0;2];
        for &option in items {
            expected[0] = max(expected[0], min(option.cells, 120));
            let kind = if option.style >= 0 { 7 } else { lsp::completion_kind(option.kind).len };
            expected[1] = max(expected[1], kind);
        }
        assert(widths.columns == expected);
    }
    for &option in items { svc::measure_option(widths, option, false); }
    assert(widths == svc::CompletionWidths {});
}

fn test_completion_widths() {
    test_completion_width_counts();
    var last = svc::LabelWidth {};
    var data: u8[>..] = [];
    for label in ["x", "界新1", "界新1000", "é", "é", "éa1", "éa42", "👨‍👨‍👧‍👧_hi", "👨‍👨‍👧‍👧_x",
                  "\xd8\x80a", "\xd8\x80ab", "界\t界\n\ra", "界  abc", "👩‍🔬", "שלום", "🇯🇵abc", "🇯🇵ab8"] {
        let start = data.len;
        data.append(label);
        let width, plain = svc::option_width(data, svc::CompletionSpan { start, data.len }, last);
        svc::result.menu.clear();
        svc::append_label(label);
        assert(width == tui::text_width(svc::result.menu));
        assert(plain == (label == svc::result.menu));
    }

    svc::clear_result();
    svc::update_buffer("", "pr", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    svc::set_completion(true, false);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"label\":\"pr1\",\"kind\":16,\"documentation\":\"#112233\"}]", nodes, decoded);
    assert(err.len == 0);
    svc::cache_completions([svc::Response { 1, root }], 2);
    svc::word_list.ready = true;
    svc::word_list.partial = false;
    svc::word_list.options.clear();
    svc::word_list.options.append("pr候選列表\x00");
    svc::filter_word(2);
    svc::render_completions(2, false);
    assert(svc::menu.items.len == 2 && tui::completion_columns() == [10, 7]);
    svc::word_list.options.clear();
    svc::filter_word(2);
    svc::render_completions(2, false);
    assert(svc::menu.items.len == 1 && tui::completion_columns() == [3, 7]);
    svc::word_list.ready = false;
    svc::set_completion(false, false);
    svc::clear_result();
    svc::dismiss();
}

fn test_completion_pages() {
    svc::stop();
    svc::clear_result();
    svc::set_completion(false, false);
    svc::update_buffer("", "pr", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    var source: u8[>..] = [];
    source.append("[{\"label\":\"hidden界label\",\"kind\":25}");
    for i in 4096 {
        let id = 14095 - i;
        let key = if id == 12000 { "\"preselect\":true," } else { "" };
        format(source, ",{", key, "\"sortText\":\"", id, "\",\"filterText\":\"pr", id, "\",");
        if id == 14094 { source.append("\"label\":\"a\\tb\\nc\",\"tags\":[1],"); }
        else { format(source, "\"label\":\"pr", id, "\","); }
        format(source, "\"kind\":2,\"documentation\":\"help ", id, "\"}");
    }
    source.push(']');
    let root, err = json::parse(source, nodes, decoded);
    assert(err.len == 0);
    svc::complete(root, 2, false, 31);
    assert(svc::menu.paged && svc::menu_ready() && svc::busy() && svc::menu_count() == 4096);
    assert(svc::menu.items.len == 0 && svc::menu.styles.len == 0 && svc::result.menu.len == 0);
    assert(tui::completion_columns() == [13, 10]);
    svc::clear_result();
    assert(!svc::menu_ready() && !svc::busy() && svc::filter_active());
    var page: u8[>..] = [];
    var styles: i64[>..] = [];
    svc::completion_page(0, 2, page, styles);
    assert(page == "pr12000\tmethod\npr10000\tmethod" && styles == [-1, -1]);
    page.clear();
    styles.clear();
    svc::completion_page(4094, 4096, page, styles);
    assert(page == "abc\tmethod\npr14095\tmethod" && styles == [-2, -1]);
    var docs: u8[>..] = [];
    assert(svc::completion_documentation(2048, docs) && docs == "help 12048");
    // Filtering below the threshold publishes the whole list again.
    svc::update_buffer("", "pr14095", "text", "/", false);
    svc::filter_word(7);
    svc::render_completions(7, true);
    assert(!svc::menu.paged && svc::menu_count() == 1 && svc::result.menu == "pr14095\tmethod");
    svc::update_buffer("", "pr", "text", "/", false);
    svc::selections([hx::point(2)], 0, false, 1);
    svc::set_completion(true, false);
    svc::word_list.ready = true;
    svc::word_list.partial = false;
    svc::word_list.options.append("prlocal\x00");
    svc::filter_word(2);
    svc::render_completions(2, false);
    assert(svc::menu.paged && svc::menu_count() == 4097 && svc::menu.items.len == 1);
    page.clear();
    styles.clear();
    svc::completion_page(4095, 4097, page, styles);
    assert(page == "pr14095\tmethod\nprlocal\tword");
    svc::clear_result();
    svc::select_completion(4095);
    var peer = svc::Process {};
    let c = svc::Connection { peer.client, peer.wire, peer.files };
    c.client.id = 31;
    var resolved: json::WireNode[>..] = [];
    var bytes: u8[>..] = [];
    let reply, problem = json::parse("{\"label\":\"prfinal\",\"kind\":16,\"documentation\":\"Color #123abc\"}", resolved, bytes);
    assert(problem.len == 0);
    svc::set_pending(4095, 11);
    assert(svc::menu_item(4095).pending == 11 && svc::menu_item(0).pending == 0);
    let request = rpc::Request { id: 11, purpose: rpc::Purpose.Automatic, subject: 4095, version: svc::menu.version, .. };
    svc::resolved_preview(c, request, reply);
    assert(!svc::menu_ready() && svc::result.completion_row == -1);
    assert(svc::menu_item(4095).resolved && svc::menu_item(4095).pending == 0);
    page.clear();
    styles.clear();
    svc::completion_page(4095, 4097, page, styles);
    assert(page == "prfinal\tcolor\nprlocal\tword" && styles == [0x123abc, -1]);
    var preview: u8[>..] = [];
    let _ = svc::completion_preview(4095, preview);
    assert(preview == "pr14095");
    svc::select_completion(4095);
    preview.clear();
    let _ = svc::completion_preview(4095, preview);
    assert(preview == "prfinal");
    svc::accept(4096);
    assert(!svc::menu.paged && svc::menu_count() == 0 && svc::result.data == "prlocal");
    svc::set_completion(false, false);
    svc::stop();
    svc::clear_result();
}

fn test_large_completion_menu() {
    test_completion_widths();
    svc::clear_result();
    svc::update_buffer("", "pr", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    var source: u8[>..] = [];
    source.append("[{\"label\":\"hidden界label\",\"kind\":25},");
    for i in 2500 {
        if i > 0 { source.push(','); }
        format(source, "{\"label\":\"pr", 10000+i, "\",\"kind\":2,\"documentation\":\"help ", i, "\"}");
    }
    source.push(']');
    let root, err = json::parse(source, nodes, decoded);
    assert(err.len == 0);
    svc::complete(root, 2);
    assert(svc::menu.items.len == 2500 && svc::menu.data.len == 0);
    assert(svc::completion_styles().len == 2500);
    assert(tui::completion_columns() == [13, 10]);
    var docs: u8[>..] = [];
    assert(svc::completion_documentation(2499, docs) && docs == "help 2499");
    var preview: u8[>..] = [];
    let first, last = svc::completion_preview(2499, preview);
    assert(first == 0 && last == 2 && preview == "pr12499");
    let old = svc::menu.revision;
    svc::filter_word(2);
    svc::render_completions(2, true);
    assert(svc::menu.revision > old && tui::completion_columns() == [13, 10]);
    assert(svc::menu.items.len == 2500 && svc::menu.data.len == 0);
    // A long prefix narrows to a few options in a large response. Compare
    // retained indices with a fresh scan using the same incremental divisor.
    for prefix in ["pr119", "pr1194", "pr11941"] {
        svc::update_buffer("", prefix, "text", "/", false);
        svc::filter_word(prefix.len);
        svc::render_completions(prefix.len, true);
        let queue .= svc::completion_queues[0];
        assert(queue.sparse && queue.matched.len == svc::menu.items.len && queue.matched.len > 0);
        let hits = svc_pool::view(svc::completion_matches, queue.matched);
        for i in 1..hits.len { assert(hits[i] > hits[i - 1]); }
        var previous: u8[>..] = [];
        previous.append(svc::result.menu);
        queue.sparse = false;
        for &option in svc_pool::view(svc::completion_items, queue.items) { option.score = -2; }
        svc::filter_word(prefix.len);
        svc::render_completions(prefix.len, true);
        assert(previous == svc::result.menu && queue.sparse);
    }
    assert(svc::menu.items.len == 1 && starts_with(svc::result.menu, "pr11941"));
    svc::update_buffer("", "pr", "text", "/", false);
    svc::filter_word(2);
    svc::render_completions(2, false);
    assert(svc::menu.items.len == 2500 && !svc::completion_queues[0].sparse);
    svc::clear_completion_cache();
    assert_reusable(svc::completion_matches);
    svc::clear_result();
    svc::dismiss();
    assert(tui::completion_columns() == [0;2]);
}

fn test_path_prefix() {
    assert(completion::path_prefix("abc ./folder/file", 17) == "./folder/file");
    assert(completion::path_prefix("foo=/bar/é", 11) == "/bar/é");
    assert(completion::path_prefix("path:./a", 8) == "./a");
    assert(completion::path_prefix("../folder/", 10) == "../folder/");
    assert(completion::path_prefix("file:///tmp/%66", 15) == "file:///tmp/%66");
    let fallback = "name=${HOME:-tmp}/f";
    assert(completion::path_prefix(fallback, fallback.len) == fallback[5..]);
    assert(completion::path_prefix("plain", 5) == "");
}

// tests/path_completion.py creates more than eight packets of results.
// A partially received path snapshot must not change the live word page.
fn test_path_worker(directory: const u8[:]) {
    svc::set_completion(true, true, 7, true);
    let source = "./source/blu";
    let at = source.len;
    svc::update_buffer("", source, "text", directory, true);
    svc::selections([hx::point(at)], 0, false, 1);
    svc::focus(at, at, at);
    svc::complete(null, at);
    let child = path_work::worker.pid;
    assert(child > 0 && svc::awaiting_local_completion() && svc::listing.count == 0);
    svc::word_list.ready = true;
    svc::word_list.partial = false;
    for i in 4096 { format(svc::word_list.options, "bluWord", 10000+i, "\x00"); }
    svc::filter_word(at);
    svc::render_completions(at, false);
    assert(svc::menu.paged && svc::menu_count() == 4096);
    svc::clear_result();
    let deadline = rpc::now()+10000;
    let original = svc::menu.revision;
    var partial = false;
    while path_work::active() && rpc::now() < deadline {
        assert(unix::hx_poll(path_work::worker.socket, -1, 1, 1000) >= 0);
        svc::poll_local_completions();
        if path_work::active() {
            if svc::listing.options.len > 0 { partial = true; }
            assert(svc::menu.revision == original && svc::listing.count == 0);
            let first = svc::menu_item(0);
            assert(first.row == 1 && svc::completion_payload(first) == "bluWord10000");
        }
    }
    assert(partial && unix::hx_wait(child, 0) == -10 && svc::listing.count == 4354);
    assert(svc::result.refresh_menu && svc::menu_count() == 4354+4096);
    var paths = 0;
    var words = 0;
    var links = 0;
    for i in svc::menu_count() {
        let item = svc::menu_item(i);
        let label = svc::completion_payload(item);
        if item.row == 1 { words++; assert(starts_with(label, "bluWord")); }
        else {
            assert(item.row == 2 && starts_with(label, "blue"));
            if svc::path_kind(item.col) == "link" { links++; assert(label == "blueLink"); }
            paths++;
        }
    }
    assert(paths == 4354 && words == 4096 && links == 1);

    // Cancel with data queued, replace the request and retire both workers
    // without showing the old rows. A failed worker cannot publish either.
    svc::clear_result();
    svc::set_completion(false, true, 7, true);
    svc::complete(null, at);
    let canceled = path_work::worker.pid;
    assert(canceled > 0 && unix::hx_poll(path_work::worker.socket, -1, 1, 5000) > 0);
    svc::poll_local_completions();
    assert(svc::listing.options.len > 0 && svc::listing.count == 0);
    svc::cancel_completion();
    assert(!path_work::active() && !svc::menu_ready());
    svc::complete(null, at);
    let failed = path_work::worker.pid;
    assert(failed > 0 && unix::hx_stop(failed, 1) == 0);
    while path_work::active() && rpc::now() < deadline { svc::poll_local_completions(); sleep_ms(1); }
    assert(!path_work::active() && svc::listing.count == 0 && !svc::menu_ready());
    // A held language server and the directory run concurrently. Once
    // the path response arrives, its grace period starts exactly once.
    let index = svc::allocate_connection();
    let c = svc::connections[index];
    c.wire.handle = 1;
    c.client.id = 31;
    c.client.initialized = true;
    let group = 22;
    let meta = rpc::Request { version: svc::buffer.version, cursor: at, generation: group, .. };
    let request = rpc::request(c.wire, lsp::Method.Completion, "{}", meta);
    assert(request > 0);
    svc::start_completion_group(group, at, rpc::Purpose.Command, false, true);
    assert(path_work::active() && svc::holding_paths() && svc::completion_window.local_due == -1);
    while path_work::active() && rpc::now() < deadline {
        assert(unix::hx_poll(path_work::worker.socket, -1, 1, 1000) >= 0);
        svc::resume_group();
    }
    assert(svc::holding_paths() && svc::listing.count == 4354 && !svc::menu_ready());
    assert(svc::completion_window.local_due > 0);
    svc::completion_window.local_due = 0;
    svc::resume_group();
    assert(svc::completion_window.published && svc::menu_count() == 4354 && !path_work::active());
    svc::clear_result();
    svc::clear_groups();
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    lsp::reset(c.client);
    svc::complete(null, at);
    let last = path_work::worker.pid;
    assert(last > 0);
    svc::stop();
    assert(!path_work::active() && path_work::worker.exited.len == 0);
    for pid in [canceled, failed, last] { assert(unix::hx_wait(pid, 0) == -10); }
}

// Check the cached path rows against a full fuzzy scan. Re-merging
// providers changes the divisor without changing the query. Backspace
// must restore the prior rows in directory order, including their widths.
fn test_path_scores() {
    svc::clear_result();
    svc::clear_completion_cache();
    svc::set_completion(false, true);
    svc::update_buffer("", "./", "text", "/tmp", true);
    svc::cache_paths(0, false, false);
    var file: u8[>..] = [];
    assert(svc::path_at_cursor(2, svc::listing.source, file) == 2);
    for i in 4321 {
        file.clear();
        let stem = if i % 53 == 0 { "Blueberry" }
                   else if i % 71 == 0 { "bLüé" }
                   else if i % 19 == 0 { "b-x-l-x-u" }
                   else { "backup" };
        format(file, stem, "-", 10000+i);
        svc::add_path(file, if i % 7 == 0 { 0x4000 } else { 0x8000 });
    }
    for label in ["βlu", "Blüe", "b\tlu", "b\nlue", "蓝色", "b́lue", "B_lu", "B2"] {
        svc::add_path(label, 0x8000);
    }
    svc::listing.count = svc::listing.options.len;
    var expected: svc::Ranked[>..] = [];
    var matcher = fuzzy::Matcher {};
    var text: u8[>..] = [];
    var display: u8[>..] = [];
    for query in ["", "b", "bl", "blu", "blue", "blue", "blu", "bl", "b", "b2",
                  "b", "b_", "b_l", "B", "Bl", "Blü", "β", "βl", "蓝", "blue", "q", "q", "b"] {
        let incremental = query.len > svc::filter.text.len && starts_with(query, svc::filter.text);
        text.clear();
        format(text, "./", query);
        svc::update_buffer("", text, "text", "/tmp", false);
        svc::filter_word(text.len);
        svc::render_completions(text.len, incremental);
        completion::prepare_filter(matcher, query);
        let divisor = if incremental { 2 } else { 3 };
        let cutoff = (7 + matcher.needle.len * 14) / 3;
        var widths: i64[2] = [0;2];
        var offset = 0;
        expected.clear();
        for option, i in svc::listing.options {
            let label = svc::listing.names[offset..option.end];
            offset = option.end;
            display.clear();
            svc::write_label(display, label);
            widths[0] = max(widths[0], tui::text_width(display, 0, 4, 120));
            widths[1] = max(widths[1], svc::path_kind(option.mode).len);
            let raw = fuzzy::score(matcher, label);
            if raw < 0 { continue; }
            let score = raw / divisor;
            expected.push(svc::Ranked { score, score <= cutoff, false, 1, i as u32, .. });
        }
        sort(expected) { a, b => svc::better_completion(a, b) };
        assert(svc::menu_count() == expected.len && svc::local_columns == widths);
        for entry, i in expected {
            let item = svc::menu_item(i);
            assert(item.row == 2 && item.start == 2 && item.end == text.len);
            assert(item.b == svc::listing.options[entry.order].end);
        }
    }
    assert(svc::path_hits.len > 0 && svc::path_filters.len > 0);
    svc::cache_paths(0, false, false);
    assert(svc::path_hits.len == 0 && svc::path_filters.len == 0);
    svc::set_completion(false, false);
    svc::dismiss();
    svc::clear_result();
}

fn test_path_edits() {
    svc::clear_result();
    svc::update_buffer("/work/main.rs", "plain\nother/ba\n./fo\n", "rust", "/", true);
    svc::selections([hx::point(5), hx::point(14), hx::point(19)], 2, false, 1);
    var ranges: hx::Range[>..] = [];
    svc::path_ranges(19, hx::range(17, 19), ranges);
    assert(ranges.len == 1 && ranges[0] == hx::range(17, 19));

    svc::update_buffer("/work/main.rs", "./f\n./fo\n", "rust", "/", true);
    svc::selections([hx::point(3), hx::point(8)], 1, false, 1);
    let item = svc::Item { kind: svc::ItemKind.Completion, start: 6, end: 8, row: 2, col: 0x81a0, index: 8, .. };
    svc::begin_menu(pick::Table.Menu, svc::buffer.version, true);
    svc::add_item("foo", item, "foo");
    svc::listing.directory.clear();
    svc::listing.directory.append("/work");
    var info: u8[>..] = [];
    assert(svc::completion_documentation(0, info));
    assert(info == "type: \x60file\x60\npermissions: \x60[rw-r-----]\x60\nfull path: \x60/work/foo\x60");
    var out: u8[>..] = [];
    var edits: svc::Edit[>..] = [];
    assert(svc::completion_preview(0, out, edits) == 1);
    assert(edits.len == 2 && edits[0].start == 2 && edits[0].end == 3 && edits[1].start == 6 && edits[1].end == 8);
    svc::clear_result();
    svc::accept(0);
    assert(svc::result.data == out && out == "foofoo" && svc::result.primary == 1);
    svc::clear_result();

    svc::update_buffer("/work/main.rs", "./foo", "rust", "/", true);
    svc::selections([hx::point(3), hx::point(5)], 0, false, 1);
    ranges.clear();
    svc::path_ranges(3, hx::range(2, 3), ranges);
    assert(ranges.len == 1 && ranges[0] == hx::range(2, 3));
    let source = "file:///work%2f%66o";
    svc::update_buffer("/work/main.rs", source, "rust", "/", true);
    var parent: u8[>..] = [];
    var name: u8[>..] = [];
    assert(svc::path_at_cursor(source.len, parent, name) == source.len - 4);
    assert(parent == "/work" && name == "fo");
    var expanded: u8[>..] = [];
    svc::expand_path_variables("${GOOSE_HELIX_ABSENT_VAR:-/docs}/file", expanded);
    assert(expanded == "/docs/file");
}

fn test_completion_shifts() {
    svc::clear_result();
    svc::clear_completion_cache();
    let before = "💡 pr 💡 pr\r\npr tail\n";
    let after = "💡 pri 💡 pri\r\npri tail\n";
    svc::update_buffer("", before, "text", "/", true);
    svc::selections([hx::point(7), hx::point(15), hx::point(19)], 1, false, 1);
    let modes = [lsp::OffsetEncoding.Utf8, lsp::OffsetEncoding.Utf16, lsp::OffsetEncoding.Utf32];
    let first = [7, 5, 4];
    let second = [15, 11, 9];
    for mode, i in modes {
        svc::completion_queues.push(svc::CompletionQueue { provider: i + 1, encoding: mode, .. });
        assert(svc::cursor_shifts(svc::completion_queues[i], 15, true));
    }
    fn verify(advanced: bool) {
        let n = if advanced { 1 } else { 0 };
        for queue, i in svc::completion_queues {
            let shifts = svc_pool::view(svc::completion_shifts, queue.shifts);
            assert(shifts[0] == lsp::CompletionShift { 0, first[i], first[i] + n });
            assert(shifts[1] == lsp::CompletionShift { 0, second[i], second[i] + 2 * n });
            assert(shifts[2].original == 2 && shifts[2].current == 2 + n);
        }
    }
    verify(false);
    svc::filter.version = svc::buffer.version;
    svc::menu.version = svc::buffer.version;
    svc::filter.text.append("pr");
    svc::update_buffer("", after, "text", "/", false);
    svc::selections([hx::point(8), hx::point(17), hx::point(after.len)], 1, false, 1);
    // Failing at the last cursor must leave earlier positions intact.
    assert(!svc::cursor_shifts(svc::completion_queues[0], 17, false));
    assert(!svc::change_filter(17, true));
    verify(false);
    svc::selections([hx::point(8), hx::point(17), hx::point(22)], 1, false, 1);
    assert(!svc::cursor_shifts(svc::completion_queues[0], 4, true));
    assert(!svc::cursor_shifts(svc::completion_queues[0], 10, true));
    // The last provider may have an independent, more recent snapshot.
    let slot = svc::completion_queues[2].shifts.at + 2;
    svc::completion_shifts.items[slot].line = 2;
    assert(!svc::change_filter(17, true));
    verify(false);
    svc::completion_shifts.items[slot].line = 1;
    assert(svc::change_filter(17, true));
    verify(true);
    svc::clear_completion_cache();
    assert_reusable(svc::completion_shifts);

    // Check before/after affinity against a linear scan. Equal original
    // positions occur when multiple cursors start at a clamped boundary.
    var offsets: lsp::CompletionShift[>..] = [];
    for i in 512 {
        offsets.push(lsp::CompletionShift { i / 32, (i % 32) / 2 * 4, (i % 32) / 3 * 5 });
    }
    for i in 512 {
        let pos = lsp::Position { (i * 13) % 18, (i * 47) % 70 };
        for affinity in [true, false] {
            var expected = pos.character;
            for shift in offsets {
                if shift.line != pos.line { continue; }
                if pos.character < shift.original || (!affinity && pos.character == shift.original) {
                    expected = min(expected, shift.current);
                    break;
                }
                expected = pos.character + shift.current - shift.original;
            }
            assert(lsp::completion_position(pos, offsets, affinity) == lsp::Position { pos.line, expected });
        }
    }
}

fn test_refilter_completion() {
    svc::clear_result();
    svc::update_buffer("", "pr", "text", "/", true);
    svc::selections([hx::point(2)], 0, false, 1);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("{\"items\":[{\"label\":\"print\",\"textEdit\":{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":2}},\"newText\":\"print()\"}},{\"label\":\"property\"}],\"isIncomplete\":true}", nodes, decoded);
    assert(err.len == 0);
    svc::complete(root, 2, false, 1234);
    assert(svc::menu.items.len == 2 && svc::filter_active());
    svc::clear_result();
    svc::update_buffer("", "pri", "text", "/", false);
    svc::selections([hx::point(3)], 0, false, 1);
    assert(svc::refilter_completion(3));
    assert(svc::result.menu == "print" && svc::result.completion);
    var out: u8[>..] = [];
    let a, b = svc::completion_preview(0, out);
    assert(a == 0 && b == 3 && out == "print()");
    svc::clear_result();
    svc::update_buffer("", "pr", "text", "/", false);
    svc::selections([hx::point(2)], 0, false, 1);
    assert(svc::refilter_completion(2));
    assert(svc::menu.items.len == 2);
    svc::clear_result();
    var other_nodes: json::WireNode[>..] = [];
    var other_strings: u8[>..] = [];
    let replacement, bad = json::parse("[{\"label\":\"problem\"}]", other_nodes, other_strings);
    assert(bad.len == 0);
    svc::replace_incomplete(1234, 2, replacement);
    assert(svc::result.menu == "problem");
    svc::clear_result();
    svc::dismiss();
    svc::update_buffer("", "prr", "text", "/", false);
    assert(!svc::refilter_completion(3));
    svc::clear_completion_cache();
    let shifts = [lsp::CompletionShift { 0, 2, 4 }, lsp::CompletionShift { 0, 8, 12 }];
    assert(lsp::completion_position(lsp::Position { 0, 2 }, shifts, true).character == 4);
    assert(lsp::completion_position(lsp::Position { 0, 8 }, shifts, false).character == 10);
    assert(lsp::completion_position(lsp::Position { 0, 9 }, shifts, true).character == 13);
    assert(lsp::completion_position(lsp::Position { 1, 0 }, shifts, true).character == 0);
}

fn test_signed_threads() {
    svc::clear_result();
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::dispatch("{\"type\":\"event\",\"event\":\"stopped\",\"body\":{\"reason\":\"pause\"}}");
    assert(!dap::session().has_thread && dap::wire().pending.len == 0);
    dap::begin_stop(-1, true, "breakpoint");
    assert(dap::selected_thread(-1) && dap::wire().pending.len == 2);
    assert(queued_contains(dap::wire(), "\"threadId\":-1"));
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":1,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":11,\"name\":\"minus\",\"line\":1,\"column\":1}]}}");
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":2,\"success\":true,\"body\":{\"threads\":[[-1,\"minus\"],[7,\"other\"]]}}");
    assert(dap::thread_state(7) == "breakpoint" && dap::thread_state(-1) == "breakpoint");
    dap::select_thread(7);
    dap::select_thread(-1);
    assert(dap::session().frames.len == 1 && dap::wire().pending.len == 1);
    dap::select_thread(7);
    dap::dispatch("{\"type\":\"event\",\"event\":\"continued\",\"body\":{\"threadId\":-1,\"allThreadsContinued\":false}}");
    assert(dap::selected_thread(7) && dap::thread_state(-1) == "running");
    dap::select_thread(-1);
    assert(dap::session().frames.len == 0 && dap::wire().pending.len == 2);
    dap::wire().handle = 0;
    dap::reset();

    // A long shared reason must cost one copy, including when a second
    // adapter reports a stop for a thread with the same signed ID.
    var reason: u8[>..] = [];
    reason.resize(32768, 'a');
    reason.append("🦀");
    dap::begin_stop(-1, true, reason);
    let at = dap::session().stop_reason;
    for i in 16384 { dap::remember_thread(i-8192, at); }
    assert(dap::session().thread_states.len == 16384 && dap::reason_pool.items[at].refs == 16385);
    for i in 8192 { dap::remember_thread(i*2-8192, dap::RUNNING); }
    assert(dap::reason_pool.items[at].refs == 8193);
    assert(dap::thread_state(-1) == reason && dap::thread_state(0) == "running");
    let parent = dap::current_adapter;
    dap::bind_adapter(dap::reserve_adapter());
    assert(dap::thread_state(-1) == "unknown");
    dap::begin_stop(-1, false, "entry");
    assert(dap::thread_state(-1) == "entry");
    dap::reset();
    dap::bind_adapter(parent);
    assert(dap::thread_state(-1) == reason);
    dap::reset();
    assert(dap::thread_reasons.count == 0);
    assert_reusable(dap::thread_pool);
    assert_reusable(dap::reason_pool);
    assert_reusable(dap::reason_bytes);
    svc::clear_result();
}

fn test_thread_cache() {
    svc::clear_result();
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::begin_stop(5, true, "breakpoint");
    assert(dap::wire().pending.len == 2);
    dap::select_thread(5);
    assert(dap::wire().pending.len == 2);
    dap::select_thread(6);
    assert(dap::wire().pending.len == 3);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":1,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":50,\"name\":\"first\",\"line\":1,\"column\":1}]}}");
    assert(dap::session().frames.len == 0);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":3,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":60,\"name\":\"other\",\"line\":1,\"column\":1}]}}");
    assert(svc_pool::view(dap::frame_pool, dap::session().frames)[0].id == 60);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":2,\"success\":true,\"body\":{\"threads\":[{\"id\":5,\"name\":\"a\"},{\"id\":6,\"name\":\"b\"}]}}");
    assert(dap::thread_state(5) == "breakpoint" && dap::thread_state(6) == "breakpoint");
    dap::select_thread(5);
    assert(dap::wire().pending.len == 0 && svc_pool::view(dap::frame_pool, dap::session().frames)[0].id == 50);
    dap::dispatch("{\"type\":\"event\",\"event\":\"continued\",\"body\":{\"threadId\":6,\"allThreadsContinued\":false}}");
    assert(dap::stopped() && dap::thread_state(6) == "running");
    dap::select_thread(6);
    assert(dap::wire().pending.len == 1);
    dap::dispatch("{\"type\":\"event\",\"event\":\"thread\",\"body\":{\"threadId\":6,\"reason\":\"exited\"}}");
    assert(!dap::stopped() && dap::wire().pending.len == 0 && dap::session().stacks.len == 0);
    dap::request_threads(rpc::Purpose.Pause);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":5,\"success\":true,\"body\":{\"threads\":[{\"id\":10,\"name\":\"main\"}]}}");
    assert(dap::wire().pending.len == 1 && rpc::pending(dap::wire())[0].command == dap_types::Command.Pause);
    dap::wire().handle = 0;
    dap::session().stage = dap::Stage.Initializing;
    dap::terminate();
    assert(dap::session().thread_states.len == 0);
    svc::clear_result();
}

fn test_tag_queries() {
    // Candidate files and rope ranges use two independent regex builders.
    svc::syntax_smart_case = true;
    assert(svc::compile_tags("ALPHA"));
    assert(svc::tag_match("fn alpha() {}", 3, 8));
    assert(!svc::cached_file_matches("fn alpha() {}\n"));
    assert(svc::cached_file_matches("// ALPHA\nfn alpha() {}\n"));
    assert(svc::compile_tags("^alpha"));
    assert(!svc::tag_match("fn alpha() {}", 3, 8));
    assert(svc::tag_match("alpha() {}", 0, 5));
    assert(svc::compile_tags("alpha$"));
    assert(!svc::tag_match("fn alpha() {}", 3, 8));
    assert(svc::compile_tags("\\balpha\\b"));
    assert(svc::tag_match("fn alpha() {}", 3, 8));
    assert(!svc::tag_match("fn xalpha() {}", 4, 9));
    svc::syntax_smart_case = false;
    assert(svc::compile_tags("ALPHA") && !svc::tag_match("alpha", 0, 5));
    svc::syntax_smart_case = true;
    assert(!svc::compile_tags("foo("));

    svc::clear_tag_cache();
    let text = "fn alpha() {}\n";
    var meta = path::Metadata { exists: true, device: 1, inode: 2, size: text.len, mtime: 3, .. };
    let alpha = svc::Tag { kind: 4, start: 0, end: 13, name: 3, past: 8 };
    let indexed = [svc::IndexedTag { tag: alpha, row: 0, last_row: 0 }];
    svc::cache_tags("/example.rs", meta, text, indexed);
    assert(svc::cached_tag_file("/example.rs", meta) == 0);
    assert(svc::cached_tag_file("/other.rs", meta) == -1);
    meta.mtime++;
    assert(svc::cached_tag_file("/example.rs", meta) == -1);
    svc::clear_tag_cache();
}

fn test_tag_worker() {
    svc::stop_tags();
    svc::clear_result();
    var text: u8[>..] = [];
    text.append("{\"Alpha");
    for i in 70000 { text.push('x'); }
    text.append("\": 1,\n\"Beta\": 2}\n");
    let file = "/work/standalone.json";
    svc::update_buffer(file, text, "json", "/work", true);
    svc::scan.workspace.append(file);
    let deadline = rpc::now() + 10000;
    assert(svc::launch_tag_worker("alpha"));
    let pid = svc::tag_channel.pid;
    while !svc::poll_tag_worker() && rpc::now() < deadline { sleep_ms(1); }
    assert(svc::scan.rows.len == 1 && svc::tag_channel.partial.len == 0);
    let label = svc::scan.rows[0].name;
    assert(svc::scan.data[label.a..label.b] == text[2..70007]);
    svc::reset_tag_scan();
    // Discard the first query even if its packets overtake cancellation.
    assert(svc::launch_tag_worker("alpha"));
    assert(svc::launch_tag_worker("beta"));
    assert(svc::tag_channel.pid == pid);
    while !svc::poll_tag_worker() && rpc::now() < deadline { sleep_ms(1); }
    assert(svc::scan.rows.len == 1 && svc::scan.rows[0].row == 1);
    let beta = svc::scan.rows[0].name;
    assert(svc::scan.data[beta.a..beta.b] == "Beta");
    svc::stop_tags();
    svc::reap_tags(true);
    assert(svc::tag_search.retiring.len == 0 && unix::hx_wait(pid, 0) == -10);
    svc::clear_result();
}

fn receive_symbols(root: json::WireNode?, generation: i64) {
    let meta = rpc::Request { method: lsp::Method.WorkspaceSymbol, purpose: rpc::Purpose.Query, subject: generation, .. };
    svc::receive_rows(svc::connections[0], meta, root);
}

fn test_dynamic_symbols() {
    svc::clear_result();
    svc::set_enabled(false);
    svc::sync("/work/main.rs", "one\ntwo\n", "rust", "/work");
    svc::start_workspace_symbols();
    assert(svc::result.dynamic_symbols && svc::result.empty_menu && !svc::result.refresh_menu);
    let stale = svc::symbol_search.generation;
    svc::clear_result();
    svc::workspace_query("two");
    assert(svc::symbol_search.generation != stale && svc::symbol_search.due.deadline > 0);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse("[{\"name\":\"two\",\"kind\":12,\"location\":{\"uri\":\"file:///work/main.rs\",\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":3}}}},{\"name\":\"second\",\"kind\":16,\"location\":{\"uri\":\"file:///work/second.rs\",\"range\":{\"start\":{\"line\":2,\"character\":1},\"end\":{\"line\":4,\"character\":0}}}}]", nodes, decoded);
    assert(err.len == 0);
    receive_symbols(root, stale);
    assert(!svc::busy());
    receive_symbols(root, svc::symbol_search.generation);
    assert(svc::result.dynamic_symbols && svc::result.preview && svc::result.refresh_menu);
    svc::clear_result();
    var path: u8[>..] = [];
    let a, b = svc::picker_target(0, path);
    assert(a == 1 && b == 1 && path == "/work/main.rs");
    path.clear();
    let x, y = svc::picker_target(1, path);
    assert(x == 2 && y == 4 && path == "/work/second.rs");
    svc::accept(0);
    assert(svc::result.selections[0] == hx::range(7, 4));
    svc::clear_result();
    receive_symbols(root, svc::symbol_search.generation);
    assert(!svc::busy() && svc::menu.items.len == 0);
    svc::closed("/work/main.rs");
    svc::set_enabled(true);
}

// Compare many pairs in a single Wasm invocation. NUL separates records
// and SOH separates the two UTF-8 fields within each record.
fn hunk_cases(chars: bool) {
    var input: u8[>..] = [];
    read_stdin(input);
    var changes: vcs::Hunk[>..] = [];
    var edits: diff::Change[>..] = [];
    var out: u8[>..] = [];
    for pair in split(input, 0) {
        let before, after, ok = split_once(pair, 1);
        if !ok { continue; }
        out.clear();
        if chars {
            diff::compare_ropes(before, after, edits);
            for h in edits { format(out, h.start, ",", h.end, ",", h.a, ",", h.b, ";"); }
        } else {
            assert(vcs::diff_hunks(before, after, changes));
            for h in changes {
                format(out, h.before_start, ",", h.before_end, ",", h.after_start, ",", h.after_end, ";");
            }
        }
        print(out);
    }
}

fn publish_fixture(file: const u8[:], json_text: const u8[:], id: const u8[:] = "", version: i64 = diagnostic_batch::UNVERSIONED) {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let items, err = json::parse(json_text, nodes, decoded);
    assert(err.len == 0);
    let c = svc::connections[0];
    if c.client.id == 0 { c.client.id = 9000; }
    var path: u8[>..] = [];
    assert(lsp::decode_uri(file, path));
    let index = svc::document_index(path);
    if index >= 0 { svc::associate(index, c.client.id); }
    svc::receive_diagnostics(c, file, version, id, items);
}

fn test_diagnostic_picker_merge() {
    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    svc::sync("/work/test.rs", "one two\n", "rust", "/work");
    let file = "/work/test.rs";
    let other = "/work/code/new.rs";
    fn report(name: const u8[:], provider: i64, namespace_id: const u8[:], encoding: lsp::OffsetEncoding,
              fields: const u8[:][:]) {
        var packet: u8[>..] = [];
        packet.push('[');
        for props, i in fields {
            if i != 0 { packet.push(','); }
            format(packet, "{\"range\":{\"start\":{\"line\":1,\"character\":2},",
                   "\"end\":{\"line\":1,\"character\":3}},", props, "}");
        }
        // An invalid range still contributes to workspace counts.
        packet.append(",{\"severity\":2,\"message\":\"malformed\"}]");
        var nodes: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let items, err = json::parse(packet, nodes, decoded);
        assert(err.len == 0);
        var unchanged: u8[>..] = [];
        assert(svc::update_report(name, provider, namespace_id, encoding, items, "", unchanged));
    }
    let one = "\"severity\":1,\"message\":\"one\"";
    let two = "\"severity\":1,\"message\":\"two\"";
    let first = "\"severity\":1,\"message\":\"first\",\"source\":\"s\\r\\n\",\"code\":-1";
    let extra = "\"severity\":1,\"message\":\"extra\",\"code\":\"a\\tb\"";
    let hint = "\"severity\":4,\"message\":\"hint\"";
    let missing = "\"message\":\"detail\\n\\tsecond\\r\\nlast\"";
    report(file, 8, "", lsp::OffsetEncoding.Utf16, [hint, one, missing, two]);
    report(file, 3, "b", lsp::OffsetEncoding.Utf8, [extra]);
    report(other, 9, "", lsp::OffsetEncoding.Utf32, [hint, two]);
    report(file, 3, "a", lsp::OffsetEncoding.Utf8, [first]);
    assert(svc::workspace_diagnostics() == [5, 4, 0, 3]);
    // Equal locations use provider order, then identifier and wire order.
    svc::diagnostic_picker(false);
    assert(svc::result.menu == "ERROR\ts\x01\t-1\tfirst\nERROR\t\ta\x01b\textra\nERROR\t\t\tone\nERROR\t\t\ttwo\n\t\t\tdetail\rsecond last\nHINT\t\t\thint");
    assert(svc::menu.items.len == 6 && svc::menu.items[0].index == 8 && svc::menu.items[2].index == 16);
    svc::diagnostic_picker(true);
    assert(svc::menu.items.len == 8 && svc::menu.items[0].index == 32);
    assert(find(svc::result.menu, "ERROR\t\t\tc/new.rs\ttwo\nERROR\ts\x01\t-1\ttest.rs\tfirst") == 0);
    assert(find(svc::result.menu, "HINT\t\t\tc/new.rs\thint\n\t\t\ttest.rs\tdetail\rsecond last\nHINT\t\t\ttest.rs\thint") > 0);
    // Path components order code/new.rs before code.rs. A present
    // severity of zero sorts before errors and has a blank label.
    report("/work/code.rs", 7, "", lsp::OffsetEncoding.Utf8, [one]);
    svc::diagnostic_picker(true);
    assert(find(svc::result.menu, "ERROR\t\t\tc/new.rs\ttwo\nERROR\t\t\tcode.rs\tone") == 0);
    report(file, 3, "a", lsp::OffsetEncoding.Utf8, ["\"message\":\"zero\",\"severity\":0", first]);
    svc::diagnostic_picker(false);
    assert(find(svc::result.menu, "\t\t\tzero\nERROR\ts\x01\t-1\tfirst") == 0);
    svc::diagnostic_picker(true);
    // Retiring a provider while a picker is open must leave its jump intact.
    let action = svc::menu.items[1];
    svc::remove_reports(9);
    report("/work/another.rs", 10, "", lsp::OffsetEncoding.Utf16, [first]);
    assert(svc::menu.data[action.a..action.b] == other && action.show_diagnostic);
    assert(action.row == 1 && action.col == 2 && action.last_row == 1 && action.last_col == 3);
    svc::clear_result();
    svc::accept(1);
    assert(svc::result.path == other && svc::result.show_diagnostic);
    svc::clear_result();
    svc::stop();
    svc::set_enabled(true);
}

fn test_persistent_diagnostics() {
    var config: u8[>..] = [];
    assert(svc::diagnostic_options(default_services, "rust", config) == 4 && config == "rustc\xffclippy\xff");
    config.clear();
    assert(svc::diagnostic_options(default_services, "haxe", config) == 4 && config == "haxe\xff");
    config.clear();
    var user = toml::Tree {};
    service_source(user, "[[language]]\nname='rust'\ndiagnostic-severity='warning'\npersistent-diagnostic-sources=['check']\n");
    assert(svc::diagnostic_options(user, "rust", config) == 2 && config == "check\xff");
    config.clear();
    var no_sources = toml::Tree {};
    service_source(no_sources, "[[language]]\nname='rust'\npersistent-diagnostic-sources=[]\n");
    assert(svc::diagnostic_options(no_sources, "rust", config) == 4);
    assert(config.len == 0);

    svc::stop();
    svc::clear_result();
    svc::set_enabled(false);
    svc::sync("/file.rs", "abc xyz\n", "rust", "/");
    let file = "file:///file.rs";
    let stale = svc::buffer.version;
    svc::documents[svc::foreground].severity = 2;
    let a = "{\"line\":0,\"character\":0}";
    let b = "{\"line\":0,\"character\":3}";
    let c = "{\"line\":0,\"character\":4}";
    let d = "{\"line\":0,\"character\":7}";
    var first: u8[>..] = [];
    var again: u8[>..] = [];
    var hint: u8[>..] = [];
    format(first, "{\"range\":{\"start\":", a, ",\"end\":", b, "},\"severity\":1,\"message\":\"old\",\"source\":\"rustc\"}");
    format(again, "{\"source\":\"rustc\",\"message\":\"old\",\"severity\":1,\"range\":{\"end\":", b, ",\"start\":", a, "}}");
    format(hint, "{\"range\":{\"start\":", c, ",\"end\":", d, "},\"severity\":4,\"message\":\"hidden\",\"source\":\"lint\"}");
    var items: u8[>..] = [];
    format(items, "[", first, ",", hint, "]");
    publish_fixture(file, items);
    assert(svc::diagnostic_at(0) == "old" && svc::diagnostic_at(4) == "");
    assert(svc::diagnostic_records().entries.len == 1 && svc::reports.len == 1);
    assert(svc::workspace_diagnostics() == [1, 0, 0, 1]);
    // Mapped diagnostics track the existing word. Repeating an unchanged
    // persistent report must not shift it back onto the newly inserted line.
    svc::sync("/file.rs", "new\nabc xyz\n", "rust", "/");
    assert(svc::diagnostic_at(4) == "old");
    publish_fixture(file, "[]", "", stale);
    assert(svc::diagnostic_at(4) == "old");
    publish_fixture(file, items);
    assert(svc::diagnostic_at(4) == "old" && svc::diagnostic_at(0) == "");
    items.clear();
    format(items, "[", hint, ",", again, "]");
    publish_fixture(file, items);
    assert(svc::diagnostic_at(4) == "old" && svc::diagnostic_at(0) == "");
    svc::goto_diagnostic(svc::Step.Next, 0);
    assert(svc::result.show_diagnostic && svc::result.status.len == 0);
    svc::clear_result();
    assert(!svc::result.show_diagnostic);
    // Both pickers use the complete report in the server's coordinates.
    svc::diagnostic_picker(false);
    assert(svc::result.menu == "ERROR\trustc\t\told\nHINT\tlint\t\thidden");
    assert(svc::menu.items[0].row == 0 && svc::menu.items[1].col == 4);
    svc::clear_result();
    svc::accept(0);
    assert(svc::result.show_diagnostic && svc::result.selections[0] == hx::range(3, 0));
    svc::clear_result();
    publish_fixture("file:///src/βeta/missing.rs", items);
    assert(svc::reports.len == 2 && svc::diagnostic_records().entries.len == 1);
    assert(svc::workspace_diagnostics() == [2, 0, 0, 2]);
    svc::diagnostic_picker(true);
    assert(find(svc::result.menu, "s/β/missing.rs\thidden") > 0);
    svc::clear_result();
    svc::accept(0);
    assert(svc::result.show_diagnostic);
    svc::clear_result();
    svc::sync_hidden("/src/βeta/missing.rs", "one two\n", "rust", "/");
    let missing = svc::document_index("/src/βeta/missing.rs");
    svc::associate(missing, svc::connections[0].client.id);
    svc::restore_diagnostics(missing, "one two\n");
    assert(svc::diagnostic_records().entries.len == 3);
    svc::closed("/src/βeta/missing.rs");
    assert(svc::diagnostic_records().entries.len == 1 && svc::reports.len == 2);
    // A changed persistent source replaces the entire previous group.
    items.clear();
    format(items, "[", first, ",", first, "]");
    publish_fixture(file, items);
    assert(svc::diagnostic_records().entries.len == 2 && svc::diagnostic_at(0) == "old");
    publish_fixture(file, items, "independent");
    publish_fixture(file, "[]");
    assert(svc::diagnostic_records().entries.len == 2 && svc::reports.len == 2);
    publish_fixture(file, "[]", "independent");
    assert(svc::diagnostic_records().entries.len == 0 && svc::reports.len == 1);
    items.clear();
    format(items, "[{\"range\":{\"start\":", a, ",\"end\":", b, "},\"severity\":1,\"message\":\"one\\ttwo\\n三\\t四\"}]");
    publish_fixture(file, items);
    svc::diagnostic_picker(false);
    assert(svc::result.menu == "ERROR\t\t\tonetwo\r三四" && svc::diagnostic_at(0) == "one\ttwo\n三\t四");
    svc::clear_result();
    svc::dismiss();
    svc::stop();
    assert(svc::reports.len == 0 && svc::workspace_diagnostics() == [0; 4]);
    svc::set_enabled(true);
}

fn test_dap_locations() {
    let text = "💡 pr\nmore\n";
    var frame = dap::Frame { id: 8, name: dap::Field {}, path: dap::Field {}, line: 0, col: 2, .. };
    assert(dap::frame_range(frame, text) == hx::range(5, 6));
    frame.last_line = 1;
    frame.last_col = 2;
    assert(dap::frame_range(frame, text) == hx::range(5, 10));
    frame.last_col = 999;
    assert(dap::frame_range(frame, text) == hx::range(5, 12));
    frame.last_line = 99;
    assert(dap::frame_range(frame, text) == hx::range(5, 6));
    frame.line = 99;
    assert(dap::frame_range(frame, text) == hx::range(0, 4));
    assert(dap::frame_range(frame, "") == hx::point(0));

    dap::reset();
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::begin_stop(9);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":1,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":18446744073709551615,\"name\":\"frame\",\"line\":1,\"column\":1}]}}");
    dap::request_variables();
    assert(queued_contains(dap::wire(), "\"frameId\":18446744073709551615"));
    let first = dap::wire().packets.len;
    dap::evaluate("count");
    assert(queued_contains(dap::wire(), "\"frameId\":18446744073709551615", first));
    dap::wire().handle = 0;
    dap::reset();
}

fn test_breakpoint_prompts() {
    dap::reset();
    dap::points.data.clear();
    dap::points.sources.clear();
    dap::points.entries.clear();
    svc::update_buffer("/source.rs", "one\ntwo\n", "rust", "/", true);
    let source = dap::ensure_source("/source.rs");
    dap::points.entries.push(dap::Breakpoint { source: source, line: 0, id: 5, has_id: true, .. });
    svc::clear_result();
    dap::prepare_breakpoint(dap::BreakpointText.Condition, 0);
    assert(svc::result.ask == (svc::Ask.Value { svc::Command.Debug { dap::Command.EditBreakpoint { dap::BreakpointText.Condition } } }));
    svc::clear_result();
    dap::dispatch("{\"type\":\"event\",\"event\":\"breakpoint\",\"body\":{\"reason\":\"changed\",\"breakpoint\":{\"id\":5,\"line\":2,\"verified\":true}}}");
    dap::edit_breakpoint(dap::BreakpointText.Condition, "counter > 0", 0);
    assert(dap::breakpoint_value(dap::BreakpointText.Condition, 4) == "counter > 0");
    dap::prepare_breakpoint(dap::BreakpointText.LogMessage, 4);
    svc::clear_result();
    dap::dispatch("{\"type\":\"event\",\"event\":\"breakpoint\",\"body\":{\"reason\":\"removed\",\"breakpoint\":{\"id\":5,\"verified\":false}}}");
    dap::points.entries.push(dap::Breakpoint { source: source, line: 1, id: 6, has_id: true, .. });
    dap::edit_breakpoint(dap::BreakpointText.LogMessage, "wrong", 4);
    assert(dap::breakpoint_value(dap::BreakpointText.LogMessage, 4) == "");
    dap::points.entries.clear();
    dap::points.sources.clear();
    dap::points.data.clear();
    svc::clear_result();
}

fn test_dap_restarts() {
    dap::reset();
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::session().stage = dap::Stage.Launching;
    dap::session().can_restart = true;
    dap::session().request = dap_types::Command.Attach;
    svc_pool::add(dap::session().params, "{\"pid\":7}");
    dap::configure_breakpoints();
    assert(dap::session().stage == dap::Stage.Running && dap::wire().pending.len == 0);
    let source = dap::ensure_source("/test.rs");
    dap::points.entries.push(dap::Breakpoint { source: source, line: 2, .. });
    dap::set_breakpoints(source);
    assert(dap::source_sync(source).pending);
    dap::restart();
    assert(!dap::source_sync(source).pending);
    assert(dap::wire().pending.len == 1 && rpc::pending(dap::wire())[0].command == dap_types::Command.Restart);
    assert(queued_contains(dap::wire(), "\"arguments\":{\"pid\":7}"));
    dap::dispatch("{\"type\":\"event\",\"event\":\"initialized\"}");
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"success\":true,\"request_seq\":1,\"body\":{\"breakpoints\":[{\"id\":11,\"line\":5,\"verified\":true}]}}");
    assert(!dap::points.entries[0].has_id && dap::points.entries[0].line == 2);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"success\":true,\"request_seq\":3,\"body\":{\"breakpoints\":[{\"id\":44,\"line\":3,\"verified\":true}]}}");
    assert(dap::points.entries[0].id == 44);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"success\":true,\"request_seq\":2}");
    dap::dispatch("{\"type\":\"event\",\"event\":\"terminated\",\"body\":{\"restart\":{\"pid\":9}}}");
    assert(dap::session().disconnecting && !dap::commandable());
    dap::dispatch("{\"type\":\"event\",\"event\":\"exited\",\"body\":{\"exitCode\":0}}");
    assert(dap::session().postponed_rows.len == 1);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"success\":true,\"request_seq\":4}");
    assert(dap::commandable());
    dap::wire().handle = 0;
    dap::reset();
    dap::points.entries.clear();
    dap::points.sources.clear();
    dap::points.data.clear();
}

fn dump_status(path: const u8[:], trusted: bool) {
    var out: u8[>..] = [];
    var task = vcs::StatusTask {};
    vcs::start_status(task, path, trusted);
    assert(vcs::collect_status(task, true) && task.valid);
    vcs::status_rows(task.rows) { change =>
        format(out, vcs::label(change.staged), "\t", vcs::label(change.unstaged), "\t");
        for source in [change.from, change.via] { if source.len > 0 { format(out, source, " -> "); } }
        format(out, change.path, "\n");
        true
    };
    write_stdout(out);
    if task.failure.len > 0 { write_stderr(task.failure); write_stderr("\n"); }
}

fn test_large_diffs() {
    var worker = vcs::DiffWorker {};
    var other = vcs::DiffWorker {};
    var data: u8[>..] = [];
    for i in 100000 { format(data, i, "\n"); }
    vcs::update_diff_base(worker, data, 0);
    assert(vcs::poll(worker, data, 0));
    assert(worker.valid && vcs::hunks(worker).len == 0);
    let at = vcs::offsets(worker)[54321];
    data[at] = 'X';
    vcs::update_document(worker, 1, false);
    assert(vcs::poll(worker, data, 2, true));
    assert(worker.valid && vcs::hunks(worker).len == 1);
    assert(vcs::hunks(worker)[0] == vcs::Hunk { 54321, 54322, 54321, 54322 });
    vcs::update_diff_base(other, data, 0);
    vcs::reset(worker);
    data[at] = '5';
    assert(vcs::poll(other, data, 0));
    assert(other.valid && vcs::hunks(other).len == 1);
    assert(vcs::hunks(other)[0] == vcs::Hunk { 54321, 54322, 54321, 54322 });
    data.clear();
    data.resize(vcs::MAX_DIFF_LINES, '\n');
    vcs::update_diff_base(other, data, 3);
    assert(!other.ready && other.valid && vcs::hunks(other).len == 0);
    vcs::update_diff_base(other, "one\n", 4);
    assert(vcs::poll(other, "two\n", 4));
    assert(other.valid && vcs::hunks(other).len == 1);
    vcs::reset(other);
}

fn test_background_diffs() {
    // More changed lines than fit in the worker's socket or a single
    // receive budget. The parent must still accept edits immediately.
    var base: u8[>..] = [];
    var edit: u8[>..] = [];
    let count = 36000;
    for i in count {
        format(base, "old ", i, "\n", i, "\n");
        format(edit, "new ", i, "\n", i, "\n");
    }
    var worker = vcs::DiffWorker {};
    vcs::update_diff_base(worker, base, 0);
    assert(vcs::poll(worker, base, 0));
    assert(worker.generation == 1 && worker.valid);
    vcs::update_document(worker, 0, false);
    assert(!vcs::poll(worker, edit, 96, false, true));
    let canceled = worker.task.pid;
    assert(canceled > 0 && unix::hx_poll(worker.task.fd, -1, 1, 4000) > 0);
    assert(!vcs::poll(worker, edit, 96, false, true));
    assert(worker.task.count == count && worker.task.received < count);
    assert(worker.generation == 1 && vcs::hunks(worker).len == 0);
    vcs::update_document(worker, 100, false);
    assert(worker.task.pid < 0 && !vcs::poll(worker, base, 195, false, true));
    vcs::reap_jobs(true);
    assert(unix::hx_wait(canceled, 0) == -10 && vcs::running_diffs == 0);
    assert(!vcs::poll(worker, base, 196, false, true));
    assert(worker.task.pid > 0);
    assert(vcs::poll(worker, base, 196, true, true));
    assert(worker.generation == 2 && worker.valid && vcs::hunks(worker).len == 0);

    // Keep at most two CPU workers alive. A third revision stays pending,
    // the explicit hunk motion drains the first result before waiting.
    var other = vcs::DiffWorker {};
    vcs::update_diff_base(other, base, 0);
    vcs::update_diff_base(svc::git_diff, base, 0);
    vcs::update_document(worker, 200, false);
    assert(!vcs::poll(worker, edit, 296, false, true));
    assert(!vcs::poll(other, edit, 296, false, true));
    assert(vcs::running_diffs == 2);
    assert(!vcs::poll(svc::git_diff, edit, 296, false, true));
    assert(svc::git_diff.task.pid < 0 && svc::git_diff.pending.deadline >= 0);
    assert(vcs::poll(worker, edit, 296, true, true));
    assert(worker.generation == 3 && worker.valid && vcs::hunks(worker).len == count);
    for h, i in vcs::hunks(worker) {
        assert(h == vcs::Hunk { 2*i, 2*i+1, 2*i, 2*i+1 });
    }
    assert(!vcs::poll(svc::git_diff, edit, 296, false, true));
    assert(svc::git_diff.task.pid > 0 && vcs::running_diffs == 2);
    let replaced = other.task.pid;
    vcs::update_diff_base(other, "new base\n", 300);
    assert(vcs::poll(other, "new base\n", 300, false, true));
    assert(other.valid && vcs::hunks(other).len == 0);
    vcs::reset(worker);
    vcs::reset(other);

    let suspended = svc::git_diff.task.pid;
    svc::suspend_git();
    assert(vcs::running_diffs == 0 && svc::git_diff.pending.deadline >= 0);
    assert(unix::hx_wait(suspended, 0) == -10 && unix::hx_wait(replaced, 0) == -10);
    assert(!vcs::poll(svc::git_diff, edit, rpc::now(), false, true));
    let closing = svc::git_diff.task.pid;
    assert(closing > 0 && unix::hx_poll(svc::git_diff.task.fd, -1, 1, 4000) > 0);
    svc::stop_git();
    assert(vcs::running_diffs == 0 && vcs::retiring.len == 0);
    assert(unix::hx_wait(closing, 0) == -10);
}

// helix-view/src/document.rs::link_and_reference_snapshots_survive_remapping_without_mutation.
fn test_link_ranges() {
    svc::clear_links();
    for span, i in [hx::range(6, 8), hx::range(1, 4), hx::range(3, 6), hx::point(9)] {
        let start = svc::link_cache.data.len;
        format(svc::link_cache.data, "file:///", i);
        svc::link_cache.rows.push(svc::DocumentLink { 1 + i % 2, 0, span.anchor, span.head, start, svc::link_cache.data.len, true });
    }
    svc::link_cache.dirty = true;
    var snapshot: hx::Range[>..] = [];
    var current: hx::Range[>..] = [];
    svc::document_link_ranges(0, snapshot);
    assert(snapshot.len == 1 && snapshot[0] == hx::range(1, 8));
    var transaction = hx::Transaction {};
    hx::change(transaction, 0, 0, "x");
    svc::map_links(0, "0123456789", transaction);
    svc::document_link_ranges(0, current);
    assert(snapshot[0] == hx::range(1, 8));
    assert(current.len == 1 && current[0] == hx::range(2, 9));
    svc::clear_links(1, 0);
    svc::document_link_ranges(0, current);
    assert(current.len == 1 && current[0] == hx::range(2, 5));
    assert(svc::link_cache.data == "file:///1file:///3");
    svc::clear_links();
    svc::document_link_ranges(0, current);
    assert(current.len == 0);
}

fn assert_reusable<T>(pool: slice_pool<T>&) {
    // All allocations must coalesce into one free run after teardown.
    if pool.items.len == 0 { return; }
    let old = pool.items.len;
    let all = alloc_slice(pool, old);
    assert(pool.items.range_index(all) == 0 && pool.items.len == old);
    free_slice(pool, all);
}

fn test_sessions(root: const u8[:]) {
    // All workspaces start before the first initialize response. Servers
    // without multi-root support must eventually run one process per root.
    var file: u8[>..] = [];
    for i in 8 {
        file.clear();
        format(file, root, "/project", i, "/main.xyz");
        if i == 0 { svc::sync(file, "one\n", "roots", root); }
        else { svc::sync_hidden(file, "one\n", "roots", root); }
    }
    let deadline = rpc::now() + 6000;
    while rpc::now() < deadline {
        let _ = svc::poll();
        svc::clear_result();
        var count = 0;
        for c in svc::connections { if c.client.initialized { count++; } }
        if count == 8 { break; }
        sleep_ms(1);
    }
    assert(svc::connections.len == 8);
    var text: u8[>..] = [];
    var expected: u8[>..] = [];
    for i in 8 {
        file.clear();
        format(file, root, "/project", i, "/main.xyz");
        text.resize((i + 1) * 32768, 'a');
        text.append("💡\n");
        svc::sync(file, text, "roots", root);
        saved();
        issue(svc::Command.Hover, "", 0);
        expected.clear();
        format(expected, "project", i, "/isolated/", text.len);
        assert(svc::result.popup == expected);
    }
    // Recycle a closed slot without disturbing its neighbours' unsaved text.
    file.clear();
    format(file, root, "/project3/main.xyz");
    svc::closed(file, true);
    svc::sync(file, "two\n", "roots", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == "project3/isolated/4");
    assert(svc::connections.len == 8);

    // Every provider for one document gets the same didSave snapshot.
    file.clear();
    format(file, root, "/fan/main.xyz");
    svc::sync(file, text, "fan", root);
    let fan_deadline = rpc::now() + 5000;
    while initializing() && rpc::now() < fan_deadline {
        let _ = svc::poll();
        svc::clear_result();
        sleep_ms(1);
    }
    assert(!initializing() && svc::connections.len == 15);
    saved();
    issue(svc::Command.Hover, "", 0);
    let _, count = svc::hover_index();
    assert(count == 7);
    var names: u8[>..] = [];
    for _ in 7 {
        expected.clear();
        format(expected, "fan/", svc::hover_server(), "/", text.len);
        assert(svc::result.popup == expected && find(names, svc::hover_server()) < 0);
        names.append(svc::hover_server());
        names.push(0);
        svc::clear_result();
        assert(svc::move_hover(1));
    }
    svc::clear_result();

    // The completion cache has to keep all seven responses, in priority
    // order, with independent cursor offsets and color/deprecation styles.
    issue(svc::Command.Complete { .. }, "", 0);
    assert(svc::menu.items.len == 7 && svc::completion_styles().len == 7);
    for item, i in svc::menu.items {
        let n = 6 - i;
        expected.clear();
        format(expected, "\"label\":\"peer", n, "\"");
        assert(find(svc::completion_payload(item), expected) >= 0);
        let style = 0xff00 + n + (if n % 2 == 1 { 0x1000000 } else { 0 });
        assert(svc::completion_styles()[i] == style);
        assert(svc::completion_offsets(item.provider).len == 1);
    }
    svc::dismiss();
    svc::clear_result();

    // Each adapter owns its stop generation, selected frame and transport.
    var python: u8[>..] = [];
    var peer: u8[>..] = [];
    assert(env("GOOSE_HELIX_TEST_PYTHON", python) && env("GOOSE_HELIX_TEST_PEER", peer));
    for i in 7 {
        var config = dap::Config {};
        config.name.append("mock");
        config.program.append(python);
        format(config.arguments, "-B\x00", peer, "\x00adapter", i, "\x00");
            format(config.params, "{\"index\":", i, "}");
        dap::start_adapter(config, root);
        let until = rpc::now() + 3000;
        while rpc::now() < until {
            let _ = svc::poll();
            svc::clear_result();
            if dap::active_adapter == i && dap::stopped() && dap::session().frames.len > 0 { break; }
            sleep_ms(1);
        }
        assert(dap::active_adapter == i && dap::stopped() && dap::session().frames.len > 0);
    }
    assert(dap::adapters.len == 7);
    for &slot, i in dap::adapters {
        assert(slot.state.thread == 100 + i && slot.state.stage == dap::Stage.Paused);
        let frame = svc_pool::view(dap::frame_pool, slot.state.frames)[0];
        assert(frame.id == ((200 + i) as u64));
        expected.clear();
        format(expected, "frame", i);
        assert(dap::field(svc_pool::bytes(slot.state.frame_data), frame.name) == expected);
    }
    let shutdown = rpc::now();
    svc::stop();
    let elapsed = rpc::now() - shutdown;
    for child in proc::children { assert(child.pid == 0); }
    assert_reusable(svc_pool::byte_pool);
    assert_reusable(svc_pool::integer_pool);
    assert_reusable(rpc::packet_pool);
    assert_reusable(rpc::request_pool);
    assert_reusable(rpc::input_pool);
    assert_reusable(rpc::output_pool);
    assert_reusable(rpc::text_pool);
    assert(rpc::shared_texts.len == 0);
    assert_reusable(svc::association_pool);
    assert_reusable(svc::document_bytes);
    assert_reusable(svc::document_text);
    assert_reusable(svc::completion_data);
    assert_reusable(svc::completion_items);
    assert_reusable(svc::completion_shifts);
    assert_reusable(dap::thread_pool);
    assert_reusable(dap::reason_pool);
    assert_reusable(dap::reason_bytes);
    assert(dap::thread_reasons.count == 0);
    assert_reusable(dap::frame_pool);
    assert_reusable(dap::stack_pool);
    assert_reusable(dap::field_pool);
    assert_reusable(dap::sync_pool);
    assert_reusable(dap::scope_pool);
    print("Multiple server and adapter sessions passed (shutdown ", elapsed, " ms)");
}

fn test_workspaces(root: const u8[:]) {
    var mode: u8[>..] = [];
    assert(env("GOOSE_HELIX_TEST_WORKSPACE_MODE", mode));
    let solo = mode == "solo";
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    var c: u8[>..] = [];
    var d: u8[>..] = [];
    format(a, root, "/alpha/a.ws");
    format(b, root, "/beta space/b.ws");
    format(c, root, "/gamma/c.ws");
    format(d, root, "/d.ws");
    // Open two workspaces before the first server has sent capabilities.
    svc::sync(a, "one\n", "roots", root);
    svc::sync(b, "one\n", "roots", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == (if solo { "b.ws" } else { "a.ws,b.ws" }));
    svc::sync(c, "one\n", "roots", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == (if solo { "c.ws" } else { "a.ws,b.ws,c.ws" }));
    svc::sync(a, "one\n", "roots", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == (if solo { "a.ws" } else { "a.ws,b.ws,c.ws" }));
    if !solo {
        // Revoke the initial workspace while an edit is still debounced.
        // This provider must see neither that edit nor a save notification.
        svc::sync(a, "private\n", "roots", root);
        svc::trust(false, false);
        svc::sync(a, "private\n", "roots", root);
        saved();
        assert(!svc::file_permitted(a));
        svc::trust(false, true);
        svc::sync(b, "one\n", "roots", root);
        issue(svc::Command.Hover, "", 0);
        assert(svc::result.popup == "b.ws,c.ws");
        svc::sync_hidden(a, "one\n", "roots", root, "", false, true);
        issue(svc::Command.Hover, "", 0);
        assert(svc::result.popup == "a.ws,b.ws,c.ws");
    }
    svc::clear_result();
    svc::command(svc::Command.StopServers, "session", 0, 0, 0);
    for connection in svc::connections { assert(connection.wire.handle <= 0); }
    // A fourth file with no root markers must respect the stop tombstone.
    svc::sync(d, "one\n", "roots", root);
    for connection in svc::connections { assert(connection.wire.handle <= 0); }
    svc::command(svc::Command.RestartServers, "session", 0, 0, 0);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == (if solo { "d.ws" } else { "a.ws,b.ws,c.ws,d.ws" }));
    svc::sync(b, "one\n", "roots", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == (if solo { "b.ws" } else { "a.ws,b.ws,c.ws,d.ws" }));
    svc::sync(a, "one\n", "roots", root);
    issue(svc::Command.Hover, "", 0);
    svc::sync(c, "one\n", "roots", root);
    issue(svc::Command.Hover, "", 0);
    assert(svc::result.popup == (if solo { "c.ws" } else { "a.ws,b.ws,c.ws,d.ws" }));
    if !solo {
        svc::sync_hidden(b, "private\n", "roots", root, "", false, false);
        saved_hidden(b, "private\n", "roots", root, "", false, false);
        issue(svc::Command.Hover, "", 0);
        assert(svc::result.popup == "a.ws,c.ws,d.ws");
        svc::sync_hidden(b, "one\n", "roots", root, "", false, true);
        issue(svc::Command.Hover, "", 0);
        assert(svc::result.popup == "a.ws,b.ws,c.ws,d.ws");
    }
    svc::stop();
    print("Workspace folder integration passed (", mode, ")");
}

fn test_dap_lifecycle() {
    dap::shutdown();
    dap::wire().handle = 1;
    dap::wire().seq = 0;
    dap::begin_stop(5);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":1,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":20,\"name\":\"frame\",\"line\":1,\"column\":1}]}}");
    dap::request_variables();
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":2,\"success\":true,\"body\":{\"scopes\":[{\"name\":\"Locals\",\"variablesReference\":3,\"expensive\":false}]}}");
    let selected = dap::session().generation;
    let stopped = dap::session().stop_generation;
    assert(dap::session().scope_sent == 1);

    // Cancel a child startup without terminating an existing debugger.
    assert(dap::reserve_adapter() == 1);
    dap::bind_adapter(1);
    dap::session().stage = dap::Stage.Connecting;
    dap::bind_adapter(0);
    dap::terminate();
    assert(dap::stopped() && dap::adapters[1].state.stage == dap::Stage.Offline);
    assert(dap::session().generation == selected);

    // Switching to another client invalidates selection-sensitive requests
    // without invalidating the old stop. An event in the background doesn't
    // steal focus, even if the original frame becomes active again later.
    dap::bind_adapter(1);
    dap::session().stage = dap::Stage.Running;
    dap::activate(1);
    dap::bind_adapter(0);
    assert(!dap::active() && dap::session().generation != selected);
    assert(dap::session().stop_generation == stopped && dap::session().selected == 0);
    dap::activate(0);
    svc::clear_result();
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":3,\"success\":true,\"body\":{\"variables\":[{\"name\":\"old\",\"value\":\"42\"}]}}");
    assert(svc::result.popup.len == 0);
    dap::step(dap_types::Command.Next);
    dap::activate(1);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":4,\"success\":true}");
    assert(dap::session().stage == dap::Stage.Running);
    dap::dispatch("{\"type\":\"event\",\"event\":\"stopped\",\"body\":{\"threadId\":7,\"reason\":\"step\"}}");
    assert(!dap::active() && dap::session().thread == 7);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":5,\"success\":true,\"body\":{\"stackFrames\":[{\"id\":22,\"name\":\"frame\",\"line\":1,\"column\":1}]}}");
    assert(dap::session().selected == 0 && svc::result.selections.len == 0);
    dap::activate(0);
    dap::set_exceptions(true);
    assert(dap::wire().pending.len == 0);
    dap::dispatch("{\"type\":\"event\",\"event\":\"capabilities\",\"body\":{\"capabilities\":{\"exceptionBreakpointFilters\":[{\"filter\":\"all\",\"label\":\"All\"}],\"supportsTerminateRequest\":true}}}");
    dap::dispatch("{\"type\":\"event\",\"event\":\"capabilities\",\"body\":{\"capabilities\":{\"supportsLogPoints\":true}}}");
    dap::set_exceptions(true);
    assert(dap::wire().pending.len == 1 && dap::session().can_terminate && dap::session().can_log);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":6,\"success\":true}");
    dap::step(dap_types::Command.Continue);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":7,\"success\":false,\"message\":\"busy\",\"body\":{\"id\":7}}");
    assert(dap::stopped());
    while event::pending(svc::messages) > 0 { svc::clear_result(); let _ = svc::present(); }
    assert(svc::result.error && svc::result.status == "Failed to resume debugger: Some(Object {\"id\": Number(7)})");
    dap::session().request = dap_types::Command.Attach;
    dap::terminate();
    assert(rpc::pending(dap::wire())[0].command == dap_types::Command.Terminate);
    dap::dispatch("{\"type\":\"response\",\"command\":\"\",\"request_seq\":8,\"success\":false,\"message\":\"cannot terminate\"}");
    assert(dap::stopped() && !dap::session().manual_termination);
    dap::wire().handle = 0;
    dap::shutdown();
    svc::clear_result();
}

fn test_invalid_adapter_config() {
    var js = dap::Config {};
    configure_adapter(js, "javascript", "");
    assert(!dap::start_params(js, "source", false, "/sample.js", "/"));
    assert(js.error == "No command configured for debug adapter 'js-debug-dap'");
    var bad = dap::Config {};
    configure_adapter(bad, "rust", "");
    assert(!dap::start_params(bad, "missing-template", false, "/sample.rs", "/"));
    assert(bad.error == "No debug config with given name");
    var tcp = dap::Config {};
    configure_adapter(tcp, "rust", "[[language]]\nname='rust'\n[language.debugger]\nname='test'\ncommand='cmd'\ntransport='tcp'\ntemplates=[]\n");
    assert(!dap::start_params(tcp, "binary", false, "/sample.rs", "/"));
    assert(tcp.error == "TCP debug adapter requires a port-arg");
    var other = dap::Config {};
    configure_adapter(other, "rust", "[[language]]\nname='rust'\n[language.debugger]\nname='test'\ncommand='cmd'\ntransport='file'\ntemplates=[]\n");
    assert(!dap::start_params(other, "", false, "/sample.rs", "/"));
    assert(other.error == "Unsupported debug adapter transport 'file'");
    var empty = dap::Config {};
    configure_adapter(empty, "rust", "");
    assert(dap::start_params(empty, "", true, "/sample.rs", "/"));
    assert(empty.params == "{\"cwd\":\"/\",\"program\":\"{0}\"}");
    var request = dap::Config {};
    configure_adapter(request, "rust", "");
    assert(!dap::start_params(request, "{\"request\":\"other\"}", false, "/sample.rs", "/"));
    assert(request.error == "Unsupported request 'other'");
}

// helix-term/src/handlers/document_colors.rs rejects clamped positions
// before choosing between servers. Validate UTF-8 bytes and UTF-16 units.
fn test_document_colors() {
    var starts: i64[>..] = [];
    let text = "💡abcdef\n";
    lsp::index_document(text, starts);
    let doc = lsp::Document { text, starts, lsp::OffsetEncoding.Utf16 };
    var raw: u8[>..] = [];
    raw.push('[');
    for range, i in [hx::range(0, 1), hx::range(1, 3), hx::range(0, 2), hx::range(2, 9), hx::range(3, 4)] {
        if i > 0 { raw.push(','); }
        raw.append("{\"range\":");
        lsp::write_range(raw, lsp::Range { lsp::Position { 0, range.anchor }, lsp::Position { 0, range.head } });
        raw.append(",\"color\":{\"red\":1,\"green\":0,\"blue\":0,\"alpha\":0.75}}");
    }
    raw.push(']');
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let entries, err = json::parse(raw, nodes, decoded);
    assert(err.len == 0);
    var out: lsp::DocumentColor[>..] = [];
    lsp::document_colors(doc, entries, 9, out, 0, 2);
    assert(out.len == 2 && out[0].start == 0 && out[0].end == 4 && out[0].a == 0.75);
    assert(out[1].start == 5 && out[1].end == 6);
    lsp::document_colors(doc, entries, 11, out, 0, 1);
    assert(out.len == 4 && out[0].server == 11 && out[1].server == 9);
    lsp::clear_colors(out, 9);
    assert(out.len == 2 && out[0].server == 11 && out[1].server == 11);
    out.clear();
    let bytes = lsp::Document { text, starts, lsp::OffsetEncoding.Utf8 };
    lsp::document_colors(bytes, entries, 2, out);
    assert(out.len == 0);

    svc::colors.clear();
    for span in [hx::range(0, 2), hx::range(2, 4), hx::range(4, 6), hx::range(7, 9)] {
        svc::colors.push(lsp::DocumentColor { span.anchor, span.head, 0.0, 0.0, 0.0, 1.0, 2, 0, 1, 0 });
    }
    svc::colors.push(lsp::DocumentColor { 1, 4, 1.0, 1.0, 0.0, 1.0, 2, 1, 1, 0 });
    var transaction = hx::Transaction {};
    hx::change(transaction, 0, 2, "A");
    hx::change(transaction, 6, 6, "B");
    svc::map_colors(0, "0123456789", transaction);
    assert(svc::colors.len == 3 && svc::first_color(1) == 2);
    assert(svc::colors[0].start == 1 && svc::colors[0].end == 3);
    assert(svc::colors[1].start == 7 && svc::colors[1].end == 9);
    assert(svc::colors[2].document == 1 && svc::colors[2].start == 1);
    svc::colors.clear();
}

fn test_inlay_views() {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let items, err = json::parse("[{\"position\":{\"line\":0,\"character\":3},\"label\":\"late\",\"kind\":2},{\"position\":{\"line\":0,\"character\":1},\"label\":\"early\",\"kind\":1,\"paddingRight\":true}]", nodes, decoded);
    assert(err.len == 0);
    var starts: i64[1] = [0];
    let doc = lsp::Document { "abcd", starts, lsp::OffsetEncoding.Utf8 };
    var parsed = lsp::Inlays {};
    lsp::append_inlay_hints(doc, items, 7, parsed, 0);
    let first = svc::InlayWindow { view: 10, document: 0, top: 50, height: 24, lines: 120, .. };
    let other = svc::InlayWindow { view: 11, document: 0, top: 100, height: 24, lines: 120, .. };
    assert(svc::covers(first, 50, 74) && !svc::covers(first, 51, 74));
    assert(!svc::covers(first, 50, 73) && svc::covers(other, 76, 120));
    lsp::remove_hints(svc::hints, -1);
    svc::inlay_windows.push(first);
    svc::inlay_windows.push(other);
    svc::cache_inlays(first, parsed);
    svc::cache_inlays(other, parsed);
    assert(svc::hints.labels == "early lateearly late");
    assert(svc::hints.items[0].kind == 1 && svc::hints.items[0].right && svc::hints.items[1].kind == 2);
    var transaction = hx::Transaction {};
    hx::change(transaction, 1, 1, "X");
    svc::map_inlays(0, "abcd", transaction);
    assert(svc::hints.items[0].pos == 2 && svc::hints.items[3].pos == 4);
    svc::begin_views();
    svc::inlay_windows[1].visible = true;
    svc::end_views();
    assert(svc::hints.items.len == 2 && svc::hints.labels == "early late" && svc::hints.items[0].view == 11);
    svc::begin_views();
    svc::end_views();
    assert(svc::hints.items.len == 0 && svc::hints.labels.len == 0);
}

fn test_format_settings() {
    var client = lsp::Client {};
    var options: u8[>..] = [];
    for value in ["null", "true", "[]", "{\"custom\":null}", "{\"ok\":1,\"bad\":1.0}",
                  "{\"ok\":1,\"bad\":2147483648}", "{\"bad\":-2147483649}", "{\"bad\":[]}"] {
        svc_pool::clear(client.settings);
        var settings: u8[>..] = [];
        format(settings, "{\"format\":", value, "}");
        svc_pool::set(client.settings, settings);
        options.clear();
        lsp::formatting_options(client, 2, false, options);
        assert(options == "{\"tabSize\":2,\"insertSpaces\":false}");
    }
    options.clear();
    svc_pool::clear(client.settings);
    let properties = "{\"tabSize\":6,\"insertSpaces\":true,\"ok\":2147483647,\"min\":-2147483648,\"escaped\\\"key\":\"value\"}";
    var settings: u8[>..] = [];
    format(settings, "{\"format\":", properties, "}");
    svc_pool::set(client.settings, settings);
    lsp::formatting_options(client, 4, false, options);
    assert(options == properties);
}

fn test_save_capabilities() {
    let sync = ["", "\"textDocumentSync\":null", "\"textDocumentSync\":0", "\"textDocumentSync\":1",
                "\"textDocumentSync\":{}", "\"textDocumentSync\":{\"save\":true}",
                "\"textDocumentSync\":{\"save\":false,\"change\":2}"];
    let none = lsp::TextSync.None;
    let change = [none, none, none, lsp::TextSync.Full, none, none, lsp::TextSync.Incremental];
    let save = [false, false, true, true, false, true, false];
    for fields, i in sync {
        var client = lsp::Client {};
        var wire = rpc::Transport {};
        wire.handle = 1;
        var caps: u8[>..] = [];
        format(caps, "{\"capabilities\":{", fields, "}}");
        var doc: json::WireNode[>..] = [];
        var bytes: u8[>..] = [];
        let root, _ = json::parse(caps, doc, bytes);
        assert(lsp::initialized(client, wire, root));
        assert(client.sync == change[i] && client.send_save == save[i] && !client.save_text);
        assert(lsp::did_open(client, wire, "file:///test", "rust", "old", 1));
        assert(lsp::did_change(client, wire, "new", 2, 0, [diff::Change { 0, 3, 0, 3 }], "old"));
        assert(lsp::did_save(client, wire, "new") == save[i]);
        for j in wire.packets.len {
            if rpc::streaming(rpc::packets(wire)[j]) { assert(rpc::fill_snapshot(wire, rpc::packets(wire)[j])); }
        }
        assert(queued_contains(wire, "didChange") == (change[i] != lsp::TextSync.None));
        assert(queued_contains(wire, "didSave") == save[i]);
        wire.handle = 0;
        rpc::disconnect(wire);
        lsp::reset(client);
    }
}

// What a server makes of the contentChanges of a notification.
fn follow_changes(text: u8[>..]&, message: const u8[:], encoding: lsp::OffsetEncoding) {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(message, nodes, decoded);
    assert(err.len == 0);
    var item .= rpc::first(json::member(json::member(root, "params"), "contentChanges"));
    while item {
        let fresh = rpc::string(item, "text");
        let range .= json::member(item, "range");
        var starts: i64[>..] = [];
        lsp::index_document(text, starts);
        let doc = lsp::Document { text, starts, encoding };
        let span = if range { lsp::lsp_range_to_range(doc, lsp::read_range(range)) } else { hx::range(0, text.len) };
        var next: u8[>..] = [];
        next.append(text[..span.anchor]);
        next.append(fresh);
        next.append(text[span.head..]);
        text.clear();
        text.append(next);
        item .= item.next;
    }
}

// The server has to end up with the same text, from the changes alone and
// from the one range around them.
fn test_incremental_changes() {
    var random = rng { 7321 };
    let parts = ["a", "βc", "\r\n", "\n", "👩‍💻", "x\ty", "\"", "\\"];
    let fresh = ["", "", "q", "猫", "\r\n", "\n", "one\ntwo", "👋"];
    for round in 400 {
        var old: u8[>..] = [];
        for _ in rand_int(random, 60) { old.append(parts[rand_int(random, parts.len)]); }
        var text: u8[>..] = [];
        var removed: u8[>..] = [];
        var changes: diff::Change[>..] = [];
        var at = 0;
        for _ in 1+round % 5 {
            var from = at+rand_int(random, old.len-at+1);
            while !lsp::valid_boundary(old, from) { from++; }
            var past = min(old.len, from+rand_int(random, 9));
            while !lsp::valid_boundary(old, past) { past++; }
            text.append(old[at..from]);
            let a = text.len;
            text.append(fresh[rand_int(random, fresh.len)]);
            changes.push(diff::Change { from, past, a, text.len });
            removed.append(old[from..past]);
            at = past;
        }
        text.append(old[at..]);
        let last = changes[changes.len-1].b;
        var starts: i64[>..] = [];
        lsp::index_document(text, starts);
        for indexed in [false, true] {
            let encoding = [lsp::OffsetEncoding.Utf8, lsp::OffsetEncoding.Utf16, lsp::OffsetEncoding.Utf32][round % 3];
            // The text after the line of the last change may be missing.
            let near = text[..hx::next_line(text, last)];
            let rows = starts[..if indexed { starts.len } else { 0 }];
            var body: u8[>..] = [];
            body.append("{\"params\":{\"contentChanges\":[{");
            assert(lsp::changeset_to_changes(body, near, encoding, changes, removed, rows));
            body.append("}]}}");
            var copy: u8[>..] = [];
            copy.append(old);
            follow_changes(copy, body, encoding);
            assert(copy == text);

            body.clear();
            body.append("{\"params\":{\"contentChanges\":[{\"range\":");
            lsp::write_range(body, lsp::replaced_range(near, encoding, changes, removed, rows));
            body.append(",\"text\":");
            rpc::write_string(body, near[changes[0].a..last]);
            body.append("}]}}");
            copy.clear();
            copy.append(old);
            follow_changes(copy, body, encoding);
            assert(copy == text);
        }
    }
}

fn test_incremental_stream() {
    let before = "head\r\n💡old tail";
    let prefix = "head\r\n💡";
    var text: u8[>..] = [];
    text.append(prefix);
    for _ in 10000 { text.append("λ\"\\🪿"); }
    let body = text.len;
    text.append(" tail");
    let edit = diff::Change { prefix.len, prefix.len + 3, prefix.len, body };
    var starts: i64[>..] = [];
    lsp::index_document(text, starts);
    for explicit in [false, true] {
        var wire = rpc::Transport { handle: 1, .. };
        var client = lsp::Client { initialized: true, sync: lsp::TextSync.Incremental, encoding: lsp::OffsetEncoding.Utf16, .. };
        lsp::attach(client, "file:///test", 1);
        let change = if explicit { edit } else { lsp::single_change(before, text) };
        let removed = before[change.start..change.end];
        assert(lsp::did_change(client, wire, text, 2, 2, [change], removed, starts));
        let packet .= rpc::packets(wire)[0];
        assert(packet.text.len == body - prefix.len && rpc::streaming(packet));
        var payload: u8[>..] = [];
        while rpc::streaming(packet) {
            assert(rpc::fill_snapshot(wire, packet));
            payload.append(rpc::packet_data(packet));
        }
        let offset, n = rpc::read_frame(payload, true);
        assert(offset > 0 && n == payload.len - offset);
        var nodes: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(payload[offset..], nodes, decoded);
        assert(err.len == 0);
        let item .= rpc::first(json::member(json::member(root, "params"), "contentChanges"));
        let span = lsp::read_range(json::member(item, "range"));
        assert(span.start == lsp::Position { 1, 2 } && span.end == lsp::Position { 1, 5 });
        assert(rpc::string(item, "text") == text[prefix.len..body]);
        wire.handle = 0;
        rpc::disconnect(wire);
        lsp::reset(client);
    }
}

fn test_transactions() {
    let old = "💡foo\r\nxx😃yy\nlast";
    let text = "💡fooX\nβ\r\n😃👋\nlast!";
    hx::load_text(hx::live, old, unix::document_limit());
    svc::update_buffer("/source", hx::live_text(), "text", "/", true, [], -1, true);
    var tx = hx::Transaction {};
    hx::change(tx, 4, 7, "fooX\nβ");
    hx::delete(tx, 9, 11);
    hx::change(tx, 15, 17, "👋");
    hx::change(tx, 22, 22, "!");
    assert(hx::prepare(tx, old.len));
    svc::record_change(tx);
    hx::apply_text(hx::live, tx);
    assert(hx::live_text() == text);
    let before = svc::buffer.version;
    svc::begin_transaction(false);
    svc::update_buffer("/source", hx::live_text(), "text", "/", false, svc::exact_changes(), -1, true);
    svc::delta.to = svc::buffer.version;
    assert(svc::changes_since(before - 1).len == 0 && svc::changes_since(before).len == 4);
    for mode in [lsp::OffsetEncoding.Utf8, lsp::OffsetEncoding.Utf16, lsp::OffsetEncoding.Utf32] {
        let n = if mode == lsp::OffsetEncoding.Utf8 { 4 } else if mode == lsp::OffsetEncoding.Utf16 { 2 } else { 1 };
        var body: u8[>..] = [];
        body.append("[{");
        let changes = svc::changes_since(before);
        assert(lsp::changeset_to_changes(body, text, mode, changes, svc::delta.removed, svc::snapshot_rows()));
        body.append("}]");
        var nodes: json::WireNode[>..] = [];
        var bytes: u8[>..] = [];
        let root, err = json::parse(body, nodes, bytes);
        assert(err.len == 0);
        let rows = [0, 2, 2, 3];
        let starts = [n, 0, n, 4];
        let ends = [n + 3, 2, n + 2, 4];
        let labels = ["fooX\nβ", "", "👋", "!"];
        for i in rows.len {
            let item .= rpc::nth(root, i);
            let range = lsp::read_range(json::member(item, "range"));
            assert(range.start == lsp::Position { rows[i], starts[i] });
            assert(range.end == lsp::Position { rows[i], ends[i] });
            assert(rpc::string(item, "text") == labels[i]);
        }
        assert(rpc::nth(root, rows.len) == null);
    }
    // A CRLF cannot be addressed as two independent protocol positions.
    hx::load_text(hx::live, "a\r\nb", unix::document_limit());
    svc::update_buffer("/source", hx::live_text(), "text", "/", true, [], -1, true);
    hx::reset(tx);
    hx::delete(tx, 1, 2);
    svc::record_change(tx);
    hx::apply_text(hx::live, tx);
    svc::begin_transaction(false);
    assert(svc::exact_changes().len == 0);
    var fallback: u8[>..] = [];
    let change = lsp::single_change("a\r\nb", "a\nb");
    assert(lsp::changeset_to_changes(fallback, "a\nb", lsp::OffsetEncoding.Utf16, [change], "\r\n"));
    assert(find(fallback, "\"end\":{\"line\":1,\"character\":0}") >= 0);
    assert(ends_with(fallback, "\"text\":\"\\n\""));
}

fn client_request_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    var peer = svc::Process {};
    let c = svc::Connection { peer.client, peer.wire, peer.files };
    c.client.id = 1;
    c.client.offers = lsp::offer_bit(lsp::Method.DocumentDiagnostic);
    svc_pool::set(c.client.settings, "{\"a\":{\"b\":42,\"\":false},\"\":1,\"b\":[1,2],\"x.y\":8,\"λ\":null}");
    svc::preferences.messages = true;
    c.wire.handle = 1;
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var doc: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, doc, decoded);
        assert(err.len == 0);
        if rpc::boolean(root, "reset") { lsp::reset(c.files); }
        let count = c.wire.packets.len;
        let method = rpc::string(root, "method");
        let params .= json::member(root, "params");
        if method == "window/showMessage" { svc::language_notification(c, method, params); }
        else { svc::language_request(c, json::member(root, "id"), method, params); }
        var row: u8[>..] = [];
        row.push('[');
        if c.wire.packets.len > count {
            let packet = rpc::packet_data(rpc::packets(c.wire)[count]);
            let split_at = find(packet, "\r\n\r\n");
            assert(split_at >= 0);
            row.append(packet[split_at+4..]);
        } else if svc::questions.len > 0 {
            var question = svc::questions[0];
            row.push('[');
            for i in question.count {
                var message: u8[>..] = [];
                var options: u8[>..] = [];
                question.choice = i;
                if i > 0 { svc::read_question(question, message, options, row); }
                else {
                    var action: u8[>..] = [];
                    svc::read_question(question, message, options, action);
                    json::format_string(row, message);
                    row.push(',');
                    row.append(action);
                }
                if i+1 < question.count { row.push(','); }
            }
            row.push(']');
            svc::answer_question(false);
        } else if svc::result.show_document {
            json::format_string(row, svc::result.url);
        } else { row.append("null"); }
        var text: u8[>..] = [];
        let severity, present = event::receive(svc::messages, text);
        if present {
            format(row, ",[", if severity == event::Severity.Error { 3 } else if severity == event::Severity.Warning { 2 } else { 1 }, ",");
            json::format_string(row, text);
            row.push(']');
        } else { row.append(",null"); }
        let refresh = event::due(c.client.all_pulls, rpc::now());
        format(row, ",", c.files.watchers.len, ",", refresh, "]");
        print(row);
        svc::clear_result();
    }
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    lsp::reset(c.files);
    svc_pool::clear(c.client.settings);
    assert_reusable(lsp::watcher_pool);
}

fn lsp_progress_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    var peer = svc::Process {};
    let c = svc::Connection { peer.client, peer.wire, peer.files };
    c.client.offers = lsp::offer_bit(lsp::Method.DocumentDiagnostic);
    c.wire.handle = 1;
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var doc: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, doc, decoded);
        assert(err.len == 0);
        c.client.id = rpc::integer(root, "server");
        svc_pool::set(c.client.name, if c.client.id == 1 { "rust" } else { "lint" });
        svc::prompt_active(rpc::boolean(root, "prompt"));
        svc::preferences.progress = rpc::boolean(root, "show");
        let params .= json::member(root, "params");
        var reply: i64 = 0;
        if rpc::boolean(root, "create") {
            let count = c.wire.packets.len;
            svc::language_request(c, json::member(root, "server"), "window/workDoneProgress/create", params);
            assert(c.wire.packets.len == count+1);
            let data = rpc::packet_data(rpc::packets(c.wire)[count]);
            if find(data, "\"error\"") >= 0 {
                assert(find(data, "\"code\":-32700") >= 0 && find(data, "Malformed method call: window/workDoneProgress/create") >= 0);
                reply = -1;
            } else {
                assert(find(data, "\"result\":null") >= 0);
                reply = 1;
            }
        } else { svc::language_notification(c, "$/progress", params); }
        var active = 0;
        var started = false;
        for task in svc::progress {
            if task.provider != c.client.id { continue; }
            active++;
            if task.started >= 0 { started = true; }
        }
        let refresh = event::due(c.client.all_pulls, rpc::now());
        var status: u8[>..] = [];
        let _, present = event::receive(svc::messages, status);
        assert(event::pending(svc::messages) == 0);
        var row: u8[>..] = [];
        format(row, "[", reply, ",", active, ",", started, ",", refresh, ",");
        if present { json::format_string(row, status); } else { row.append("null"); }
        row.push(']');
        print(row);
    }
    c.wire.handle = 0;
    rpc::disconnect(c.wire);
    svc_pool::clear(c.client.name);
    svc::clear_progress();
    assert_reusable(svc::work_bytes);
}

// Read the actual frame and scope references from each outgoing packet.
fn request_reference(packet: rpc::Packet, key: const u8[:], out: u8[>..]&) {
    let _, body, ok = split_once(rpc::packet_data(packet), "\r\n\r\n");
    assert(ok);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root, error = json::parse(body, nodes, strings);
    assert(error.len == 0);
    rpc::value(out, json::member(json::member(root, "arguments"), key));
}

// Exercise the outgoing editor commands, then compare the bodies of the
// framed requests in wire order. Initialization used sequence number one.
fn packet_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    var counter = 1;
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var doc: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, doc, decoded);
        assert(err.len == 0);
        let wire .= dap::wire();
        wire.handle = 1;
        wire.seq = counter;
        let s .= dap::session();
        var params: u8[>..] = [];
        rpc::value(params, json::member(root, "params"));
        svc_pool::set(s.params, params);
        s.request = if rpc::boolean(root, "launch") { dap_types::Command.Launch } else { dap_types::Command.Attach };
        s.can_configure = true;
        s.can_restart = true;
        s.can_terminate = true;
        s.can_log = true;
        s.can_condition = true;
        dap::initialized(null);
        dap::configure_breakpoints();
        let source = dap::ensure_source(rpc::string(root, "file"));
        var item .= rpc::first(json::member(root, "points"));
        while item {
            let row, _ = json::as_u64(json::member(item, "line"));
            let col, present = json::as_u64(json::member(item, "column"));
            let condition = dap::store(dap::points.data, rpc::string(item, "condition"));
            let log = dap::store(dap::points.data, rpc::string(item, "logMessage"));
            dap::points.entries.push(dap::Breakpoint {
                source: source, line: row-1, column: col, has_column: present, condition: condition, log: log, ..
            });
            item .= item.next;
        }
        dap::set_breakpoints(source);
        params.clear();
        rpc::value(params, json::member(root, "filters"));
        svc_pool::set(s.exceptions, params[1..params.len-1]);
        s.can_exceptions = true;
        dap::set_exceptions(true);
        s.thread = rpc::integer(root, "thread");
        s.has_thread = true;
        dap::request_threads(rpc::Purpose.Command);
        dap::stack_trace(s.thread);
        s.stage = dap::Stage.Paused;
        s.selected = 0;
        let frame, _ = json::as_u64(json::member(root, "frame"));
        svc_pool::push(dap::frame_pool, s.frames, dap::Frame {
            id: frame, name: dap::Field {}, path: dap::Field {}, line: 0, col: 0, ..
        });
        dap::request_variables();
        let reference, _ = json::as_u64(json::member(root, "reference"));
        assert(dap::fetch_variables(reference, 0));
        dap::evaluate(rpc::string(root, "expr"));
        dap::pause_thread(s.thread);
        for command in [dap_types::Command.Continue, dap_types::Command.Next,
                        dap_types::Command.StepIn, dap_types::Command.StepOut] {
            s.stage = dap::Stage.Paused;
            dap::step(command);
        }
        // The configuration round has completed by the time we restart.
        while wire.pending.len > 0 { let _ = rpc::take_request(wire, rpc::pending(wire)[0].id); }
        dap::restart();
        dap::terminate();
        s.stage = dap::Stage.Running;
        dap::dispatch_event(dap_types::Event.Terminated, root);
        assert(wire.packets.len == 17);
        for packet in rpc::packets(wire) {
            let _, body, ok = split_once(rpc::packet_data(packet), "\r\n\r\n");
            assert(ok);
            print(body);
        }
        counter = wire.seq;
        wire.handle = 0;
        dap::reset();
        dap::points.entries.clear();
        dap::points.sources.clear();
        dap::points.data.clear();
        while event::pending(svc::messages) > 0 { svc::clear_result(); let _ = svc::present(); }
    }
}

fn variable_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var doc: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, doc, decoded);
        assert(err.len == 0);
        let id, _ = json::as_u64(json::member(root, "frame"));
        svc::clear_result();
        let wire .= dap::wire();
        wire.handle = 1;
        wire.seq = 0;
        dap::session().stage = dap::Stage.Paused;
        dap::session().has_thread = true;
        dap::session().selected = 0;
        svc_pool::push(dap::frame_pool, dap::session().frames, dap::Frame {
            id: id, name: dap::Field {}, path: dap::Field {}, line: 0, col: 0, ..
        });
        dap::request_variables();
        var out: u8[>..] = [];
        out.append("[[");
        assert(wire.packets.len == 1);
        request_reference(rpc::packets(wire)[0], "frameId", out);
        let scope = rpc::take_request(wire, 1);
        let body .= json::member(root, "scopes");
        if rpc::nonnull(body) { dap::dispatch_response(scope, body); }
        else { dap::dispatch_error(scope, "scope unavailable"); }
        let responses .= json::member(root, "responses");
        var first = 1;
        while first < wire.packets.len {
            let end = wire.packets.len;
            assert(end-first <= 4);
            for i in first..end {
                out.push(',');
                request_reference(rpc::packets(wire)[i], "variablesReference", out);
            }
            for i in end-first {
                let seq = rpc::packets(wire)[end-i-1].request;
                let meta = rpc::take_request(wire, seq);
                let result .= rpc::nth(responses, meta.subject);
                if rpc::nonnull(result) { dap::dispatch_response(meta, result); }
                else { dap::dispatch_error(meta, "scope unavailable"); }
            }
            first = end;
        }
        assert(wire.pending.len == 0);
        out.append("],");
        var status: u8[>..] = [];
        var failed = false;
        while event::pending(svc::messages) > 0 {
            let level, _ = event::receive(svc::messages, status);
            if level == event::Severity.Error { failed = true; }
        }
        if failed { out.append("null"); }
        else { json::format_string(out, svc::result.popup); }
        out.push(']');
        print(out);
        wire.handle = 0;
        dap::reset();
    }
    assert_reusable(dap::scope_pool);
    assert_reusable(dap::field_pool);
}

fn position_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var doc: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, doc, decoded);
        assert(err.len == 0);
        let text = rpc::string(root, "text");
        let body .= json::member(root, "body");
        hx::invalidate_lines();
        hx::index_lines(text, 1);
        dap::receive_stack(body, 9);
        for frame in svc_pool::view(dap::frame_pool, dap::session().cached_frames) {
            let r = dap::frame_range(frame, text, 1);
            assert(r == dap::frame_range(frame, text));
            print(frame.id, " ", r.anchor, " ", r.head);
        }
        dap::clear_stack();
    }
}

fn breakpoint_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    dap::session().stage = dap::Stage.Running;
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var doc: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, doc, decoded);
        assert(err.len == 0);
        if rpc::boolean(root, "clear") {
            dap::points.data.clear();
            dap::points.entries.clear();
            dap::points.sources.clear();
        }
        let body .= json::member(root, "body");
        let target, reply = json::as_string(json::member(root, "reply"));
        if reply {
            let index = dap::ensure_source(target);
            let sync .= dap::source_sync(index);
            sync.pending = true;
            sync.requested_revision = dap::points.sources[index].revision;
            dap::dispatch_response(rpc::Request { id: 1, command: dap_types::Command.SetBreakpoints, subject: index,
                                                  generation: sync.generation, .. }, body);
        } else { dap::dispatch_event(dap_types::Event.Breakpoint, body); }
        var status: u8[>..] = [];
        let _, present = event::receive(svc::messages, status);
        assert(event::pending(svc::messages) == 0);
        var row: u8[>..] = [];
        row.push('[');
        if present && !reply { json::format_string(row, status); } else { row.append("null"); }
        row.append(",[");
        var key .= rpc::first(json::member(root, "paths"));
        var index = 0;
        var comma = false;
        while key {
            let source = dap::find_source(rpc::text(key));
            for point in dap::points.entries {
                if point.source != source { continue; }
                if comma { row.push(','); }
                comma = true;
                format(row, "[", index, ",");
                if point.has_id { format(row, point.id); } else { row.append("null"); }
                format(row, ",", point.verified, ",");
                if point.has_message { json::format_string(row, dap::field(dap::points.data, point.message)); }
                else { row.append("null"); }
                format(row, ",", point.line, ",");
                if point.has_column { format(row, point.column); } else { row.append("null"); }
                row.push(']');
            }
            key .= key.next;
            index++;
        }
        row.append("]]");
        print(row);
    }
    dap::reset();
}

fn thread_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    dap::session().stage = dap::Stage.Running;
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var doc: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, doc, decoded);
        assert(err.len == 0);
        if rpc::boolean(root, "resume") { dap::session().stage = dap::Stage.Resuming; }
        dap::receive_event(root);
        if dap_wire::decode(dap_wire::Tag.ThreadsResponse, root) { dap::receive_threads(root, rpc::Purpose.Refresh); }
        var status: u8[>..] = [];
        let _, present = event::receive(svc::messages, status);
        assert(event::pending(svc::messages) == 0);
        var row: u8[>..] = [];
        row.push('[');
        if present { json::format_string(row, status); } else { row.append("null"); }
        row.push(',');
        if dap::session().has_thread { format(row, dap::session().thread); } else { row.append("null"); }
        format(row, ",", dap::session().thread_states.len, ",[");
        var key .= rpc::first(json::member(root, "ids"));
        while key {
            json::format_string(row, dap::thread_state(rpc::number(key)));
            key .= key.next;
            if key { row.push(','); }
        }
        row.append("]]");
        print(row);
    }
    dap::reset();
    assert_reusable(dap::thread_pool);
    assert_reusable(dap::reason_pool);
    assert_reusable(dap::reason_bytes);
    assert(dap::thread_reasons.count == 0);
}

fn progress_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        dap::session().stage = dap::Stage.Running;
        dap::dispatch(line);
        var status: u8[>..] = [];
        let _, present = event::receive(svc::messages, status);
        assert(event::pending(svc::messages) == 0);
        var row: u8[>..] = [];
        format(row, "[", dap::session().progress.len, ",");
        if present { json::format_string(row, status); } else { row.append("null"); }
        row.push(']');
        print(row);
    }
    dap::reset();
    assert_reusable(dap::progress_pool);
    assert_reusable(dap::progress_bytes);
}

let FILE_CHANGES = [lsp::FileChange.Created, lsp::FileChange.Changed, lsp::FileChange.Deleted];

fn file_interest_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::WireNode[>..] = [];
        var strings: u8[>..] = [];
        let root, error = json::parse(line, nodes, strings);
        assert(error.len == 0);
        var watchers = lsp::Watchers {};
        var entry .= rpc::first(json::member(root, "events"));
        while entry {
            let id = rpc::string(entry, "id");
            if json::member(entry, "watchers") { lsp::register(watchers, id, entry); }
            else { lsp::unregister(watchers, id); }
            entry .= entry.next;
            if entry {
                for change in FILE_CHANGES { let _ = lsp::watched(watchers, "/src/bin/__missing__.test", change); }
            }
        }
        var outputs: u8[>..] = [];
        var path .= rpc::first(json::member(root, "paths"));
        while path {
            let name = rpc::text(path);
            for directory in [false, true] {
                outputs.push(if lsp::has_interest(root, name, directory) { '1' } else { '0' });
            }
            for change in FILE_CHANGES {
                outputs.push(if lsp::watched(watchers, name, change) { '1' } else { '0' });
            }
            path .= path.next;
        }
        print(outputs);
        lsp::reset(watchers);
    }
}

fn workspace_argument_cases() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::WireNode[>..] = [];
        var strings: u8[>..] = [];
        let root, error = json::parse(line, nodes, strings);
        assert(error.len == 0);
        var out: u8[>..] = [];
        var problem: u8[>..] = [];
        if !svc::workspace_arguments(rpc::text(root), out, problem) {
            out.clear();
            json::format_string(out, problem);
        }
        print(out);
    }
}

fn main() {
    if arg_count() > 1 {
        let av = args();
        if av[1] == "--client-requests" { client_request_cases(); return; }
        if av[1] == "--lsp-progress" { lsp_progress_cases(); return; }
        if av[1] == "--dap-breakpoints" { breakpoint_cases(); return; }
        if av[1] == "--dap-positions" { position_cases(); return; }
        if av[1] == "--dap-variables" { variable_cases(); return; }
        if av[1] == "--dap-packets" { packet_cases(); return; }
        if av[1] == "--dap-threads" { thread_cases(); return; }
        if av[1] == "--dap-progress" { progress_cases(); return; }
        if av[1] == "--file-interest" { file_interest_cases(); return; }
        if av[1] == "--workspace-arguments" { workspace_argument_cases(); return; }
        if av[1] == "--debug-templates" { debug_template_cases(); return; }
        if av[1] == "--debug-addresses" { debug_address_cases(); return; }
        if av[1] == "--diagnostic-sources" { diagnostic_source_cases(); return; }
        if av[1] == "--snippets" { snippet_cases(); return; }
        if av[1] == "--path-worker" && av.len == 3 { test_path_worker(av[2]); return; }
        if av[1] == "--transport" && av.len == 3 { test_full_transport(av[2]); return; }
        if av[1] == "--dap-background" && av.len == 5 { test_background_dap(av[2], av[3], av[4]); return; }
        if av[1] == "--status" { dump_status(av[2], av.len > 3); return; }
        if av[1] == "--hunks" || av[1] == "--changes" { hunk_cases(av[1] == "--changes"); return; }
    }
    var sessions: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_SESSIONS", sessions) { test_sessions(sessions); return; }
    var workspaces: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_WORKSPACES", workspaces) { test_workspaces(workspaces); return; }
    var pull: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_PULL", pull) { test_pull(pull); return; }
    var interleaved: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_ASYNC_SAVE", interleaved) { test_async_save(interleaved); return; }
    var save: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_SAVE", save) { test_save_chain(save); return; }
    var directory: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_DOCUMENTS", directory) { test_open_documents(directory); return; }
    var python_file: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_PYLSP", python_file) { test_pylsp(python_file); return; }
    var pair: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_PAIR", pair) { test_multiple_providers(pair); return; }
    test_registry();
    test_events();
    test_diff();
    test_random_diff();
    test_hunks();
    var repository: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_REPOSITORY", repository) { test_repository(repository); }
    test_framing();
    test_jsonrpc();
    test_transport();
    test_snapshot_escapes();
    test_snapshot_measurement();
    test_positions();
    test_compact_indexes();
    test_edits();
    test_diagnostics();
    test_diagnostic_positions();
    test_diagnostic_lines();
    test_diagnostic_viewport();
    test_snippet_parser();
    test_snippets();
    test_git_shifted_lines();
    test_git_commands();
    test_completions();
    test_server_config();
    test_client();
    test_file_events();
    test_change_records();
    test_progress();
    test_work_done();
    test_connections();
    test_service_responses();
    test_symbols();
    if repository.len > 0 { test_language_server(repository); }
    test_adapter_config();
    if repository.len > 0 { test_adapter(repository); }
    var remote: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_DAP_ADDR", remote) { test_debugpy(remote); }
    test_breakpoint_revisions();
    test_dap_generation();
    test_dap_wire_response();
    var child: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_DAP_CHILD", child) { test_reverse_dap(child); }
    test_language_filters();
    test_nested_completions();
    test_saved_documents();
    test_signature_labels();
    test_terminal_disabled();
    test_language_options();
    test_word_context();
    test_word_index();
    test_document_words();
    test_scratch_words();
    var launcher: u8[>..] = [];
    if env("GOOSE_HELIX_TEST_DAP_SPAWN", launcher) { test_spawned_adapter(repository, launcher); }
    test_save_options();
    test_apply_results();
    test_language_previews();
    test_preview_replacement();
    test_parameter_prompts();
    test_dialog_menu();
    test_word_preview();
    test_completion_rank();
    test_completion_pages();
    test_large_completion_menu();
    test_completion_styles();
    test_resolved_completion();
    test_path_prefix();
    test_path_scores();
    test_path_edits();
    test_completion_shifts();
    test_refilter_completion();
    test_thread_cache();
    test_signed_threads();
    test_dynamic_symbols();
    test_tag_queries();
    test_tag_worker();
    test_persistent_diagnostics();
    test_diagnostic_picker_merge();
    test_pool_replacement();
    test_incoming();
    test_incoming_transport();
    test_ready_reports();
    test_diagnostic_order();
    test_large_diagnostic_merge();
    test_large_diagnostic_label();
    test_large_diagnostic_metadata();
    test_persistent_metadata_replay();
    test_large_persistent_value();
    test_persistent_batches();
    test_large_provider_lists();
    test_large_annotations();
    test_highlight_views();
    test_completion_order();
    test_dap_locations();
    test_breakpoint_prompts();
    test_dap_restarts();
    test_large_diffs();
    test_background_diffs();
    test_link_ranges();
    test_dap_lifecycle();
    test_invalid_adapter_config();
    test_document_colors();
    test_inlay_views();
    test_format_settings();
    test_save_capabilities();
    test_transactions();
    test_incremental_changes();
    test_incremental_stream();
    print("Service tests passed");
}

fn configure_adapter(c: dap::Config&, name: const u8[:], source: const u8[:]) {
    var user = toml::Tree {};
    var err: u8[>..] = [];
    assert(langconfig::add(user, source, err));
    if langconfig::validate(user, c.error) { dap::configure(c, name, user); }
}

var default_services = toml::Tree {};

fn service_source(user: toml::Tree&, source: const u8[:]) {
    var err: u8[>..] = [];
    assert(langconfig::add(user, source, err));
}
