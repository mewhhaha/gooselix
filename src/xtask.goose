// xtask/src/main.rs. Run from the repository root.
import os;
import xtask.docgen;

fn main() {
    if arg_count() < 2 { print("Usage: make xtask ARGS='docgen [--check]'"); return; }
    var task: u8[>..] = [];
    arg(1,task);
    var option: u8[>..] = [];
    if arg_count() > 2 { arg(2,option); }
    if task == "docgen" && (option.len == 0 || option == "--check") {
        if !xtask::docgen(option == "--check") { exit(1); }
    } else { print("Invalid task name: ",task); exit(1); }
}
