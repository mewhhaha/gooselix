import os;
import core.editor_config;
import loader.editorconfig;
import loader.toml;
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

fn test_toml_integer() {
    for s in ["166", "+166", "1_6_6", "0xa6", "0x0_A_6", "0o246", "0b1010_0110"] {
        let n,ok = toml::integer(s);
        assert(ok && n == 166);
    }
    for s in ["0","-0","+0","0x0000","0o0_0","0b0_0"] {
        let n,ok = toml::integer(s);
        assert(ok && n == 0);
    }
    for s in ["","_1","1_","0_1","1__0","00","-01","+01","0X11","-0x1","0x+1","0o8","0b2",
              "0x_FF","0b","2.1","0x8000000000000000","9223372036854775808","-9223372036854775809"] {
        let _,ok = toml::integer(s);
        assert(!ok);
    }
    let lo,valid = toml::integer("-9_223_372_036_854_775_808");
    let hi,good = toml::integer("0x7fff_ffff_ffff_ffff");
    assert(valid && good && hi == 9223372036854775807 && lo == -hi-1);
}

fn test_toml_strings() {
    var raw: u8[>..] = [];
    assert(toml::decode("\"\"\"\r\nabc\\ \t\r\n   123\"\"\"",raw) && raw == "abc123");
    raw.clear();
    assert(toml::decode("\"\"\"\"quote\"\"\"\"",raw) && raw == "\"quote\"");
    raw.clear();
    assert(toml::decode("'''''abc'''''",raw) && raw == "''abc''");
    raw.clear();
    assert(toml::decode("\"\\e\\xFF\\u2605\\U0001fabf\"",raw) && raw == "\x1bÿ★🪿");
    for invalid in ["\"bad\\u+012\"", "\"bad\\x-4\"", "'abc\r'", "\"\"\"\\   \"\"\"", "'\x7f'"] {
        raw.clear();
        assert(!toml::decode(invalid,raw));
    }
    let text = "\xef\xbb\xbf[editor] # test\r\n\"scrolloff\" = 5";
    var r = toml::Reader {};
    assert(toml::next(text,r) && r.header && r.section == "editor");
    assert(toml::next(text,r) && r.key == "scrolloff" && text[r.start..r.end] == "5");
    assert(!toml::next(text,r) && !r.error);
    for invalid in ["[editor] mouse=true","x. = 2","x y = 2","\"\"\"a\"\"\" = 1",
                    "# \x01","# \xff","[editor]\rmouse=true"] {
        var reader = toml::Reader {};
        assert(!toml::next(invalid,reader) && reader.error);
    }
}

fn main() {
    test_toml_integer();
    test_toml_strings();
    test_globs();
    test_editor_config();
    print("loader tests passed");
}
