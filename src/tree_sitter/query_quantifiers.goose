// The capture quantifiers of tree-sitter/lib/src/query.c. A list per open
// pattern lies on one stack. An id beyond the end of a list means zero.
namespace query;

import tree_sitter.query;

// Rows are the left operand, columns the right. Both count from "zero"
// through "one or more" in TSQuantifier order.
const MUL: u8[25] = [
    0, 0, 0, 0, 0,
    0, 1, 2, 1, 2,
    0, 2, 2, 2, 2,
    0, 1, 2, 3, 4,
    0, 2, 2, 4, 4,
];
const JOIN: u8[25] = [
    0, 1, 2, 1, 2,
    1, 1, 2, 1, 2,
    2, 2, 2, 2, 2,
    1, 1, 2, 3, 4,
    2, 2, 2, 4, 4,
];
const ADD: u8[25] = [
    0, 1, 2, 3, 4,
    1, 2, 2, 4, 4,
    2, 2, 2, 4, 4,
    3, 4, 4, 4, 4,
    4, 4, 4, 4, 4,
];

fn quantifier_mul(left: i64, right: i64) -> i64 { MUL[left * 5 + right] }
fn quantifier_join(left: i64, right: i64) -> i64 { JOIN[left * 5 + right] }
fn quantifier_add(left: i64, right: i64) -> i64 { ADD[left * 5 + right] }

fn add_quantifier(stack: u8[>..]&, list: i64, id: i64, value: i64) {
    if stack.len <= list + id { stack.resize(list + id + 1, 0); }
    stack[list + id] = quantifier_add(stack[list + id], value) as u8;
}

// Replace the last two lists, at own and child, by their combination.
// Writes never pass the next value that is read from the child.
fn merge_quantifiers<F>(stack: u8[>..]&, own: i64, child: i64) {
    let left = child - own;
    let right = stack.len - child;
    for id in max(left, right) {
        let a = if id < left { stack[own + id] } else { 0 };
        let c = if id < right { stack[child + id] } else { 0 };
        stack[own + id] = F(a, c) as u8;
    }
    stack.resize(own + max(left, right), 0);
}

fn add_quantifiers(stack: u8[>..]&, own: i64, child: i64) {
    merge_quantifiers(stack, own, child) { a, c => quantifier_add(a, c) };
}

fn join_quantifiers(stack: u8[>..]&, own: i64, child: i64) {
    merge_quantifiers(stack, own, child) { a, c => quantifier_join(a, c) };
}
