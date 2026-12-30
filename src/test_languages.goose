// Compare the runtime TOML reader to the Python-generated Rust data port.
import std;
import loader.toml_value;
import loader.toml_tree;
import loader.language_config;
import core.syntax;
import core.syntax.languages;
import core.syntax.config;

let SOURCE = embed_file("../languages.toml");

fn test_language_layers() {
    var t = toml::Tree {};
    var err: u8[>..] = [];
    assert(langconfig::profile(t,"rust") < 0);
    assert(langconfig::server(t,"a.b") < 0);
    var config: u8[>..] = [];
    format(config,
        "[language-server.'a.b']\ncommand='run'\nconfig.x=true\n",
        "[[language]]\nname='rust'\nindent={tab-width=4,unit='    '}\nrulers=[1]\n",
        "[[language]]\nname='go'\n",
        "[[language]]\nname='rust'\nformatter={command='fmt',args=['old']}\n");
    assert(langconfig::add(t,config,err));
    config.clear();
    format(config,
        "[language-server.'a.b']\nconfig.'x.y'=0x0F\n",
        "[[language]]\nname='rust'\nformatter=['new']\nrulers=[]\nauto-format=false\n",
        "shebangs=['','a','']\n");
    assert(langconfig::add(t,config,err));
    let server = langconfig::server(t,"a.b");
    assert(toml::text(t,server,"command") == "run");
    let cfg = toml::member(t,server,"config");
    assert(toml::member(t,cfg,"x") < 0);
    assert(toml::unsigned(t,toml::member(t,cfg,"x.y"),15) == 15);
    let list = toml::member(t,0,"language");
    assert(t.entries[list].count == 2 && toml::first(t,list) == langconfig::profile(t,"go"));
    let rust = langconfig::profile(t,"rust");
    assert(rust == t.entries[list].last);
    let indent = toml::member(t,rust,"indent");
    assert(toml::is_table(t,indent) && toml::text(t,toml::field(t,indent,"unit",1)) == "    ");
    let formatter = toml::member(t,rust,"formatter");
    assert(toml::text(t,toml::field(t,formatter,"command",0)) == "new");
    assert(toml::field(t,formatter,"args",1) < 0);
    let rulers = toml::member(t,rust,"rulers");
    assert(toml::is_array(t,rulers) && toml::first(t,rulers) < 0);
    let auto_format = toml::member(t,rust,"auto-format");
    assert(toml::flag(t,auto_format) == 0 && toml::unsigned(t,auto_format) == -1);
    var shebangs: u8[>..] = [];
    assert(toml::strings(t,toml::member(t,rust,"shebangs"),shebangs,'\n'));
    assert(shebangs == "\na\n" && err.len == 0);
    assert(!langconfig::add(t,"[language-server.a]\ncommand=1\ncommand=2",err));
    assert(err.len > 0);
}

fn main() {
    test_language_layers();
    var p = syntax::Profiles {};
    var err: u8[>..] = [];
    assert(syntax::load_profiles(p,SOURCE,err));
    syntax::install_profiles(p);
    assert(syntax::language_count() == syntax::LANGUAGES.len);
    for expected,i in syntax::LANGUAGES {
        assert(syntax::language_id(expected.name) == i);
        let got = syntax::language(i);
        if got != expected { print("Language mismatch: ",expected.name); }
        assert(got == expected);
    }
    assert(syntax::language_name(syntax::detect("/tmp/Cargo.lock","")) == "toml");
    assert(syntax::language_name(syntax::detect("/etc/containers.conf.d/example.conf","")) == "toml");
    assert(syntax::language_name(syntax::detect("/tmp/app","#!/usr/bin/env -S python3.11\n")) == "python");
    assert(syntax::language_name(syntax::detect("/tmp/app.rs","#!/usr/bin/env python\n")) == "rust");
    var q = syntax::Profiles {};
    assert(syntax::load_profiles(q,"[[language]]\nname='custom'\nscope='source.custom'\nfile-types=['rs']\nrainbow-brackets=true\n[[language]]\nname='python'\nrainbow-brackets=false\n",err));
    syntax::install_profiles(q);
    assert(syntax::language_name(syntax::detect("/tmp/app.rs","")) == "custom");
    assert(syntax::language(syntax::language_id("custom")).rainbow_brackets == 1);
    assert(syntax::language(syntax::language_id("python")).rainbow_brackets == 0);
    assert(syntax::language(syntax::language_id("rust")).rainbow_brackets == -1);
    var invalid = syntax::Profiles {};
    assert(!syntax::load_profiles(invalid,"[[language]]\nname='rust'\nrainbow-brackets='always'\n",err));
    var blank = syntax::Profiles {};
    syntax::install_profiles(blank);
    assert(syntax::language_name(syntax::detect("/tmp/app.rs","")) == "rust");
    assert(syntax::language_id("custom") < 0);
    print(syntax::language_count()," language configurations matched");
}
