namespace comments;
import stdx.token_list;

let DEFAULT_BLOCKS = "/*\xff*/\xff";

// Return -1 for no match. A match of length zero still takes precedence
// over falling back to the primary token when toggling line comments.
fn leader(line: const u8[:], data: const u8[:]) -> i64 {
    var longest = -1;
    var at = 0;
    while at < data.len {
        let token = token_list::next(data, at);
        if token.len > longest && starts_with(line, token) { longest = token.len; }
    }
    return longest;
}
