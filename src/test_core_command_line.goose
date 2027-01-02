import std;
import core.command_line;
import core.history;
import core.selection;
import view.expansion;
import view.editor;
import view.register;
import view.clipboard;
import term.settings;

fn value(e: const editor::Editor&, line: const u8[:], expected: const u8[:]) {
    var args = reg::Values {};
    var err: u8[>..] = [];
    assert(cmdline::parse(e, line, args, err));
    assert(err.len == 0 && args.items.len == 1 && reg::get(args, 0) == expected);
}

fn error(e: const editor::Editor&, line: const u8[:], expected: const u8[:]) {
    var args = reg::Values {};
    var err: u8[>..] = [];
    assert(!cmdline::parse(e, line, args, err));
    assert(err == expected);
}

fn test_register_packing() {
    var held = reg::Registers {};
    var regs = reg::Registers {};
    assert(reg::set(held, 'x', "foreign"));
    for ch in "abcd" { assert(reg::set(regs, ch, "01234567890123456789")); }
    reg::clear(regs, 'b');
    reg::clear(regs, 'd');
    let index = reg::slot(regs, 'a');
    // Free space is split on either side of c. The other owner's
    // register must stay live while a, c and their spans are repacked.
    assert(reg::reserve_run(reg::bytes, regs.list, index, true, 56, 87, false));
    assert(reg::reserve_run(reg::spans, regs.list, index, false, 3, 5, false));
    assert(reg::prepend(regs, 'a', "first"));
    assert(reg::prepend(regs, 'a', "second"));
    assert(reg::stored_value(reg::stored(regs, 'a'), 0) == "second");
    assert(reg::stored_value(reg::stored(regs, 'a'), 1) == "first");
    assert(reg::stored_value(reg::stored(regs, 'a'), 2) == "01234567890123456789");
    assert(!reg::reserve_run(reg::bytes, regs.list, index, true, 61, 87, true));
    assert(!reg::reserve_run(reg::spans, regs.list, index, false, 4, 5, true));
    assert(reg::stored_value(reg::stored(regs, 'c'), 0) == "01234567890123456789");
    assert(reg::stored_value(reg::stored(held, 'x'), 0) == "foreign");
    assert(reg::stored_value(reg::stored(regs, 'a'), 0) == "second");
    reg::clear(regs, -1);
    reg::clear(held, -1);
}

fn test_register_history() {
    var regs = reg::Registers {};
    var initial = reg::Values {};
    reg::add(initial, "");
    reg::add(initial, "oldest");
    assert(reg::write(regs, 'a', initial));
    assert(reg::set(regs, 'b', "β"));
    var row: u8[>..] = [];
    // Interleaving independent registers exercises reallocation when the
    // adjacent pool space is in use, including empty and Unicode entries.
    for i in 4097 {
        row.clear();
        format(row, "value ", i);
        assert(reg::prepend(regs, 'a', row));
        if i%2 == 0 { assert(reg::prepend(regs, 'b', "🙂")); }
        if i%7 == 0 { assert(reg::prepend(regs, 'c', "")); }
        if i%31 == 0 { assert(reg::set(regs, 'd', row)); }
        if i%61 == 0 { reg::clear(regs, 'd'); }
    }
    var first = reg::Values {};
    reg::saved(regs, 'a', first, 1);
    assert(first.items.len == 1 && reg::get(first, 0) == "value 4096");
    var full = reg::Values {};
    reg::saved(regs, 'a', full);
    assert(full.items.len == 4099 && reg::get(full, 4097) == "" && reg::get(full, 4098) == "oldest");
    for i in 4097 {
        row.clear();
        format(row, "value ", 4096-i);
        assert(reg::get(full, i) == row);
    }
    var more = reg::Values {};
    reg::saved(regs, 'c', more);
    assert(more.items.len == 586 && more.data.len == 0);
    reg::clear(regs, 'a');
    reg::clear(regs, 'c');
    assert(reg::prepend(regs, 'a', "after clear"));
    var saved = reg::Values {};
    reg::saved(regs, 'b', saved);
    assert(saved.items.len == 2050 && reg::get(saved, 2049) == "β" && reg::get(saved, 2048) == "🙂");
    reg::saved(regs, 'a', saved);
    assert(saved.items.len == 2051 && reg::get(saved, 2050) == "after clear");
    reg::clear(regs, -1);

    var provider = clipboard::Options {};
    provider.provider = clipboard::Provider.None;
    clipboard::install(provider, "");
    var err: u8[>..] = [];
    assert(reg::write(regs, '+', initial));
    assert(reg::contents_are_saved(regs, '+', "\noldest"));
    assert(reg::contents_are_saved(regs, '+', "\noldest\n"));
    assert(reg::contents_are_saved(regs, '+', "\noldest changed"));
    assert(!reg::contents_are_saved(regs, '+', "\nold"));
    assert(!reg::contents_are_saved(regs, '+', "oldest"));
    assert(!reg::contents_are_saved(regs, '+', ""));
    assert(!reg::push(regs, '+', "new", err));
    assert(err == "This clipboard provider does not support reading");
    var bounded = reg::Values {};
    let ranges = [hx::range(0, 1), hx::range(1, 2), hx::range(2, 3)];
    reg::read(regs, '+', "abc", ranges, "", bounded, 1);
    reg::read(regs, '#', "abc", ranges, "", bounded, 2);
    reg::read(regs, '.', "abc", ranges, "", bounded, 1);
    assert(bounded.items.len == 4 && reg::get(bounded, 0) == "" && reg::get(bounded, 1) == "1");
    assert(reg::get(bounded, 2) == "2" && reg::get(bounded, 3) == "a");
    reg::clear(regs, -1);

    // Exercise provider reads without touching the actual system clipboard.
    // printf adds a newline to the last change. cat consumes the yank.
    var custom = clipboard::Options {};
    custom.provider = clipboard::Provider.Custom;
    custom.commands[0] = clipboard::Span { start: 0, end: 6 };
    custom.commands[1] = clipboard::Span { start: 6, end: 9 };
    custom.args[0] = clipboard::Span { start: 9, end: 17 };
    clipboard::install(custom, "printfcat\noldest\n");
    assert(reg::write(regs, '+', initial));
    var fragments = reg::Values {};
    reg::read(regs, '+', "", ranges, "", fragments);
    assert(fragments.items.len == 2 && reg::get(fragments, 1) == "oldest");

    // A provider returning no text cannot accept an append if Helix's
    // cached list still contains nonempty fragments.
    custom.commands[0] = clipboard::Span { start: 0, end: 4 };
    custom.commands[1] = clipboard::Span { start: 4, end: 7 };
    custom.args[0] = clipboard::Span {};
    clipboard::install(custom, "truecat");
    err.clear();
    assert(!reg::push(regs, '+', "new", err));
    assert(err == "Failed to push to register +: clipboard does not match register contents");
    reg::clear(regs, '+');
    assert(!reg::contents_are_saved(regs, '+', ""));
    var fresh = reg::Values {};
    reg::read(regs, '+', "", ranges, "", fresh);
    assert(fresh.items.len == 1 && reg::get(fresh, 0) == "");
    var empty = reg::Values {};
    assert(reg::write(regs, '+', empty));
    assert(reg::contents_are_saved(regs, '+', ""));
    reg::read(regs, '+', "", ranges, "", fresh);
    assert(fresh.items.len == 1);
    err.clear();
    assert(reg::push(regs, '+', "first", err));
    assert(reg::stored_value(reg::stored(regs, '+'), 0) == "first");
    reg::clear(regs, -1);

    custom.commands[1] = clipboard::Span { start: 4, end: 9 };
    clipboard::install(custom, "truefalse");
    assert(!reg::push(regs, '+', "preserved", err));
    assert(err == "clipboard provider command failed");
    assert(reg::stored_value(reg::stored(regs, '+'), 0) == "preserved");
    reg::clear(regs, -1);
    clipboard::install(provider, "");
}

