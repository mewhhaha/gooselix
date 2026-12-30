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
