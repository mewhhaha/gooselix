// helix-core/src/transaction.rs ChangeSet::compose, adapted to byte gaps.
// A patch stores the deleted text as well as the inserted text. This lets
// history compose without retaining a full copy of the pre-edit buffer.
namespace hx;
import std;

// A session with many cursors stores a lot of these. An array never takes
// more than 4 GiB (see scripts/host.sh).
struct Patch {
    old_start: u32,
    new_start: u32,
    deleted: u32,
    inserted: u32,
    end: u32,
}

fn patch(old_start: i64, new_start: i64, deleted: i64, inserted: i64, end: i64) -> Patch {
    Patch { old_start as u32, new_start as u32, deleted as u32, inserted as u32, end as u32 }
}

struct Step { first: i64, end: i64 }

root struct Batch {
    steps: Step[>..] = [],
    patches: Patch[>..] = [],
    data: u8[>..] = [],
}

fn append_patch(out: Batch&, x: i64, z: i64, old: const u8[:], fresh: const u8[:]) {
    if old.len == 0 && fresh.len == 0 { return; }
    let a = out.data.len;
    out.data.append(old);
    let b = out.data.len;
    out.data.append(fresh);
    out.patches.push(patch(x, z, a, b, out.data.len));
}

// Scan the common intermediate text Y of A : X -> Y and B : Y -> Z.
// Bytes inserted by A and removed by B disappear. A deletion and a new
// insertion separated by no retained text form one replacement.
fn compose(a: const Patch[:], b: const Patch[:], data: const u8[:], out: Batch&) {
    let first = out.patches.len;
    var x = 0;
    var y = 0;
    var z = 0;
    var i = 0;
    var j = 0;
    var added = false;
    var deleted = false;
    var old: u8[>..] = [];
    var fresh: u8[>..] = [];
    while i < a.len || j < b.len {
        while i < a.len && !added && a[i].new_start == y {
            let p = a[i];
            old.append(data[p.deleted..p.inserted]);
            added = p.end != p.inserted;
            if !added { i++; }
        }
        while j < b.len && !deleted && b[j].old_start == y {
            let p = b[j];
            fresh.append(data[p.inserted..p.end]);
            deleted = p.inserted != p.deleted;
            if !deleted { j++; }
        }
        if i == a.len && j == b.len { break; }
        var a_end = 0x7fffffffffffffff;
        var b_end = 0x7fffffffffffffff;
        if i < a.len {
            let p = a[i];
            a_end = p.new_start + (if added { p.end-p.inserted } else { 0 });
        }
        if j < b.len {
            let p = b[j];
            b_end = p.old_start + (if deleted { p.inserted-p.deleted } else { 0 });
        }
        let end = min(a_end, b_end);
        assert(end > y);
        let len = end-y;
        if !added && !deleted {
            append_patch(out, x, z, old, fresh);
            x += old.len+len;
            z += fresh.len+len;
            old.clear();
            fresh.clear();
        } else if added && !deleted {
            let start = a[i].inserted+y-a[i].new_start;
            fresh.append(data[start..start+len]);
        } else if !added && deleted {
            let start = b[j].deleted+y-b[j].old_start;
            old.append(data[start..start+len]);
        }
        y = end;
        if added && y == a_end { i++; added = false; }
        if deleted && y == b_end { j++; deleted = false; }
    }
    append_patch(out, x, z, old, fresh);
    out.steps.push(Step { first: first, end: out.patches.len });
}

// Pairwise merging avoids repeatedly copying the entire run while typing.
fn combine_steps(steps: const Step[:], patches: const Patch[:], data: const u8[:], out: Batch&) {
    out.data.clear();
    out.steps.clear();
    out.patches.clear();
    var i = 0;
    while i < steps.len {
        let a = steps[i];
        let b = if i+1 < steps.len { steps[i+1] } else { Step { first: 0, end: 0 } };
        compose(patches[a.first..a.end], patches[b.first..b.end], data, out);
        i += 2;
    }
}
