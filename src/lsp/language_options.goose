// Resolve options retained by an open language server document. Empty
// lists override the built-in list, and a missing key inherits it.
namespace svc;

import core.diagnostic;
import loader.language_services;
import loader.toml_tree;
import loader.toml_value;
import lsp.config;
import lsp.registry;

fn completion_options(user: const toml::Tree&, lang: const u8[:]) -> i64, i64, i64 {
    let path = toml::flag(user,lsp::language_option(user,lang,"path-completion"));
    let options = lsp::language_option(user,lang,"word-completion");
    if options < 0 { return -1,path,lsp::language(lang).word_trigger; }
    let words = toml::flag(user,toml::field(user,options,"enable",0));
    let trigger = toml::unsigned(user,toml::field(user,options,"trigger-length",1),255);
    return words,path,max(trigger,0);
}

fn diagnostic_options(user: const toml::Tree&, lang: const u8[:], persistent: u8[>..]&) -> i64 {
    let sources = lsp::language_option(user,lang,"persistent-diagnostic-sources");
    if sources < 0 { persistent.append(lsp::language(lang).persistent_diagnostics); }
    else { let _ = toml::strings(user,sources,persistent,0); }
    let severity = langconfig::severity(user,lsp::language_option(user,lang,"diagnostic-severity"));
    for level in 1..5 { if severity == diagnostic::label(level) { return level; } }
    4
}

fn configured_save_actions(user: const toml::Tree&, language: const u8[:], out: u8[>..]&) {
    let list = lsp::language_option(user,language,"code-actions-on-save");
    if list < 0 { out.append(lsp::language(language).save_actions); }
    else { let _ = toml::strings(user,list,out,0); }
}
