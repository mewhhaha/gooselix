// Git is Helix's built-in diff provider.
namespace vcs;

import vcs.git;
import vcs.diff.worker;

fn prepare_vcs(path: const u8[:], base: u8[>..]&, head: u8[>..]&, trusted: bool = false) -> bool {
    if path.len == 0 || !get_current_head_name(path, head) { return false; }
    return get_diff_base(path, base, trusted);
}
