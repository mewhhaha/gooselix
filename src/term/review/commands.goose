// helix-term/src/review.rs. All mutation happens under the same advisory
// lock as the editor. Source files are only ever opened for reading.
namespace review;

import term.review.store;
import term.review.anchor;
import vcs.git;

fn revision_error(file: const u8[:], target: const u8[:], err: u8[>..]&) -> bool {
    var root: u8[>..] = [];
    let dir = path::parent(file);
    if !vcs::get_root(dir, root) {
        format(err, "failed to discover git repo: Could not find a git repository in '", dir, "' or in any of its parents");
        return false;
    }
    var head: u8[>..] = [];
    if !vcs::get_head_commit(file, head) {
        var branch: u8[>..] = [];
        if vcs::git_line(dir, "symbolic-ref\x00HEAD", branch) {
            format(err, "Branch '", branch, "' does not have any commits");
            return false;
        }
    }
    var commit: u8[>..] = [];
    if !vcs::resolve(dir, target, commit) {
        format(err, "Cannot resolve Git revision '", target, "': couldn't parse revision: \"", target,
               "\": The ref partially named \"", target, "\" could not be found");
    } else { format(err, "Cannot read Git revision '", target, "'"); }
    false
}

fn base_text(args: const Arguments&, s: const Store&, entry: Session, encoding_name: const u8[:],
             out: u8[>..]&, err: u8[>..]&) -> bool {
    let commit = if entry.snapshot.base_commit.a < 0 { entry.target } else { entry.snapshot.base_commit };
    var bytes: u8[>..] = [];
    if !vcs::get_revision_file(args.source, text(s, commit), bytes) {
        return revision_error(args.source, text(s, commit), err);
    }
    var name: u8[>..] = [];
    var bom = false;
    if !encoding::decode(bytes, encoding_name, out, name, bom) { return fail(err, "Cannot decode base file"); }
    true
}

fn select_session(args: const Arguments&, s: Store&, revision: const vcs::ReviewRevision&,
                  hash: const u8[:], base_hash: const u8[:], out: u8[>..]&) -> bool {
    let snapshot = Snapshot {
        target_commit: put(s, revision.target_commit),
        base_commit: put(s, revision.base_commit),
        head_commit: put(s, revision.head_commit),
        content_hash: put(s, hash), base_content_hash: put(s, base_hash),
    };
    let target = put(s, option(args, "target", "HEAD"));
    let branch = if revision.branch.len > 0 { put(s, revision.branch) } else { Field {} };
    let pr = if has(args, "pr") { put(s, option(args, "pr")) } else { Field {} };
    let review = new_session(s, target, branch, pr, snapshot);
    let index = select(s, review);
    out.append("{\"source\":");
    json::format_string(out, args.source);
    out.append(",\"review\":");
    write_session(s, out, s.reviews[index]);
    out.push('}');
    true
}

fn start(args: const Arguments&, path: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    var input: u8[>..] = [];
    var name: u8[>..] = [];
    if !source_text(args.source, input, name, err) { return false; }
    var base: u8[>..] = [];
    var raw: u8[>..] = [];
    var revision = vcs::ReviewRevision {};
    let target = option(args, "target", "HEAD");
    if !vcs::get_review_base(args.source, target, revision, raw) {
        return revision_error(args.source, target, err);
    }
    var encoding_name: u8[>..] = [];
    var bom = false;
    if !encoding::decode(raw, name, base, encoding_name, bom) { return fail(err, "Cannot decode base file"); }
    var hash: u8[>..] = [];
    var base_hash: u8[>..] = [];
    wrt::sha256_hex(input, hash);
    wrt::sha256_hex(base, base_hash);
    return transaction(path, err) { s => select_session(args, s, revision, hash, base_hash, out) };
}

