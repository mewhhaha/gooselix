// Process retirement shared by Git plumbing and CPU diff tasks. Canceling
// work never waits for a child on the interactive path.
namespace vcs;

import platform.worker;

var retiring: i64[>..] = [];

fn retire_child(pid: i64, group: bool = false) {
    unix::retire_child(retiring, pid, group);
}

fn reap_jobs(wait: bool = false) {
    unix::reap_children(retiring, wait);
}
