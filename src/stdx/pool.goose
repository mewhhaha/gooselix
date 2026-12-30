// Preflight a slice_pool allocation before a potentially large append.
// All lengths, including the caller's stack budget, count elements.
namespace pooled;

import slice_pool;
import slice_pool_internal;

fn fits<T>(pool: const slice_pool<T>&, n: i64, limit: i64, start: i64 = 0, old: i64 = 0) -> bool {
    if n < 0 || n > limit { return false; }
    if n <= old || n <= limit - pool.items.len { return true; }
    if old > 0 && start + old == pool.items.len { return n <= limit - start; }
    if pool.nodes.len == 0 { return false; }

    // Only the slow path near capacity needs to consider fragmentation.
    // Ask the standard allocator where it would put this run on a copy
    // of its free list, keeping all live spans and their contents intact.
    var nodes: slice_pool_detail::node[>..] = [];
    nodes.append(pool.nodes);
    var tree = pool.tree;
    let at = if old == 0 { slice_pool_detail::place(nodes, tree, pool.items.len, n) }
             else { slice_pool_detail::regrow(nodes, tree, pool.items.len, start, old, n) };
    at >= 0 && at <= limit - n
}

// Replace a run with external string fragments, without first filling the
// new run with default values. None of the fragments may point into pool.
// Every byte of the placed run is initialized, including across its old end.
// A negative result leaves the previous run and all fragments unchanged.
fn replace_bytes(pool: slice_pool<u8>&, start: i64, old: i64, parts: const u8[:][:],
                 limit: i64) -> i64 {
    var size = 0;
    for part in parts { size += part.len; }
    if !fits(pool, size, limit, start, old) { return -1; }
    var at = start;
    if size <= old {
        slice_pool_detail::release_run(pool.nodes, pool.tree, start + size, old - size);
    } else if old == 0 {
        at = slice_pool_detail::place(pool.nodes, pool.tree, pool.items.len, size);
    } else if start + old != pool.items.len {
        at = slice_pool_detail::regrow(pool.nodes, pool.tree, pool.items.len, start, old, size);
    }
    var pos = at;
    for part in parts {
        let n = min(part.len, pool.items.len - pos);
        if n > 0 { pool.items[pos..pos + n].copy_from(part[..n]); }
        if n < part.len { pool.items.append(part[n..]); }
        pos += part.len;
    }
    at
}
