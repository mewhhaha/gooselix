import os;
import stdx.bundle;
import stdx.path;
import core.editor_config;
import loader.editorconfig;
import loader.toml_display;
import loader.toml_grammar;
import loader.toml_scalar;
import loader.toml_tree;
import loader.toml_value;
import stdx.json_tree;
import loader.glob;
import view.document;

fn test_globs() {
    var set = glob::Set {};
    let pattern, ok = glob::compile_set(set, "a/**/b/*.rs", glob::Mode.Ignore);
    assert(ok && glob::matches(set, pattern, "a/b/x.rs"));
    assert(glob::matches(set, pattern, "a/c/d/b/α.rs"));
    assert(!glob::matches(set, pattern, "a/c/b/c/d.rs"));
    let chars, good = glob::compile_set(set, "[!a-c]?\\*.?", glob::Mode.Ignore);
    assert(good && glob::matches(set, chars, "d0*.c") && !glob::matches(set, chars, "a0*.c"));
    let any, valid = glob::compile_set(set, "*/{pkg,{src,lib}}/**/{app,very-long-name}.*", glob::Mode.Default);
    assert(valid && glob::matches(set, any, "/src/app.rs"));
    assert(glob::matches(set, any, "/tmp/lib/sub/very-long-name.py"));
    assert(!glob::matches(set, any, "/none/app.rs"));
    let end, parsed = glob::compile_set(set, "*/{source,config}/[a-z]/**/.config", glob::Mode.Default);
    assert(parsed && glob::matches(set, end, "/config/a/.config"));
    assert(glob::matches(set, end, "/source/c/sub/.config"));
    assert(!glob::matches(set, end, "/source/2/.config"));
    let inside, ok_inside = glob::compile_set(set, "*/abc\\*/β-pkg/*.{rs,go}", glob::Mode.Default);
    assert(ok_inside && glob::matches(set, inside, "/abc*/β-pkg/dir/x.rs"));
    assert(!glob::matches(set, inside, "/abc/β-pkg/dir/x.rs"));
    assert(glob::relative("subdir/*.c") && !glob::relative("*.txt") && !glob::relative("[a/b].c"));
}

fn test_editor_config() {
    let data = "root = true\n[*]\nindent_style = space\n[Makefile]\nindent_style = tab\n[docs/**.txt]\ninsert_final_newline = true\n";
    let p, ok = ec::properties("pkg/Makefile", data);
    assert(ok && p.root && p.values[ec::STYLE] == 0);
    let doc, valid = ec::properties("docs/config/editor.txt", data);
    assert(valid && doc.values[ec::FINAL_NEWLINE] == 1);
    let level, tabs = ec::indent_settings(doc);
    assert(level == 4 && tabs == -1);
    let braces = "[*]\nindent_size = 4\n[*.{nix,yml}{,.foo}]\nindent_size = 2\n";
    for file in ["flake.nix", "config.yml", "flake.nix.foo", "main.rs"] {
        let opts, parsed = ec::properties(file, braces);
        let spaces, width = ec::indent_settings(opts);
        assert(parsed && spaces == -1 && width == (if file == "main.rs" { 4 } else { 2 }));
    }
    let unicode, valid_unicode = ec::properties("a.rs", "　root = true\n　[*.rs]　\n indent_size =　+12　\n");
    assert(valid_unicode && unicode.root && unicode.values[ec::SIZE] == 12);
    let settings = "[*]\nTAB_WIDTH = 23\nindent_style = space\nindent_size = tab\nmax_line_length = 97\ntrim_trailing_whitespace = false\ncharset = latin1\nend_of_line = crlf";
    let opts, parsed = ec::properties("main.rs", settings);
    assert(parsed);
    var file = editor::Document { editor_config: ec::resolve(opts), .. };
    editor::set_language(file, -1);
    editor::detect_indent_and_line_ending(file, "x\n");
    assert(file.tab_width == 23 && file.indent == 16 && ec::charset(file.editor_config) == "windows-1252");
    assert(file.text_width == 97 && file.editor_config.trim_trailing == 0 && file.crlf);
    let _, bad = ec::properties("x.rs", "[*]\nindent_size=9\n[[a]\n");
    assert(!bad);
    assert(ec::lookup("").indent == -1);
}

