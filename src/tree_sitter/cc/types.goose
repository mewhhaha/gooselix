// C types for a 64-bit little-endian target with signed characters. A
// basic type's number is its kind. Qualifiers do not change any code, so
// types do not record them.
namespace cc;
import std;
import tree_sitter.cc.unit;

const VOID = 0;
const BOOL = 1;
const I8 = 2;
const U8 = 3;
const I16 = 4;
const U16 = 5;
const I32 = 6;
const U32 = 7;
const I64 = 8;
const U64 = 9;
const F32 = 10;
const F64 = 11;
const POINTER = 12;
const ARRAY = 13;
const FUNCTION = 14;
const RECORD = 15;
const REFERENCE = 16;
const DEPENDENT = 17;       // `auto` before its initializer is known

fn open_types(u: Unit&) {
    let sizes = [1,1,1,1,2,2,4,4,8,8,4,8];
    for size, kind in sizes { u.types.push(Type { kind: kind as i32, size: size as i32, align: size as i32, .. }); }
}

fn new_type(u: Unit&, ty: Type) -> i64 {
    u.types.push(ty);
    u.types.len-1
}

fn kind_of(u: const Unit&, ty: i64) -> i64 { u.types[ty].kind }
fn size_of(u: const Unit&, ty: i64) -> i64 { u.types[ty].size }
fn base_of(u: const Unit&, ty: i64) -> i64 { u.types[ty].base }

fn is_integer_kind(kind: i64) -> bool { kind >= BOOL && kind <= U64 }
fn is_float_kind(kind: i64) -> bool { kind == F32 || kind == F64 }
fn is_integer(u: const Unit&, ty: i64) -> bool { is_integer_kind(kind_of(u,ty)) }
fn is_arithmetic(u: const Unit&, ty: i64) -> bool { let kind = kind_of(u,ty); kind >= BOOL && kind <= F64 }
fn is_pointer(u: const Unit&, ty: i64) -> bool { kind_of(u,ty) == POINTER }
fn is_record(u: const Unit&, ty: i64) -> bool { kind_of(u,ty) == RECORD }
fn is_scalar(u: const Unit&, ty: i64) -> bool { let kind = kind_of(u,ty); kind >= BOOL && kind <= POINTER }
fn is_unsigned_kind(kind: i64) -> bool { kind == BOOL || kind == POINTER || (kind <= U64 && kind & 1 == 1) }

fn pointer_to(u: Unit&, ty: i64) -> i64 {
    if u.types[ty].pointer < 0 {
        let pointer = new_type(u,Type { kind: POINTER, size: 8, align: 8, base: ty as i32, .. });
        u.types[ty].pointer = pointer as i32;
    }
    u.types[ty].pointer
}

fn reference_to(u: Unit&, ty: i64) -> i64 {
    new_type(u,Type { kind: REFERENCE, size: 8, align: 8, base: ty as i32, .. })
}

fn array_of(u: Unit&, ty: i64, count: i64) -> i64 {
    let size = if count < 0 { 0 } else { count*size_of(u,ty) };
    if size > MAX_DATA { fail(u,"array is too large"); }
    new_type(u,Type { kind: ARRAY, size: size as i32, align: u.types[ty].align, base: ty as i32,
                      count: count as i32, complete: count >= 0, .. })
}

// What a value of this type is in an expression.
fn decayed(u: Unit&, ty: i64) -> i64 {
    match kind_of(u,ty) {
        ARRAY => pointer_to(u,base_of(u,ty)),
        FUNCTION => pointer_to(u,ty),
        _ => ty,
    }
}

fn promoted(u: const Unit&, ty: i64) -> i64 {
    let kind = kind_of(u,ty);
    if kind < I32 { I32 } else { ty }
}

fn common_type(u: const Unit&, a: i64, b: i64) -> i64 {
    let x = kind_of(u,a);
    let y = kind_of(u,b);
    if is_float_kind(x) || is_float_kind(y) { return max(x,y); }
    // Unsigned ranks one above signed at each width, and a wider signed
    // type can hold every narrower unsigned value.
    max(max(x,y),I32)
}

fn align_up(value: i64, align: i64) -> i64 { (value+align-1) & ~(align-1) }

fn append_member(u: Unit&, record: i64, member: Member) -> i64 {
    let index = u.members.len as i32;
    u.members.push(member);
    var last: i64 = u.types[record].first;
    if last < 0 { u.types[record].first = index; return index; }
    while u.members[last].next >= 0 { last = u.members[last].next; }
    u.members[last].next = index;
    index
}

struct Found { member: i64 = -1, offset: i64 = 0 }

// Looks through anonymous members and C++ base classes.
recursive fn find_member(u: const Unit&, record: i64, word: i64) -> Found {
    var i: i64 = u.types[record].first;
    while i >= 0 {
        let member .= u.members[i];
        if member.word == word { return Found { member: i, offset: member.offset }; }
        if member.word < 0 && is_record(u,member.ty) {
            let inner = find_member(u,member.ty,word);
            if inner.member >= 0 { return Found { member: inner.member, offset: inner.offset+member.offset }; }
        }
        i = member.next;
    }
    Found {}
}

recursive fn type_name(u: const Unit&, ty: i64, out: u8[>..]&) {
    let entry .= u.types[ty];
    let names = "void\0bool\0signed char\0unsigned char\0short\0unsigned short\0int\0unsigned int\0long\0unsigned long\0float\0double";
    match entry.kind {
        POINTER => { type_name(u,entry.base,out); out.append(" *"); },
        REFERENCE => { type_name(u,entry.base,out); out.append(" &"); },
        ARRAY => { type_name(u,entry.base,out); out.append("[]"); },
        FUNCTION => { out.append("function"); },
        RECORD => { out.append(word_text(u,entry.word)); },
        DEPENDENT => { out.append("auto"); },
        _ => {
            var i = 0;
            for name in split(names,0) { if i == entry.kind { out.append(name); } i += 1; }
        },
    }
}