fn add_finding(args: const Arguments&, s: Store&, input: const u8[:], encoding_name: const u8[:],
               message: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    let selected = selected_review(s, args, err);
    if selected < 0 { return false; }
    let entry = s.reviews[selected];
    let snapshot = entry.snapshot;
    var hash: u8[>..] = [];
    wrt::sha256_hex(input, hash);
    if hash != text(s, snapshot.content_hash) {
        return fail(err, "Source changed since review start; start the review again before adding findings");
    }
    if has(args, "expected-hash") && option(args, "expected-hash") != hash {
        return fail(err, "Reviewed file hash does not match --expected-hash");
    }
    var current: u8[>..] = [];
    if !vcs::get_head_commit(args.source, current) { return revision_error(args.source, "HEAD", err); }
    if current != text(s, snapshot.head_commit) {
        return fail(err, "HEAD changed since review start; start the review again before adding findings");
    }
    if has(args, "expected-head") && option(args, "expected-head") != current {
        return fail(err, "HEAD does not match --expected-head");
    }
    let side = option(args, "side", "current");
    var base: u8[>..] = [];
    if side == "base" {
        if !base_text(args, s, entry, encoding_name, base, err) { return false; }
        if snapshot.base_content_hash.a >= 0 && !hash_matches(base, text(s, snapshot.base_content_hash)) {
            return fail(err, "Base content changed; re-run hx review start before adding findings");
        }
    } else if side != "current" { return fail(err, "--side must be current or base"); }
    let selection = if side == "base" { base[..] } else { input };
    var index = Index {};
    index_text(selection, index);
    let start, end = line_range(selection, index, args, err);
    if start < 0 { return false; }
    if side == "base" {
        var hunks: vcs::Hunk[>..] = [];
        if !vcs::diff_hunks(base, input, hunks) { return fail(err, "File is too large to diff"); }
        if !base_line_visible(base, index, hunks, start) {
            return fail(err, "Base-side comments must start on a removed or replaced line; use --side current for unchanged lines");
        }
    }
    let quote = option(args, "quote");
    if quote.len > 0 && find(selection[byte_at(selection, index, start)..byte_at(selection, index, end)], quote) < 0 {
        return fail(err, "Quoted code does not match the selected range");
    }
    let reference = if side == "base" { entry.target } else { Field {} };
    let anchor = new_anchor(s, selection, index, start, end, reference);
    var latest: u8[>..] = [];
    var name: u8[>..] = [];
    if !source_text(args.source, latest, name, err) { return false; }
    if !hash_matches(latest, hash) { return fail(err, "Source changed while preparing the finding; retry"); }
    var reviewer: u8[>..] = [];
    author(args, reviewer);
    let id = add(s, selected, anchor, reviewer, message, err);
    if id < 0 { return false; }
    out.append("{\"review_id\":");
    opt_str(s, out, entry.id);
    out.append(",\"thread\":");
    write_thread(s, out, s.threads[id]);
    out.push('}');
    true
}

fn edit_thread(args: const Arguments&, s: Store&, message: const u8[:],
               out: u8[>..]&, err: u8[>..]&) -> bool {
    let command = args.command[..];
    var index = -1;
    out.push('{');
    if command == "edit" || command == "remove" {
        let id = number(args, "message", err);
        if id < 0 { return false; }
        let which, item = message_thread(s, id);
        if command == "remove" {
            if which < 0 { return fail(err, "Review comment no longer exists"); }
            remove(s, which, item);
            format(out, "\"removed_message\":", id, "}");
            return true;
        }
        if which < 0 { format(err, "Unknown review message ", id); return false; }
        set_text(s, item, message);
        index = which;
    } else {
        let id = number(args, "thread", err);
        if id < 0 { return false; }
        index = thread(s, id);
        if command == "reply" {
            if index < 0 { format(err, "Unknown review thread ", id); return false; }
            var reviewer: u8[>..] = [];
            author(args, reviewer);
            let fresh = reply(s, index, reviewer, message, err);
            if fresh < 0 { return false; }
            format(out, "\"message_id\":", fresh, ",");
        } else {
            if index < 0 { return fail(err, "Unknown review thread"); }
            resolve(s, index, command == "resolve");
        }
    }
    out.append("\"thread\":");
    write_thread(s, out, s.threads[index]);
    out.push('}');
    true
}

fn mutate(args: const Arguments&, path: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    let command = args.command[..];
    if command == "start" { return start(args, path, out, err); }
    var input: u8[>..] = [];
    var name: u8[>..] = [];
    if command == "add" && !source_text(args.source, input, name, err) { return false; }
    var message: u8[>..] = [];
    if (command == "add" || command == "reply" || command == "edit") && !body(args, message, err) { return false; }
    if command == "add" {
        return transaction(path, err) { s => add_finding(args, s, input, name, message, out, err) };
    }
    return transaction(path, err) { s => edit_thread(args, s, message, out, err) };
}