fn test_toml_integer() {
    for s in ["166", "+166", "1_6_6", "0xa6", "0x0_A_6", "0o246", "0b1010_0110"] {
        let n, ok = toml::integer(s);
        assert(ok && n == 166);
    }
    for s in ["0", "-0", "+0", "0x0000", "0o0_0", "0b0_0"] {
        let n, ok = toml::integer(s);
        assert(ok && n == 0);
    }
    for s in ["", "_1", "1_", "0_1", "1__0", "00", "-01", "+01", "0X11", "-0x1", "0x+1", "0o8", "0b2",
              "0x_FF", "0b", "2.1", "0x8000000000000000", "9223372036854775808", "-9223372036854775809"] {
        let _, ok = toml::integer(s);
        assert(!ok);
    }
    let lo, valid = toml::integer("-9_223_372_036_854_775_808");
    let hi, good = toml::integer("0x7fff_ffff_ffff_ffff");
    assert(valid && good && hi == 9223372036854775807 && lo == -hi-1);
}

fn test_toml_strings() {
    var t = toml::Tree {};
    for pair in [["\"\"\"\r\nabc\\ \t\r\n   123\"\"\"", "abc123"], ["\"\"\"\"quote\"\"\"\"", "\"quote\""],
                 ["'''''abc'''''", "''abc''"], [" \"\\e\\xFF\\u2605\\U0001fabf\" ", "\x1bÿ★🪿"]] {
        assert(toml::text(t, toml::value(t, pair[0])) == pair[1]);
    }
    for invalid in ["", "1 2", "[1] # x", "\"bad\\u+012\"", "\"bad\\x-4\"", "'abc\r'", "\"\"\"\\   \"\"\"", "'\x7f'"] {
        assert(toml::value(t, invalid) < 0);
    }
    var bom = toml::Tree {};
    let root = toml::document(bom, "\xef\xbb\xbf[editor] # test\r\n\"scrolloff\" = 5");
    assert(toml::unsigned(bom, toml::member(bom, toml::member(bom, root, "editor"), "scrolloff")) == 5);
    for invalid in ["[editor] mouse=true", "x. = 2", "x y = 2", "\"\"\"a\"\"\" = 1",
                    "# \x01", "# \xff", "[editor]\rmouse=true"] {
        var bad = toml::Tree {};
        assert(toml::document(bad, invalid) < 0);
    }
}

// What breaks the grammar is reported before an earlier duplicate, which is
// reported before an invalid string in a later line.
fn test_toml_faults() {
    for pair in [["a=1\na=2\nb=]", "missing array opening"], ["a=1\na=2\n\"\x01\"=3", "duplicate key"],
                 ["a=1\na='\x01'", "invalid literal string"], ["a=1\na=2\nb=[", "unclosed array"],
                 ["a=1\na.b=2", "cannot extend value of type integer with a dotted key"]] {
        var t = toml::Tree {};
        assert(toml::document(t, pair[0]) < 0);
        assert(starts_with(t.fault.message, pair[1]));
    }
}

