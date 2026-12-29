// The same non-interactive entry point used by hx review.
import term.review;

fn main() {
    let argv = args();
    let code = review::run(argv[1..]);
    if code != 0 { exit(code); }
}
