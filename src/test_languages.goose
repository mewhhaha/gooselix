// Compare the runtime TOML reader to the Python-generated Rust data port.
import stdx.bundle;
import std;
import os;
import loader.toml_value;
import loader.toml_tree;
import loader.language_config;
import core.syntax;
import core.syntax.languages;
import core.syntax.config;

var source: u8[>..] = [];

fn test_language_layers() {
    var t = toml::Tree {};
    var err: u8[>..] = [];
    assert(langconfig::profile(t, "rust") < 0);
    assert(langconfig::server(t, "a.b") < 0);
    var config: u8[>..] = [];
    format(config,
        "[language-server.'a.b']\ncommand='run'\nconfig.x=true\n",
        "[[language]]\nname='rust'\nindent={tab-width=4,unit='    '}\nrulers=[1]\n",
        "[[language]]\nname='go'\n",
        "[[language]]\nname='rust'\nformatter={command='fmt',args=['old']}\n");
    assert(langconfig::add(t, config, err));
    config.clear();
    format(config,
        "[language-server.'a.b']\nconfig.'x.y'=0x0F\n",
        "[[language]]\nname='rust'\nformatter=['new']\nrulers=[]\nauto-format=false\n",
        "shebangs=['','a','']\n");
    assert(langconfig::add(t, config, err));
    let server = langconfig::server(t, "a.b");
    assert(toml::text(t, server, "command") == "run");
    let cfg = toml::member(t, server, "config");
    assert(toml::member(t, cfg, "x") < 0);
    assert(toml::unsigned(t, toml::member(t, cfg, "x.y"), 15) == 15);
    let list = toml::member(t, 0, "language");
    assert(t.entries[list].count == 2 && toml::first(t, list) == langconfig::profile(t, "go"));
    let rust = langconfig::profile(t, "rust");
    assert(rust == t.entries[list].last);
    let indent = toml::member(t, rust, "indent");
    assert(toml::is_table(t, indent) && toml::text(t, toml::field(t, indent, "unit", 1)) == "    ");
    let formatter = toml::member(t, rust, "formatter");
    assert(toml::text(t, toml::field(t, formatter, "command", 0)) == "new");
    assert(toml::field(t, formatter, "args", 1) < 0);
    let rulers = toml::member(t, rust, "rulers");
    assert(toml::is_array(t, rulers) && toml::first(t, rulers) < 0);
    let auto_format = toml::member(t, rust, "auto-format");
    assert(toml::flag(t, auto_format) == 0 && toml::unsigned(t, auto_format) == -1);
    var shebangs: u8[>..] = [];
    assert(toml::strings(t, toml::member(t, rust, "shebangs"), shebangs, '\n'));
    assert(shebangs == "\na\n" && err.len == 0);
    assert(!langconfig::add(t, "[language-server.a]\ncommand=1\ncommand=2", err));
    assert(err.len > 0);
}

fn test_service_options() {
    for entry in [
        "language-servers=[{name='x',only-features=['unknown']}]",
        "language-servers=[{name='x',except-features='format'}]",
        "word-completion=[true,0]", "word-completion.trigger-length=256",
        "path-completion=1", "diagnostic-severity='warn'", "roots=['[']",
        "workspace-lsp-roots=[1]", "persistent-diagnostic-sources=true",
        "code-actions-on-save={}", "language-id=false",
    ] {
        var source: u8[>..] = [];
        format(source, "[[language]]\nname='rust'\n", entry);
        var err: u8[>..] = [];
        var p = syntax::Profiles {};
        assert(!syntax::load_profiles(p, source, err) && err.len > 0);
    }
    for entry in [
        "[language-server.x]\nargs=[]", "[language-server.x]\ncommand=1",
        "[language-server.gopls]\nargs=[1]", "[language-server.gopls]\ntimeout=-1",
        "[language-server.gopls]\nenvironment={FLAG=true}",
        "[language-server.gopls]\nrequired-root-patterns=['[']",
    ] {
        var err: u8[>..] = [];
        var p = syntax::Profiles {};
        assert(!syntax::load_profiles(p, entry, err) && err.len > 0);
    }
    var t = toml::Tree {};
    var err: u8[>..] = [];
    // Only the merged configuration is deserialized, so the second
    // file can repair a type mismatch or supply a missing command.
    assert(langconfig::add(t, "[language-server.x]\nargs=[1]\n[language-server.gopls]\ntimeout=0", err));
    assert(langconfig::add(t, "[language-server.x]\ncommand='run'\nargs=[]\n[[language]]\nname='go'\nword-completion=[true,4]\ndiagnostic-severity={warning={}}\n", err));
    var p = syntax::Profiles {};
    assert(syntax::load_profiles(p, t, err));
}

