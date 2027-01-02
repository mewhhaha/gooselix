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

root struct Values {
    walk: Walk = Walk {},
    pairs: Pair[>..] = [],
    slots: i32[>..] = [],
}
var values = Values {};

fn prior(node: json::WireNode?) -> i32 {
    guard node else { return -1; }
    incoming::prior_nodes.index_of(node) as i32
}

fn next(node: json::WireNode?) -> i32 {
    guard node else { return -1; }
    incoming::nodes.index_of(node) as i32
}

fn begin(old: json::WireNode?, current: json::WireNode?) -> bool {
    values.walk = Walk {};
    values.pairs.clear();
    if !svc::same_diagnostic_fields(old, current) { return false; }
    let a .= json::member(old, "relatedInformation");
    let b .= json::member(current, "relatedInformation");
    if rpc::nonnull(a) != rpc::nonnull(b) { return false; }
    values.walk.old = prior(rpc::first(a));
    values.walk.current = next(rpc::first(b));
    for name in ["data", "tags", "code", "message"] {
        let x .= json::member(old, name);
        let y .= json::member(current, name);
        if rpc::nonnull(x) != rpc::nonnull(y) { return false; }
        if rpc::nonnull(x) { values.pairs.push(Pair { prior(x), next(y) }); }
    }
    true
}

// Allocate once per object, before inserting any keys. Each slot points
// into the pending pairs, which cannot be popped until both objects have
// been scanned. Identical keys overwrite the earlier side of that pair.
fn slot(key: const u8[:]) -> i64 {
    var at = (key.hash() % (values.slots.len as u64)) as i64;
    loop {
        let row = values.slots[at];
        if row < 0 || incoming::prior_nodes[values.pairs[row].old].key == key { return at; }
        at++;
        if at == values.slots.len { at = 0; }
    }
}

fn children(a: json::WireNode&, b: json::WireNode&) {
    values.walk.old = prior(a.first);
    values.walk.current = next(b.first);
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
        if values.walk.phase == Phase.Next {
            if values.pairs.len == 0 { return Result.Same; }
            let pair = values.pairs.pop();
            if pair.current < 0 { return Result.Different; }
            let a .= incoming::prior_nodes[pair.old];
            let b .= incoming::nodes[pair.current];
            match a.val {
                Obj obj => {
                    if !rpc::object(b) { return Result.Different; }
                    children(a, b);
                    if values.walk.old < 0 {
                        if values.walk.current >= 0 { return Result.Different; }
                        continue;
                    }
                    values.walk.size = obj.count + obj.count / 2 + 1;
                    values.slots.clear();
                    values.walk.phase = Phase.Reserve;
                },
                Arr => {
                    if a.val != b.val { return Result.Different; }
                    children(a, b);
                    values.walk.phase = Phase.Array;
                },
                Str text => {
                    let right, ok = json::as_string(b);
                    if !ok || text.s.len != right.len { return Result.Different; }
                    values.walk.old = pair.old;
                    values.walk.current = pair.current;
                    values.walk.checked = 0;
                    values.walk.phase = Phase.Text;
                },
                _ => { if a.val != b.val { return Result.Different; } },
            }
        } else if values.walk.phase == Phase.Text {
            let a = rpc::text(incoming::prior_nodes[values.walk.old]);
            let b = rpc::text(incoming::nodes[values.walk.current]);
            let first = values.walk.checked;
            let end = min(first + incoming::QUANTUM, a.len);
            if a[first..end] != b[first..end] { return Result.Different; }
            bytes += end - first;
            if end == a.len { values.walk.phase = Phase.Next; } else { values.walk.checked = end; }
        } else if values.walk.phase == Phase.Array || values.walk.phase == Phase.Notes {
            if values.walk.old < 0 || values.walk.current < 0 {
                if values.walk.old != values.walk.current { return Result.Different; }
                values.walk.phase = Phase.Next;
                continue;
            }
            let a .= incoming::prior_nodes[values.walk.old];
            let b .= incoming::nodes[values.walk.current];
            if values.walk.phase == Phase.Notes {
                if !svc::same_note(a, b) { return Result.Different; }
            } else { values.pairs.push(Pair { values.walk.old, values.walk.current }); }
            values.walk.old = prior(a.next);
            values.walk.current = next(b.next);
        } else if values.walk.phase == Phase.Reserve {
            let end = min(values.walk.size, values.slots.len + 4096);
            bytes += (end - values.slots.len) * 4;
            values.slots.resize(end, -1);
            if end == values.walk.size { values.walk.phase = Phase.Keys; }
        } else if values.walk.phase == Phase.Keys {
            if values.walk.old < 0 { values.walk.phase = Phase.Values; continue; }
            let a .= incoming::prior_nodes[values.walk.old];
            let position = slot(a.key);
            let row = values.slots[position];
            if row < 0 {
                values.slots[position] = values.pairs.len as i32;
                values.pairs.push(Pair { values.walk.old, -1 });
            } else { values.pairs[row].old = values.walk.old; }
            bytes += a.key.len;
            values.walk.old = prior(a.next);
        } else {
            if values.walk.current < 0 { values.walk.phase = Phase.Next; continue; }
            let b .= incoming::nodes[values.walk.current];
            let row = values.slots[slot(b.key)];
            if row < 0 { return Result.Different; }
            values.pairs[row].current = values.walk.current;
            bytes += b.key.len;
            values.walk.current = next(b.next);
        }
    }
}
