// Moves variables from the stack frame to registers, as far as pointers to
// them were only used by loads and stores, which numbering.goose has given
// the frame as their base.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.types;
import tree_sitter.cc.flow;
import tree_sitter.cc.numbering;
import tree_sitter.cc.memory;

const ESCAPES = 1;
const INDEXED = 2;
const MIXED = 4;            // accesses that overlap, or are too many
const COPIED = 8;           // as a whole to other memory
const PROMOTED = 16;
const LOADED = 32;
const UNUSED = 64;          // written, but never read

const MOST_SLOTS = 64;

// A part of a variable that is always accessed as a whole.
struct Slot { offset: i64, width: i64, kind: i64 = -1, class: i64 = 0, register: i64 = -1 }

// Sorts the variables and joins those that share memory.
fn join_objects(f: Flow&) {
    sort(f.objects) { a, b => a.first < b.first };
    var count = 0;
    for object in f.objects {
        if count > 0 && object.first < f.objects[count-1].past {
            f.objects[count-1].past = max(f.objects[count-1].past, object.past);
            f.objects[count-1].ty = -1;
        } else { f.objects[count] = object; count += 1; }
    }
    f.objects.pop_n(f.objects.len-count);
    f.uses.clear();
    f.uses.resize(count, 0);
}

// The variable that has the byte at an offset, or -1.
fn object_at(f: const Flow&, offset: i64) -> i64 {
    var low = 0;
    var high = f.objects.len;
    while low < high {
        let middle = (low+high)/2;
        if f.objects[middle].past <= offset { low = middle+1; } else { high = middle; }
    }
    if low < f.objects.len && f.objects[low].first <= offset { low } else { -1 }
}

// For a pointer to an offset, which can be the end of a variable.
fn mark_pointed(f: Flow&, offset: i64, how: i64) {
    for at in [offset-1, offset] {
        let object = object_at(f, at);
        if object >= 0 { f.uses[object] |= how as u8; }
    }
}

fn note_access(f: Flow&, slots: Slot[>..<]&, offset: i64, width: i64, kind: i64, class: i64) {
    let object = object_at(f, offset);
    if object < 0 { return; }
    if offset+width > f.objects[object].past { f.uses[object] |= MIXED; return; }
    for &slot in slots {
        if slot.offset == offset && slot.width == width {
            if slot.kind < 0 { slot.kind = kind; }
            if slot.class != class { slot.class = 0; }
            return;
        }
        if overlap(slot.offset, slot.width, offset, width) { f.uses[object] |= MIXED; return; }
    }
    slots.push(Slot { offset: offset, width: width, kind: kind, class: class, .. });
}

fn mark_loaded(f: Flow&, offset: i64, width: i64) {
    for at in [offset, offset+width-1] {
        let object = object_at(f, at);
        if object >= 0 { f.uses[object] |= LOADED; }
    }
}

// Finds out how the function uses its frame.
fn study_frame(f: Flow&, slots: Slot[>..<]&, frame: i64) {
    for &how in f.uses { how = 0; }
    for i in f.code {
        if is_nothing(i) { continue; }
        let is_plain = (i.op >= code::LOAD && i.op < code::LOAD_AT) || (i.op >= code::STORE && i.op < code::STORE_AT);
        let is_indexed = (i.op >= code::INDEX && i.op < code::STORE) || (i.op >= code::STORE_INDEX && i.op < code::STORE_CONSTANT);
        if is_plain && is_load(i.op) && i.b == frame { mark_loaded(f, i.imm, width_of(i.op)); }
        if is_plain && i.b == frame { note_access(f, slots, i.imm, width_of(i.op), if is_load(i.op) { kind_of_result(i.op) } else { -1 }, i.target); }
        else if is_indexed && i.b == frame { mark_pointed(f, i.imm, INDEXED); }
        else if (i.op == code::ADD_I || i.op == code::ADDRESS_INDEX) && i.b == frame { mark_pointed(f, i.imm, ESCAPES); }
        else if i.op == code::COPY && i.b == frame { mark_pointed(f, i.target, COPIED); }
        else if i.op != code::COPY && has_shape(i, code::USES_B) && i.b == frame { mark_pointed(f, 0, ESCAPES); }
        if has_shape(i, code::USES_A) && i.a == frame && i.op != code::COPY && i.op != code::CLEAR { mark_pointed(f, 0, ESCAPES); }
        if (has_shape(i, code::USES_C) && i.c == frame) || (has_shape(i, code::USES_TARGET) && i.target == frame) { mark_pointed(f, 0, ESCAPES); }
    }
}

