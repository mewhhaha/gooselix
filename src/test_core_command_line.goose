import std;
import core.command_line;
import core.history;
import core.selection;
import view.expansion;
import view.editor;
import view.register;
import term.settings;

fn value(e: const editor::Editor&, line: const u8[:], expected: const u8[:]) {
    var args = reg::Values {};
    var err: u8[>..] = [];
    assert(cmdline::parse(e,line,args,err));
    assert(err.len == 0 && args.items.len == 1 && reg::get(args,0) == expected);
}

fn error(e: const editor::Editor&, line: const u8[:], expected: const u8[:]) {
    var args = reg::Values {};
    var err: u8[>..] = [];
    assert(!cmdline::parse(e,line,args,err));
    assert(err == expected);
}

fn main() {
    var registers = reg::Registers {};
    var config = editor::Config {};
    var history = hx::History {};
    var e = editor::Editor { config:config, history:history, registers:registers, .. };
    editor::init(e);
    editor::switch(e,editor::new_buffer(e,"","first\n\téπ\n"));
    let cmd,rest,completion = cmdline::split_command("echo  %u{20}");
    assert(cmd == "echo" && rest == " %u{20}" && !completion);
    value(e,"%reg{a}","");
    value(e,"%u{0020}"," ");
    value(e,"%u{20}"," ");
    value(e,"%u{25CF}","●");
    value(e,"%u[1f600]","😀");
    value(e,"\"%%{cursor_line}\"","%{cursor_line}");
    value(e,"\"line%{cursor_line}line\"","line1line");
    value(e,"%{cursor_line}","1");
    value(e,"%sh{echo \"hello world\"}","hello world");
    value(e,"%sh{echo '%{cursor_line}'}","1");
    value(e,"%sh{printf 'x\\n\\r\\n'}","x\n");
    value(e,"%sh{printf '%%s' %sh{printf 'abc'}}","abc");
    value(e,"%sh|echo 'a||b'|","a|b");
    value(e,"'a b''c'","a b'c");
    value(e,"\\%{cursor_line}","%{cursor_line}");
    value(e,"\\'foo","'foo");
    value(e,"foo\\ bar\\","foo bar");
    value(e,"'%u{20}'","%u{20}");
    value(e,"%{buffer_name}","[scratch]");
    value(e,"%{language}","text");
    value(e,"%{line_ending}","\n");
    value(e,"%{file_path_absolute}",e.cwd);
    value(e,"%{current_working_directory}",e.cwd);
    value(e,"%{workspace_directory}",e.root);
    editor::select(e,hx::range(0,12));
    value(e,"%{cursor_line}","2");
    value(e,"%{cursor_column}","3");
    value(e,"%{selection_line_start}","1");
    value(e,"%{selection_line_end}","2");
    value(e,"%{selection}","first\n\téπ");
    assert(reg::set(registers,'a',"hello world"));
    value(e,"%reg{a}","hello world");
    error(e,"%u{deadbeef}","could not interpret 'deadbeef' as a Unicode character code");
    error(e,"%u{D800}","could not interpret 'D800' as a Unicode character code");
    error(e,"%{unknown}","unknown variable 'unknown'");
    error(e,"%reg{}","Missing register name");
    error(e,"'a''b","unterminated token a'b");
    error(e,"%sh{echo {}","unterminated token echo {}");
    error(e,"%foo","missing a string delimiter after '%foo'");
    error(e,"%foo([)","unknown expansion 'foo'");
    error(e,"%","'%' was not properly escaped. Please use '%%'");
    var args = reg::Values {};
    var err: u8[>..] = [];
    assert(cmdline::parse(e,"a %%reg{a} hello",args,err,1));
    assert(args.items.len == 2 && reg::get(args,1) == "%reg{a} hello");
    var out: u8[>..] = [];
    assert(!cmdline::expand(e,"echo hello 10%",out,err));
    assert(err == "'%' was not properly escaped. Please use '%%'");
    print("command line and expansion tests passed");
}
