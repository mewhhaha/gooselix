// Directory review summaries and cleanup. Avoid descending into symlinks,
// .git and target. Always re-check eligibility under the sidecar lock.
namespace review;

import term.review.store;
import stdx.remove;

root struct Paths {
    data: u8[>..] = [],
    items: Field[>..] = [],
}

fn path_at(paths: const Paths&, i: i64) -> const u8[:] { field(paths.data, paths.items[i]) }

fn collect(paths: Paths&, name: const u8[:]) {
    let v = store(paths.data, name);
    paths.items.push(v);
}

fn review_paths(root: const u8[:], include_locks: bool, files: Paths&, err: u8[>..]&) -> bool {
    var dirs = Paths {};
    collect(dirs, root);
    var i = 0;
    while i < dirs.items.len {
        var dir: u8[>..] = [];
        dir.append(path_at(dirs,i));
        var target: u8[>..] = [];
        if i == 0 && !path::resolve_target(dir,target) {
            format(err,"Cannot scan ",dir);
            return false;
        }
        let source = if i == 0 { target[..] } else { dir[..] };
        let ok = disk::every_entry_with_type(source,path::metadata(source)) { name,kind =>
            let sidecar = (ends_with(name,SUFFIX) && name.len > SUFFIX.len) ||
                          (include_locks && ends_with(name,LOCK_SUFFIX));
            if kind == disk::DT_DIR || kind == disk::DT_UNKNOWN || (sidecar && kind == disk::DT_REG) {
                var file: u8[>..] = [];
                path::join(dir,name,file);
                let mode = if kind == disk::DT_UNKNOWN { (path::metadata(file,false).mode >> 12) & 15 }
                           else { kind as i64 };
                if mode == disk::DT_DIR {
                    if name != ".git" && name != "target" { collect(dirs,file); }
                } else if mode == disk::DT_REG && sidecar {
                    if !encoding::valid_utf8(file) {
                        err.append("Review path cannot be represented in JSON: ");
                        encoding::append_lossy(file,err);
                        return false;
                    }
                    collect(files,file);
                }
            }
            true
        };
        if !ok {
            if err.len == 0 { format(err,"Cannot scan ",dir); }
            return false;
        }
        i++;
    }
    sort(files.items) { a, b => path::component_order(field(files.data, a), field(files.data, b)) < 0 };
    true
}

struct Counts { reviews: i64 = 0, threads: i64 = 0, resolved: i64 = 0 }

fn counts(out: u8[>..]&, totals: Counts) {
    format(out, ",\"review_count\":", totals.reviews, ",\"thread_count\":", totals.threads,
           ",\"open_threads\":", totals.threads - totals.resolved, ",\"resolved_threads\":", totals.resolved);
}

fn summary(file: const u8[:], all: bool, totals: Counts&, out: u8[>..]&, err: u8[>..]&) -> bool {
    var s = Store {};
    var detail: u8[>..] = [];
    if !load(file, s, detail) { format(err, "Cannot load ", file, ": ", detail); return false; }
    var done = 0;
    for thread in s.threads { if thread.resolved { done++; } }
    out.append("{\"source\":");
    json::format_string(out, file[..file.len - SUFFIX.len]);
    out.append(",\"sidecar\":");
    json::format_string(out, file);
    out.append(",\"active_review\":");
    opt_str(s, out, s.active);
    counts(out, Counts { s.reviews.len, s.threads.len, done });
    if all { out.append(",\"reviews\":"); write_reviews(s, out); }
    out.push('}');
    totals.reviews += s.reviews.len;
    totals.threads += s.threads.len;
    totals.resolved += done;
    true
}

fn status(args: const Arguments&, out: u8[>..]&, err: u8[>..]&) -> bool {
    var files = Paths {};
    if !review_paths(args.source, false, files, err) { return false; }
    var totals = Counts {};
    out.append("{\"root\":");
    json::format_string(out, args.source);
    out.append(",\"files\":[");
    for i in files.items.len {
        if i > 0 { out.push(','); }
        if !summary(path_at(files, i), has(args, "all"), totals, out, err) { return false; }
    }
    format(out, "],\"totals\":{\"file_count\":", files.items.len);
    counts(out, totals);
    out.append("}}");
    true
}

fn eligible(s: const Store&, resolved: bool) -> bool {
    for entry in s.threads { if !resolved || !entry.resolved { return false; } }
    true
}

fn includes(paths: const Paths&, file: const u8[:]) -> bool {
    var lo = 0;
    var hi = paths.items.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        let cmp = path::component_order(path_at(paths, mid), file);
        if cmp < 0 { lo = mid + 1; }
        else if cmp == 0 { return true; }
        else { hi = mid; }
    }
    false
}

fn remove_if_eligible(file: const u8[:], s: const Store&, resolved: bool, removed: bool&, err: u8[>..]&) -> bool {
    if !path::regular(path::metadata(file, false)) || !eligible(s, resolved) { return true; }
    removed = delete_file(file);
    if !removed { format(err, "Cannot remove ", file); }
    removed
}

fn clean_sidecar(candidates: const Paths&, file: const u8[:], dry_run: bool, resolved: bool,
                 err: u8[>..]&) -> bool {
    var store = Store {};
    if !load(file, store, err) || !eligible(store, resolved) { return false; }
    if dry_run { return true; }
    var removed = false;
    let ok = transaction(file, err) { s => remove_if_eligible(file, s, resolved, removed, err) };
    if !ok || !removed { return false; }
    var lock: u8[>..] = [];
    format(lock, file, ".lock");
    if !includes(candidates, lock) { let _ = clean_orphan_lock(lock, false, err); }
    true
}

fn clean(args: const Arguments&, out: u8[>..]&, err: u8[>..]&) -> bool {
    let dry_run = has(args, "dry-run");
    let resolved = has(args, "resolved");
    var files = Paths {};
    var paths = Paths {};
    if !review_paths(args.source, true, files, err) { return false; }
    for i in files.items.len {
        let file = path_at(files, i);
        if ends_with(file, LOCK_SUFFIX) {
            if (dry_run && includes(paths, file[..file.len - 5])) || clean_orphan_lock(file, dry_run, err) {
                collect(paths, file);
            }
        } else if clean_sidecar(files, file, dry_run, resolved, err) { collect(paths, file); }
        if err.len > 0 { return false; }
    }
    out.append(if dry_run { "{\"would_remove\":[" } else { "{\"removed\":[" });
    for i in paths.items.len {
        if i > 0 { out.push(','); }
        json::format_string(out, path_at(paths, i));
    }
    out.append("]}");
    true
}
