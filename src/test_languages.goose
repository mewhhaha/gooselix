// Compare the runtime TOML reader to the Python-generated Rust data port.
import std;
import core.syntax;
import core.syntax.languages;
import core.syntax.config;

let SOURCE = embed_file("../languages.toml");

fn main() {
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
    assert(syntax::load_profiles(q,"[[language]]\nname='custom'\nfile-types=['rs']\nrainbow-brackets=true\n[[language]]\nname='python'\nrainbow-brackets=false\n",err));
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