fn main() {
    test_register_packing();
    test_register_history();
    var registers = reg::Registers {};
    var config = editor::Config {};
    var history = hx::History {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    editor::switch(e, editor::new_buffer(e, "", "first\n\téπ\n"));
    let cmd, rest, completion = cmdline::split_command("echo  %u{20}");
    assert(cmd == "echo" && rest == " %u{20}" && !completion);
    value(e, "%reg{a}", "");
    value(e, "%u{0020}", " ");
    value(e, "%u{20}", " ");
    value(e, "%u{25CF}", "●");
    value(e, "%u[1f600]", "😀");
    value(e, "\"%%{cursor_line}\"", "%{cursor_line}");
    value(e, "\"line%{cursor_line}line\"", "line1line");
    value(e, "%{cursor_line}", "1");
    value(e, "%sh{echo \"hello world\"}", "hello world");
    value(e, "%sh{echo '%{cursor_line}'}", "1");
    value(e, "%sh{printf 'x\\n\\r\\n'}", "x\n");
    value(e, "%sh{printf '%%s' %sh{printf 'abc'}}", "abc");
    value(e, "%sh|echo 'a||b'|", "a|b");
    value(e, "'a b''c'", "a b'c");
    value(e, "\\%{cursor_line}", "%{cursor_line}");
    value(e, "\\'foo", "'foo");
    value(e, "foo\\ bar\\", "foo bar");
    value(e, "'%u{20}'", "%u{20}");
    value(e, "%{buffer_name}", "[scratch]");
    value(e, "%{language}", "text");
    value(e, "%{line_ending}", "\n");
    value(e, "%{file_path_absolute}", e.cwd);
    value(e, "%{current_working_directory}", e.cwd);
    value(e, "%{workspace_directory}", e.root);
    editor::select(e, hx::range(0, 12));
    value(e, "%{cursor_line}", "2");
    value(e, "%{cursor_column}", "3");
    value(e, "%{selection_line_start}", "1");
    value(e, "%{selection_line_end}", "2");
    value(e, "%{selection}", "first\n\téπ");
    assert(reg::set(registers, 'a', "hello world"));
    value(e, "%reg{a}", "hello world");
    error(e, "%u{deadbeef}", "could not interpret 'deadbeef' as a Unicode character code");
    error(e, "%u{D800}", "could not interpret 'D800' as a Unicode character code");
    error(e, "%{unknown}", "unknown variable 'unknown'");
    error(e, "%reg{}", "Missing register name");
    error(e, "'a''b", "unterminated token a'b");
    error(e, "%sh{echo {}", "unterminated token echo {}");
    error(e, "%foo", "missing a string delimiter after '%foo'");
    error(e, "%foo([)", "unknown expansion 'foo'");
    error(e, "%", "'%' was not properly escaped. Please use '%%'");
    var args = reg::Values {};
    var err: u8[>..] = [];
    assert(cmdline::parse(e, "a %%reg{a} hello", args, err, 1));
    assert(args.items.len == 2 && reg::get(args, 1) == "%reg{a} hello");
    var out: u8[>..] = [];
    assert(!cmdline::expand(e, "echo hello 10%", out, err));
    assert(err == "'%' was not properly escaped. Please use '%%'");
    print("command line and expansion tests passed");
}