fn test_toml_tree() {
    var t = toml::Tree {};
    let doc = toml::document(t, "[a.b]\n\"c.d\"=0o11\n[a]\nq={a.b=true, text='🌍', tags=[1, 2,]}\ndate=2024-02-29 12:34:56.7890000009z\nf=+1_2.5e-1\n[[a.items]]\nvalue='one'\n[[a.items]]\nvalue='two'\n");
    assert(doc == 0);
    var nodes: json::WireNode[>..] = [];
    toml::values(t, nodes);
    let obj .= json::member(nodes[doc], "a");
    let n, valid = json::as_i64(json::member(json::member(obj, "b"), "c.d"));
    assert(valid && n == 9);
    let flag, good = json::as_bool(json::member(json::member(json::member(obj, "q"), "a"), "b"));
    assert(good && flag);
    let str, ok = json::as_string(json::member(json::member(obj, "q"), "text"));
    assert(ok && str == "🌍");
    let when, date = json::as_string(json::member(obj, "date"));
    assert(date && when == "2024-02-29T12:34:56.789Z");
    let number, decimal = json::as_f64(json::member(obj, "f"));
    assert(decimal && number == 1.25);
    let items .= json::member(obj, "items");
    guard items else { assert(false); return; }
    let one .= items.first;
    guard one else { assert(false); return; }
    let second, present = json::as_string(json::member(one.next, "value"));
    assert(present && second == "two");

    var multiline = toml::Tree {};
    let id = toml::document(multiline, "[a]\n''={x # comment\n= # next\n +nan, y=-nan, z=-inf,}\n");
    assert(id == 0);
    let empty = toml::member(multiline, toml::member(multiline, id, "a"), "");
    assert(empty > 0 && multiline.entries[empty].count == 3);
    var written: u8[>..] = [];
    toml::display(multiline, empty, written);
    assert(written == "{ x = NaN, y = NaN, z = -inf }");

    for invalid in ["a=1e309", "a=-1e800", "a=\n1", "a={x= #no value\n}", "a={x\n.y=1}",
                    "a=1\na=2", "[a]\n[a]", "a.b=1\n[a]", "a={b=1,b=2}", "a={}\na.x=1", "a=1\na.b=1",
                    "a.b=1\na=2", "a=[1,,2]", "a=0b10.1", "a=1_2e+", "a=-01.2", "a=2021-02-29", "a=25:30"] {
        var bad = toml::Tree {};
        assert(toml::document(bad, invalid) < 0);
    }
}

fn test_toml_merge() {
    var t = toml::Tree {};
    let a = toml::document(t, "shell=['a']\nkeep=true\nopts={a=1, b=2, x={p=1, q=2}}\n[[language]]\nname='toml'\nargs=['fmt']\n[[language]]\nname='goose'\n");
    let b = toml::document(t, "opts={a=3, x={p=2}}\nshell=['b', 'c']\nmore=0\n[[language]]\nname='toml'\ncommand='taplo'\n[[language]]\nname='rust'\n");
    assert(a == 0 && b > 0);
    toml::merge(t, a, b, 3);
    assert(t.entries[a].count == 5 && toml::member(t, a, "more") > 0);
    let list = toml::member(t, a, "language");
    assert(t.entries[list].count == 3);
    let goose = t.entries[list].first;
    let merged = t.entries[goose].next;
    assert(t.entries[merged].next == t.entries[list].last);
    assert(toml::member(t, merged, "args") > 0 && toml::member(t, merged, "command") > 0);
    let shell = toml::member(t, a, "shell");
    assert(t.entries[shell].count == 3);
    var nodes: json::WireNode[>..] = [];
    toml::values(t, nodes);
    let last, ok = json::as_string(nodes[t.entries[shell].last]);
    assert(ok && last == "c");
    let opts .= json::member(nodes[a], "opts");
    let changed, number = json::as_i64(json::member(opts, "a"));
    assert(number && changed == 3 && json::member(opts, "b") != null);
    let x .= json::member(opts, "x");
    assert(json::member(x, "p") != null && json::member(x, "q") != null);

    // Replacing a table at the limit drops omitted fields.
    var shallow = toml::Tree {};
    let prior = toml::document(shallow, "x={a=1, b=2}\ny=1");
    let later = toml::document(shallow, "x={a=2}\ny=3");
    toml::merge(shallow, prior, later, 1);
    assert(toml::member(shallow, toml::member(shallow, prior, "x"), "b") < 0);
    assert(toml::unsigned(shallow, toml::member(shallow, prior, "y")) == 3);
}

// Every bundled file must read back as it is in the checkout.
fn test_bundle() {
    for name in bundle::names("", "") {
        var file: u8[>..] = [];
        var bundled: u8[>..] = [];
        assert(path::load(name, file) && bundle::read(name, bundled) && file == bundled);
    }
    var out: u8[>..] = [];
    for name in ["", "a", "languages", "runtime/themes/", "runtime/themes/acid.tom", "zz"] {
        assert(!bundle::read(name, out) && out.len == 0);
    }
    assert(bundle::names("runtime/queries/", "/highlights.scm").len > 300);
}

fn main() {
    test_bundle();
    test_toml_integer();
    test_toml_strings();
    test_toml_faults();
    test_toml_tree();
    test_toml_merge();
    test_globs();
    test_editor_config();
    print("loader tests passed");
}
