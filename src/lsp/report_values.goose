// Compare one decoded diagnostic with its predecessor without blocking
// input on a large data object. The two decoder arenas are stable until
// the item is consumed. Only node indices survive a yield or cancellation.
namespace report_values;

import lsp.reports;

enum Result { Pending, Same, Different }
enum Phase { Notes, Next, Array, Reserve, Keys, Values, Text }
struct Pair { old: i32, current: i32 }
struct Walk {
    phase: Phase = Phase.Notes,
    old: i32 = -1, current: i32 = -1,
    size: i64 = 0, checked: i64 = 0,
}

var walk = Walk {};
var pairs: Pair[>..] = [];
var slots: i32[>..] = [];

fn prior(node: json::WireNode?) -> i32 {
    guard node else { return -1; }
    incoming::prior_nodes.index_of(node) as i32
}

fn next(node: json::WireNode?) -> i32 {
    guard node else { return -1; }
    incoming::nodes.index_of(node) as i32
}

fn begin(old: json::WireNode?, current: json::WireNode?) -> bool {
    walk = Walk {};
    pairs.clear();
    if !svc::same_diagnostic_fields(old, current) { return false; }
    let a .= json::member(old, "relatedInformation");
    let b .= json::member(current, "relatedInformation");
    if rpc::nonnull(a) != rpc::nonnull(b) { return false; }
    walk.old = prior(rpc::first(a));
    walk.current = next(rpc::first(b));
    for name in ["data", "tags", "code", "message"] {
        let x .= json::member(old, name);
        let y .= json::member(current, name);
        if rpc::nonnull(x) != rpc::nonnull(y) { return false; }
        if rpc::nonnull(x) { pairs.push(Pair { prior(x), next(y) }); }
    }
    true
}

// Allocate once per object, before inserting any keys. Each slot points
// into the pending pairs, which cannot be popped until both objects have
// been scanned. Identical keys overwrite the earlier side of that pair.
fn slot(key: const u8[:]) -> i64 {
    var at = (key.hash() % (slots.len as u64)) as i64;
    loop {
        let row = slots[at];
        if row < 0 || incoming::prior_nodes[pairs[row].old].key == key { return at; }
        at++;
        if at == slots.len { at = 0; }
    }
}

fn children(a: json::WireNode&, b: json::WireNode&) {
    walk.old = prior(a.first);
    walk.current = next(b.first);
}

fn resume(deadline_ns: i64) -> Result {
    var steps = 0;
    var bytes = 0;
    loop {
        if steps == 128 || bytes >= incoming::QUANTUM {
            if deadline_ns >= 0 && clock_ns() >= deadline_ns { return Result.Pending; }
            steps = 0;
            bytes = 0;
        }
        steps++;
        if walk.phase == Phase.Next {
            if pairs.len == 0 { return Result.Same; }
            let pair = pairs.pop();
            if pair.current < 0 { return Result.Different; }
            let a .= incoming::prior_nodes[pair.old];
            let b .= incoming::nodes[pair.current];
            match a.val {
                Obj obj => {
                    if !rpc::object(b) { return Result.Different; }
                    children(a, b);
                    if walk.old < 0 {
                        if walk.current >= 0 { return Result.Different; }
                        continue;
                    }
                    walk.size = obj.count + obj.count / 2 + 1;
                    slots.clear();
                    walk.phase = Phase.Reserve;
                },
                Arr => {
                    if a.val != b.val { return Result.Different; }
                    children(a, b);
                    walk.phase = Phase.Array;
                },
                Str text => {
                    let right, ok = json::as_string(b);
                    if !ok || text.s.len != right.len { return Result.Different; }
                    walk.old = pair.old;
                    walk.current = pair.current;
                    walk.checked = 0;
                    walk.phase = Phase.Text;
                },
                _ => { if a.val != b.val { return Result.Different; } },
            }
        } else if walk.phase == Phase.Text {
            let a = rpc::text(incoming::prior_nodes[walk.old]);
            let b = rpc::text(incoming::nodes[walk.current]);
            let first = walk.checked;
            let end = min(first + incoming::QUANTUM, a.len);
            if a[first..end] != b[first..end] { return Result.Different; }
            bytes += end - first;
            if end == a.len { walk.phase = Phase.Next; } else { walk.checked = end; }
        } else if walk.phase == Phase.Array || walk.phase == Phase.Notes {
            if walk.old < 0 || walk.current < 0 {
                if walk.old != walk.current { return Result.Different; }
                walk.phase = Phase.Next;
                continue;
            }
            let a .= incoming::prior_nodes[walk.old];
            let b .= incoming::nodes[walk.current];
            if walk.phase == Phase.Notes {
                if !svc::same_note(a, b) { return Result.Different; }
            } else { pairs.push(Pair { walk.old, walk.current }); }
            walk.old = prior(a.next);
            walk.current = next(b.next);
        } else if walk.phase == Phase.Reserve {
            let end = min(walk.size, slots.len + 4096);
            bytes += (end - slots.len) * 4;
            slots.resize(end, -1);
            if end == walk.size { walk.phase = Phase.Keys; }
        } else if walk.phase == Phase.Keys {
            if walk.old < 0 { walk.phase = Phase.Values; continue; }
            let a .= incoming::prior_nodes[walk.old];
            let position = slot(a.key);
            let row = slots[position];
            if row < 0 {
                slots[position] = pairs.len as i32;
                pairs.push(Pair { walk.old, -1 });
            } else { pairs[row].old = walk.old; }
            bytes += a.key.len;
            walk.old = prior(a.next);
        } else {
            if walk.current < 0 { walk.phase = Phase.Next; continue; }
            let b .= incoming::nodes[walk.current];
            let row = slots[slot(b.key)];
            if row < 0 { return Result.Different; }
            pairs[row].current = walk.current;
            bytes += b.key.len;
            walk.current = next(b.next);
        }
    }
}
