// helix-term/src/review.rs. This path does not start a terminal, language
// server or debug adapter. All side effects are local review files.
namespace review;

import term.review.list;
import term.review.directory;

fn execute(args: const Arguments&, out: u8[>..]&, err: u8[>..]&) -> bool {
    if args.command == "status" { return status(args, out, err); }
    if args.command == "clean" { return clean(args, out, err); }
    var path: u8[>..] = [];
    sidecar_path(args.source, path);
    if args.command == "list" { return list(args, path, out, err); }
    return mutate(args, path, out, err);
}

fn run(argv: u8[:][:]) -> i32 {
    var args = Arguments {};
    var err: u8[>..] = [];
    var result: u8[>..] = [];
    if parse(argv, args, err) {
        if args.help { let _ = unix::write_all(1, HELP); return 0; }
        var compact: u8[>..] = [];
        if execute(args, compact, err) {
            if pretty(compact, result, true) {
                if unix::write_all(1, result) { return 0; }
                return 1;
            }
            err.append("Cannot encode review output");
        }
    }
    result.clear();
    result.append("{\"error\":");
    json::format_string(result, err);
    result.append("}\n");
    let _ = unix::write_all(2, result);
    return 1;
}
