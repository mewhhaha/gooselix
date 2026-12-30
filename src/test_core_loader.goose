import os;
import core.editor_config;
import loader.editorconfig;
import loader.glob;
import view.document;

fn test_globs() {
    var set = glob::Set {};
    let pattern,ok = glob::compile(set,"a/**/b/*.rs",false);
    assert(ok && glob::matches(set,pattern,"a/b/x.rs"));
    assert(glob::matches(set,pattern,"a/c/d/b/α.rs"));
    assert(!glob::matches(set,pattern,"a/c/b/c/d.rs"));
    let chars,good = glob::compile(set,"[!a-c]?\\*.?",false);
    assert(good && glob::matches(set,chars,"d0*.c") && !glob::matches(set,chars,"a0*.c"));
    assert(glob::relative("subdir/*.c") && !glob::relative("*.txt") && !glob::relative("[a/b].c"));
}

fn test_editor_config() {
    let data = "root = true\n[*]\nindent_style = space\n[Makefile]\nindent_style = tab\n[docs/**.txt]\ninsert_final_newline = true\n";
    let p,ok = ec::properties("pkg/Makefile",data);
    assert(ok && p.root && p.values[ec::STYLE] == 0);
    let doc,valid = ec::properties("docs/config/editor.txt",data);
    assert(valid && doc.values[ec::FINAL_NEWLINE] == 1);
    let level,tabs = ec::indent_settings(doc);
    assert(level == 4 && tabs == -1);
    let braces = "[*]\nindent_size = 4\n[*.{nix,yml}{,.foo}]\nindent_size = 2\n";
    for file in ["flake.nix","config.yml","flake.nix.foo","main.rs"] {
        let opts,parsed = ec::properties(file,braces);
        let spaces,width = ec::indent_settings(opts);
        assert(parsed && spaces == -1 && width == (if file == "main.rs" { 4 } else { 2 }));
    }
    let unicode,valid_unicode = ec::properties("a.rs","　root = true\n　[*.rs]　\n indent_size =　+12　\n");
    assert(valid_unicode && unicode.root && unicode.values[ec::SIZE] == 12);
    let settings = "[*]\nTAB_WIDTH = 23\nindent_style = space\nindent_size = tab\nmax_line_length = 97\ntrim_trailing_whitespace = false\ncharset = latin1\nend_of_line = crlf";
    let opts,parsed = ec::properties("main.rs",settings);
    assert(parsed);
    var file = editor::Document {};
    ec::apply_properties(file,opts);
    assert(file.tab_width == 23 && file.indent == 16 && file.encoding == "windows-1252");
    assert(file.text_width == 97 && file.trim_trailing == 0 && file.crlf);
    let _,bad = ec::properties("x.rs","[*]\nindent_size=9\n[[a]\n");
    assert(!bad);
    ec::apply(file);
}

fn main() {
    test_globs();
    test_editor_config();
    print("loader tests passed");
}