// Ranges that are copied or cleared must not cut a slot.
fn study_ranges(f: Flow&, slots: const Slot[>..<]&, frame: i64) {
    for i in f.code {
        if i.op == code::COPY && i.b == frame { note_range(f, slots, i.target, i.c); }
        if (i.op == code::COPY || i.op == code::CLEAR) && i.a == frame { note_range(f, slots, i.imm, i.c); }
    }
}

fn note_range(f: Flow&, slots: const Slot[>..<]&, offset: i64, width: i64) {
    let object = object_at(f, offset);
    if object < 0 { return; }
    if offset+width > f.objects[object].past { f.uses[object] |= MIXED; }
    for slot in slots {
        if overlap(slot.offset, slot.width, offset, width) && (slot.offset < offset || slot.offset+slot.width > offset+width) { f.uses[object] |= MIXED; }
    }
}

// Adds the parts of an object that are only accessed as a part of the
// whole. Its padding has no value. False if the parts are not known.
recursive fn add_slots(u: const Unit&, slots: Slot[>..<]&, ty: i64, offset: i64) -> bool {
    let entry .= u.types[ty];
    if is_record(u, ty) {
        if entry.overlaps { return false; }
        var i: i64 = entry.first;
        while i >= 0 {
            let member .= u.members[i];
            if member.bits != 0 || !add_slots(u, slots, member.ty, offset+member.offset) { return false; }
            i = member.next;
        }
        return true;
    }
    if entry.kind == ARRAY {
        if entry.count > MOST_SLOTS { return false; }
        for i in entry.count { if !add_slots(u, slots, entry.base, offset+i*size_of(u, entry.base)) { return false; } }
        return true;
    }
    for slot in slots { if overlap(slot.offset, slot.width, offset, entry.size) { return slot.offset == offset && slot.width == entry.size; } }
    slots.push(Slot { offset: offset, width: entry.size, .. });
    slots.len < 4*MOST_SLOTS
}

// Decides which variables get registers. A copy from one to another only
// allows it for one of them at a time.
fn choose_objects(u: const Unit&, f: Flow&, slots: Slot[>..<]&, frame: i64) {
    for object, at in f.objects {
        // Others that nobody reads get registers, which go away.
        if f.uses[at] & (ESCAPES|INDEXED|COPIED|LOADED|MIXED) as u8 == MIXED { f.uses[at] |= UNUSED; }
        if f.uses[at] & (ESCAPES|INDEXED|MIXED) as u8 != 0 { continue; }
        if f.uses[at] & COPIED != 0 && (object.ty < 0 || !add_slots(u, slots, object.ty, object.first)) { continue; }
        var count = 0;
        for slot in slots { if slot.offset >= object.first && slot.offset < object.past { count += 1; } }
        if count > MOST_SLOTS { continue; }
        f.uses[at] |= PROMOTED;
    }
    for i in f.code {
        if i.op != code::COPY || i.a != frame || i.b != frame || is_nothing(i) { continue; }
        let to = object_at(f, i.imm);
        let from = object_at(f, i.target);
        if to >= 0 && from >= 0 && f.uses[to] & PROMOTED != 0 { f.uses[from] &= ~(PROMOTED as! u8); }
    }
    for &slot in slots {
        if f.uses[object_at(f, slot.offset)] & PROMOTED == 0 { continue; }
        slot.register = f.registers;
        f.registers += 1;
    }
}

fn is_promoted(f: const Flow&, offset: i64) -> bool {
    let object = object_at(f, offset);
    object >= 0 && f.uses[object] & PROMOTED != 0
}