// Compare filename and shebang detection in the generated and live loaders.
fn detection_cases(runtime: bool) {
    var data: u8[>..] = [];
    read_stdin(data);
    var cases = 0;
    if runtime || starts_with(data, "c") {
        var p = syntax::Profiles {};
        var t = toml::Tree {};
        var err: u8[>..] = [];
        if runtime { assert(langconfig::add(t, source, err)); }
        if starts_with(data, "c") {
            let config, _, present = split_once(data[1..], 0);
            assert(present && langconfig::add(t, config, err));
            cases = config.len+2;
        }
        assert(syntax::load_profiles(p, t, err));
        syntax::install_profiles(p);
    }
    var out: u8[>..] = [];
    for row in split(data[cases..], '\0') {
        if row.len == 0 { continue; }
        let name, text, _ = split_once(row[1..], 31);
        let id = if row[0] == 'n' { syntax::language_id(name) }
                 else if row[0] == 's' { syntax::language_for_scope(name) }
                 else { syntax::detect(name, text) };
        if id < 0 { out.push('?'); }
        else { out.append(syntax::language_name(id)); }
        out.push('\n');
    }
    write_stdout(out);
}

fn main() {
    assert(bundle::read("languages.toml", source));
    if arg_count() > 1 {
        var mode: u8[>..] = [];
        arg(1, mode);
        detection_cases(mode == "runtime");
        return;
    }
    test_language_layers();
    test_service_options();
    var p = syntax::Profiles {};
    var err: u8[>..] = [];
    assert(syntax::load_profiles(p, source, err));
    syntax::install_profiles(p);
    assert(syntax::language_count() == syntax::LANGUAGES.len);
    for expected, i in syntax::LANGUAGES {
        assert(syntax::language_id(expected.name) == i);
        let got = syntax::language(i);
        if got != expected { print("Language mismatch: ", expected.name); }
        assert(got == expected);
    }
    assert(syntax::language_name(syntax::detect("/tmp/Cargo.lock", "")) == "toml");
    assert(syntax::language_name(syntax::detect("/etc/containers.conf.d/example.conf", "")) == "toml");
    assert(syntax::language_name(syntax::detect("/tmp/app", "#!/usr/bin/env -S python3.11\n")) == "python");
    assert(syntax::language_name(syntax::detect("/tmp/app.rs", "#!/usr/bin/env python\n")) == "rust");
    var q = syntax::Profiles {};
    assert(syntax::load_profiles(q, "[[language]]\nname='custom'\nscope='source.custom'\nfile-types=['rs']\nrainbow-brackets=true\n[[language]]\nname='python'\nrainbow-brackets=false\n", err));
    syntax::install_profiles(q);
    assert(syntax::language_name(syntax::detect("/tmp/app.rs", "")) == "custom");
    assert(syntax::language(syntax::language_id("custom")).rainbow_brackets == 1);
    assert(syntax::language(syntax::language_id("python")).rainbow_brackets == 0);
    assert(syntax::language(syntax::language_id("rust")).rainbow_brackets == -1);
    var invalid = syntax::Profiles {};
    assert(!syntax::load_profiles(invalid, "[[language]]\nname='rust'\nrainbow-brackets='always'\n", err));
    var tied = syntax::Profiles {};
    var rules: u8[>..] = [];
    // The later match has the same length as the exact filename.
    // The longer relative path takes precedence over both.
    format(rules,
        "[[language]]\nname='rust'\nfile-types=[{glob='binary'}, {glob='src/binary'}, {glob='b*'}]\n",
        "[[language]]\nname='python'\nfile-types=[{glob='binar*'}, {glob='*y'}]\n",
        "[[language]]\nname='go'\nfile-types=[{glob='src/{c,d}/*.h'}, {glob='*p'}]\n");
    assert(syntax::load_profiles(tied, rules, err));
    syntax::install_profiles(tied);
    for _ in 2 {
        assert(syntax::language_name(syntax::detect("/tmp/binary", "")) == "python");
        assert(syntax::language_name(syntax::detect("/tmp/src/binary", "")) == "rust");
        assert(syntax::language_name(syntax::detect("/src/c/dir/abc.h", "")) == "go");
        assert(syntax::language_name(syntax::detect("/tmp/bp", "")) == "go");
        assert(syntax::language_name(syntax::detect("/tmp/by", "")) == "python");
    }
    var blank = syntax::Profiles {};
    syntax::install_profiles(blank);
    assert(syntax::language_name(syntax::detect("/tmp/app.rs", "")) == "rust");
    assert(syntax::language_id("custom") < 0);
    print(syntax::language_count(), " language configurations matched");
}
