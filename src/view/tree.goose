// Port of helix-view/src/tree.rs. Node 0 is the root container and also
// the sentinel for absent links. Sibling links replace Vec<ViewId>, so view
// identifiers stay stable across insertions, removals and transpositions.
namespace tui;
import std;
import view.graphics;

struct Node {
    view: bool = false,
    doc: i64 = 0,
    vp: Viewport = Viewport {},
    area: Rect = Rect {},
    vertical: bool = true,
    parent: i64 = 0,
    prev: i64 = 0,
    next: i64 = 0,
    first: i64 = 0,
    last: i64 = 0,
    children: i64 = 0,
}

struct Tree {
    focus: i64 = 0,
    count: i64 = 0,
    area: Rect = Rect {},
    free: i64 = 0,
    nodes: Node[>..] = [],
}

fn new_node(t: Tree&, node: Node) -> i64 {
    let free = t.free;
    if free != 0 {
        t.free = t.nodes[free].next;
        t.nodes[free] = node;
        return free;
    }
    t.nodes.push(node);
    t.nodes.len - 1
}

fn release_node(t: Tree&, id: i64) {
    t.nodes[id] = Node { next: t.free, .. };
    t.free = id;
}

fn is_view(t: const Tree&, id: i64) -> bool {
    id > 0 && id < t.nodes.len && t.nodes[id].view
}

fn attach(t: Tree&, id: i64, parent: i64, after: i64) {
    let next = if after == 0 { t.nodes[parent].first } else { t.nodes[after].next };
    t.nodes[id].parent = parent;
    t.nodes[id].prev = after;
    t.nodes[id].next = next;
    if after == 0 { t.nodes[parent].first = id; } else { t.nodes[after].next = id; }
    if next == 0 { t.nodes[parent].last = id; } else { t.nodes[next].prev = id; }
    t.nodes[parent].children += 1;
}

fn detach(t: Tree&, id: i64) {
    let n = t.nodes[id];
    if n.prev != 0 { t.nodes[n.prev].next = n.next; } else { t.nodes[n.parent].first = n.next; }
    if n.next != 0 { t.nodes[n.next].prev = n.prev; } else { t.nodes[n.parent].last = n.prev; }
    t.nodes[n.parent].children -= 1;
}

// Do not recurse on user-supplied split depth. First distribute a container's
// area among its children, then walk each subtree by following parent links.
fn recalculate(t: Tree&, refresh: ViewRefresh = ViewRefresh.Ensure) {
    if t.count == 0 { t.focus = 0; return; }
    t.nodes[0].area = t.area;
    var id = 0;
    loop {
        let n = t.nodes[id];
        if n.children > 0 {
            let outer = n.area;
            let gap = if n.vertical { 1 } else { 0 };
            // Helix assigns the final split the rounding remainder. One cell
            // separates columns. Horizontal neighbors share the status line.
            let span = if n.vertical { outer.width } else { outer.height };
            let size = max(0, span - gap * max(0, n.children - 2)) / n.children;
            var at = 0;
            var child = n.first;
            while child != 0 {
                let left = span - at;
                let width = if child == n.last { left } else { min(size, left) };
                if n.vertical {
                    t.nodes[child].area = rect(outer.x + at, outer.y, width, outer.height);
                } else {
                    t.nodes[child].area = rect(outer.x, outer.y + at, outer.width, width);
                }
                at = min(span, at + size + gap);
                child = t.nodes[child].next;
            }
            id = n.first;
        } else {
            // Editor::_refresh follows the cursor in every view after a
            // split, close, or terminal resize, including unchanged areas.
            // A transpose or swap only moves the views.
            t.nodes[id].vp.refresh = refresh;
            while id != 0 && t.nodes[id].next == 0 { id = t.nodes[id].parent; }
            if id == 0 { break; }
            id = t.nodes[id].next;
        }
    }
}

// Editor::_refresh after a new theme or configuration.
fn refresh_views(t: Tree&) {
    for &node,id in t.nodes { if is_view(t,id) { node.vp.refresh = ViewRefresh.Ensure; } }
}

fn resize(t: Tree&, r: Rect) {
    if r != t.area { t.area = r; recalculate(t); }
}

fn split(t: Tree&, doc: i64, vertical: bool) -> i64 {
    if t.nodes.len == 0 { t.nodes.push(Node {}); }
    let focus = t.focus;
    let parent = t.nodes[focus].parent;
    let id = new_node(t, Node { view: true, doc: doc, .. });
    if t.count == 0 || t.nodes[parent].vertical == vertical {
        attach(t, id, parent, focus);
    } else {
        let container = new_node(t, Node { vertical: vertical, .. });
        let after = t.nodes[focus].prev;
        detach(t, focus);
        attach(t, container, parent, after);
        attach(t, focus, container, 0);
        attach(t, id, container, focus);
    }
    t.count += 1;
    t.focus = id;
    recalculate(t);
    id
}