// Whether nobody reads what an instruction writes to a variable.
fn is_unused(f: const Flow&, i: const code::Instruction&, frame: i64) -> bool {
    let is_range = (i.op == code::COPY || i.op == code::CLEAR) && i.a == frame;
    if !is_range && (i.op < code::STORE || i.op >= code::STORE_AT || i.b != frame) { return false; }
    let object = object_at(f, i.imm);
    object >= 0 && f.uses[object] & UNUSED != 0 && i.imm+(if is_range { i.c } else { width_of(i.op) }) <= f.objects[object].past
}

// Returns whether a variable got a register or was not used.
fn promote(u: const Unit&, f: Flow&) -> bool {
    if f.code.len == 0 || f.code[0].op != code::ENTER { return false; }
    let frame: i64 = f.code[0].a;
    var slots: Slot[>..<] = [];
    study_frame(f, slots, frame);
    study_ranges(f, slots, frame);
    f.knows_escapes = true;
    choose_objects(u, f, slots, frame);
    var any = false;
    for how in f.uses { if how & (PROMOTED|UNUSED) as u8 != 0 { any = true; } }
    if !any { return false; }
    begin_move(f);
    for here in f.blocks.len {
        begin_block(f);
        for at in f.blocks[here].first as i64..f.blocks[here].past { promote_access(f, slots, f.code[at], frame); }
        end_block(f);
    }
    end_move(f);
    drop_objects(f);
    true
}

// What has registers now is not in the frame any more.
fn drop_objects(f: Flow&) {
    var count = 0;
    for at in f.objects.len {
        if f.uses[at] & PROMOTED != 0 { continue; }
        f.objects[count] = f.objects[at];
        f.uses[count] = f.uses[at];
        count += 1;
    }
    f.objects.pop_n(f.objects.len-count);
    f.uses.pop_n(f.uses.len-count);
}

fn promote_access(f: Flow&, slots: const Slot[>..<]&, i: code::Instruction, frame: i64) {
    if is_nothing(i) || is_unused(f, i, frame) { return; }
    if (i.op >= code::LOAD && i.op < code::LOAD_AT) || (i.op >= code::STORE && i.op < code::STORE_AT) {
        if i.b != frame || !is_promoted(f, i.imm) { emit_copy(f, i); return; }
        for slot in slots {
            if slot.offset != i.imm { continue; }
            if is_store(i.op) { emit_extension(f, slot.register, i.a, slot.kind); }
            else { emit_extension(f, i.a, slot.register, if slot.kind == kind_of_result(i.op) { -1 } else { kind_of_result(i.op) }); }
        }
        return;
    }
    let is_target = (i.op == code::COPY || i.op == code::CLEAR) && i.a == frame && is_promoted(f, i.imm);
    let is_source = i.op == code::COPY && i.b == frame && is_promoted(f, i.target);
    if !is_target && !is_source { emit_copy(f, i); return; }
    let start: i64 = if is_target { i.imm } else { i.target };
    for slot in slots {
        if slot.offset < start || slot.offset >= start+i.c { continue; }
        let kind = if slot.kind < 0 { 2*ctz(slot.width as! u64) } else { slot.kind };
        if i.op == code::CLEAR { emit_copy(f, code::Instruction { op: code::SET, a: slot.register as u16, .. }); continue; }
        if is_target {
            let from = i.target+slot.offset-start;
            emit_copy(f, code::Instruction { op: (code::LOAD+kind) as! u8, a: slot.register as u16, b: i.b, imm: from as i32, target: slot.class as i32, .. });
        } else {
            let to = i.imm+slot.offset-start;
            emit_copy(f, code::Instruction { op: (code::STORE+(kind >> 1)) as! u8, a: slot.register as u16, b: i.a, imm: to as i32, target: slot.class as i32, .. });
        }
    }
}

fn emit_extension(f: Flow&, to: i64, from: i64, kind: i64) {
    let op = if kind < 0 || kind == 6 { code::MOVE } else { extension_of(kind) };
    emit_copy(f, code::Instruction { op: op as! u8, a: to as u16, b: from as u16, .. });
}
