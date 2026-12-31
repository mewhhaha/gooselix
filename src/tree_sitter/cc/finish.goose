// Improves the code of a function and puts it behind that of the others.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;
import tree_sitter.cc.numbering;
import tree_sitter.cc.promote;
import tree_sitter.cc.coalesce;
import tree_sitter.cc.tests;
import tree_sitter.cc.schedule;
import tree_sitter.cc.fuse;
import tree_sitter.cc.answers;
import tree_sitter.cc.batches;

const ROUNDS = 5;

fn finish_function(u: Unit&, function: i64, parameters: i64, has_payload: bool) -> i64 {
    var f = Flow { parameters: parameters, has_payload: has_payload, .. };
    var n = Numbers {};
    var l = Lives {};
    f.objects.append(u.objects);
    join_objects(f);
    open_flow(u,f);
    tidy(f);
    for round in ROUNDS {
        split_registers(u,f);
        number_values(u,f,n);
        let is_last = round == ROUNDS-1;
        if !is_last { add_early(f,n.early); }
        remove_dead(f);
        tidy(f);
        let is_better = promote(u,f) || n.early.len > 0;
        if is_last || (round > 0 && !is_better) { break; }
        copy_short_blocks(f);
        tidy(f);
    }
    split_registers(u,f);
    join_tests(u,f);
    remove_dead(f);
    tidy(f);
    copy_short_blocks(f);
    tidy(f);
    split_registers(u,f);
    number_values(u,f,n);
    remove_dead(f);
    tidy(f);
    split_registers(u,f);
    sink_into_branches(f);
    join_zeros(f);
    simplify_stores(f);
    remove_dead(f);
    tidy(f);
    delay_updates(f);
    merge_registers(f,l);
    tidy(f);
    find_searches(f);
    assign_registers(u,f,l);
    tidy(f);
    order_blocks(f);
    find_live(f);
    let parameter = single_parameter(f);
    fuse(f);
    mark_batches(f);
    if parameter >= 0 && u.functions[function].calls > 0 {
        u.candidates.push(Candidate { function: function as i32, place: u.output.len as i32, parameter: parameter as i32 });
        u.output.push(code::Instruction {});
    }
    write_code(u,f)
}

// Returns the place of the first instruction.
fn write_code(u: Unit&, f: Flow&) -> i64 {
    let base = u.output.len;
    let tables = u.output_tables.len;
    for i, at in f.code {
        var out = i;
        if has_shape(i,code::JUMPS) { out.target = (base+first_after_batch(f,i.target,at)) as i32; }
        if i.op == code::BATCH { out.target += base as i32; }
        if i.op == code::SWITCH { out.target += tables as i32; }
        u.output.push(out);
    }
    for target in f.tables { u.output_tables.push((base+f.blocks[target].first) as! u32); }
    base
}