fn cycle(t: const Tree&, forward: bool) -> i64 {
    if t.count == 0 { return 0; }
    var id = t.focus;
    while id != 0 {
        let sibling = if forward { t.nodes[id].next } else { t.nodes[id].prev };
        if sibling != 0 { id = sibling; break; }
        id = t.nodes[id].parent;
    }
    while !t.nodes[id].view {
        id = if forward { t.nodes[id].first } else { t.nodes[id].last };
    }
    id
}

// Tree::views. Panes without any height share a row, and the last one wins.
fn views(t: const Tree&, out: i64[>..]&) {
    var id = if t.count == 0 { 0 } else { t.nodes[0].first };
    while id != 0 {
        while !t.nodes[id].view { id = t.nodes[id].first; }
        out.push(id);
        while id != 0 && t.nodes[id].next == 0 { id = t.nodes[id].parent; }
        if id != 0 { id = t.nodes[id].next; }
    }
}

fn neighbor(t: const Tree&, direction: const u8[:]) -> i64 {
    if direction == "next" { return cycle(t, true); }
    if direction == "prev" { return cycle(t, false); }
    let vertical = direction == "left" || direction == "right";
    if !vertical && direction != "up" && direction != "down" { return t.focus; }
    let forward = direction == "right" || direction == "down";
    var id = t.focus;
    while id != 0 {
        let parent = t.nodes[id].parent;
        let sibling = if forward { t.nodes[id].next } else { t.nodes[id].prev };
        if t.nodes[parent].vertical == vertical && sibling != 0 {
            // Enter a nested neighbor via the child with the closest origin
            // in the subdivided dimension, preserving left/top tie breaks.
            let origin = t.nodes[t.focus].area;
            id = sibling;
            while !t.nodes[id].view {
                let n = t.nodes[id];
                var child = n.first;
                var best = -1;
                while child != 0 {
                    let r = t.nodes[child].area;
                    let delta = if n.vertical { abs(r.x - origin.x) } else { abs(r.y - origin.y) };
                    if best < 0 || delta < best { id = child; best = delta; }
                    child = t.nodes[child].next;
                }
            }
            return id;
        }
        id = parent;
    }
    t.focus
}

fn view_at(t: const Tree&, x: i64, y: i64) -> i64 {
    for n, id in t.nodes {
        if n.view && inside(n.area, x, y) { return id; }
    }
    // View::text_pos_at_screen_coords accepts the right edge. A split
    // separator belongs to the pane immediately to its left.
    if inside(t.area,x,y) {
        for n,id in t.nodes {
            if n.view && x == right(n.area) && y >= n.area.y && y < bottom(n.area) { return id; }
        }
    }
    0
}

fn remove(t: Tree&, id: i64) {
    if !is_view(t, id) { return; }
    if t.focus == id { t.focus = cycle(t, false); }
    let parent = t.nodes[id].parent;
    detach(t, id);
    release_node(t, id);
    t.count -= 1;
    let p = t.nodes[parent];
    // Merge the sole survivor with its grandparent to keep spacing equal.
    if parent != 0 && p.children == 1 {
        detach(t, parent);
        attach(t, p.first, p.parent, p.prev);
        release_node(t, parent);
    }
    recalculate(t);
}

fn only(t: Tree&) {
    if t.count <= 1 { return; }
    let focus = t.focus;
    t.nodes[0] = Node {};
    t.free = 0;
    for id in 1..t.nodes.len {
        if id != focus { release_node(t, id); }
    }
    attach(t, focus, 0, 0);
    t.count = 1;
    recalculate(t);
}

fn transpose(t: Tree&) {
    if t.count == 0 { return; }
    let parent = t.nodes[t.focus].parent;
    t.nodes[parent].vertical = !t.nodes[parent].vertical;
    recalculate(t,ViewRefresh.Preserve);
}

fn swap_views(t: Tree&, target: i64) {
    let focus = t.focus;
    if target == focus || !is_view(t, target) || !is_view(t, focus) { return; }
    let a = t.nodes[focus];
    let b = t.nodes[target];
    detach(t, focus);
    detach(t, target);
    if b.prev == focus {
        attach(t, target, a.parent, a.prev);
        attach(t, focus, b.parent, target);
    } else if a.prev == target {
        attach(t, focus, b.parent, b.prev);
        attach(t, target, a.parent, focus);
    } else {
        attach(t, target, a.parent, a.prev);
        attach(t, focus, b.parent, b.prev);
    }
    recalculate(t,ViewRefresh.Preserve);
}
