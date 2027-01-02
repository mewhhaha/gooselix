#!/usr/bin/env python3
"""Build a file-by-file cross-reference from a checkout of the Helix fork.

The source list comes from Git. Same-path entries are discovered directly.
Explicit entries below document moved code and implementation differences.
Fail on a missing target, an unclassified source, or a stale mapping.
"""
import argparse
from collections import Counter, defaultdict
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "docs/module-map.md"
REVISION = "a4148d280a6f63b36356db23088f70e09a43a406"

# Targets under src/ use an implicit .goose extension. A leading @ selects
# another file relative to the repository root.
MOVED = {
    "xtask/main": "xtask xtask/queries xtask/themes xtask/indent xtask/highlight @Makefile",
    "core/config": "core/syntax/languages term/configuration",
    "core/doc_formatter": "term/ui/formatter term/ui/inline view/wrap core/wrap",
    "core/increment/mod": "core/increment",
    "core/lib": "core/selection core/transaction",
    "core/rope_reader": "view/encoding view/files",
    "core/syntax/display": "core/syntax/highlighter term/ui/syntax term/ui/lexer",
    "core/syntax/rainbow": "core/syntax/rainbow core/syntax/highlighter tree_sitter/worker",
    "core/text_annotations": "term/ui/inline term/ui/formatter term/ui/text_decorations",
    "core/uri": "stdx/uri lsp/lib",
    "event/cpu": "term/application term/terminal",
    "event/runtime": "term/application lsp/services",
    "loader/config": "core/syntax/config core/syntax/languages term/configuration",
    "loader/lib": "term/configuration loader/toml_grammar stdx/path",
    "loader/main": "loader/grammar_build main",
    "lsp_types/code_action": "lsp_types/responses lsp/action lsp/action_hint",
    "lsp_types/document_highlight": "lsp_types/responses lsp/commands lsp/decorations",
    "lsp_types/document_link": "lsp/links lsp/link_cache",
    "lsp_types/file_operations": "lsp/file_operations lsp/file_requests",
    "lsp_types/formatting": "lsp/save lsp/commands",
    "lsp_types/references": "lsp/requests lsp/commands",
    "lsp_types/rename": "lsp_types/responses lsp/commands lsp/edits",
    "lsp_types/workspace_diagnostic": "lsp/pull lsp/reports",
    "lsp_types/workspace_folders": "lsp/client lsp/connections",
    "lsp_types/workspace_symbols": "lsp_types/responses lsp/symbols",
    "parsec/lib": "core/snippets/parser",
    "stdx/cache": "core/syntax/textobject_cache term/ui/editor/render_cache term/ui/picker/row_cache",
    "stdx/cpu": "stdx/cpu platform/linux",
    "stdx/faccess": "stdx/fs stdx/path platform/linux",
    "stdx/protocol": "lsp/protocol lsp/transport dap/transport",
    "stdx/range": "core/selection core/transaction",
    "stdx/rope": "core/chars core/graphemes core/line_index",
    "term/application/event_batch": "term/application/event_batch term/terminal",
    "term/commands/dap": "dap/handlers dap/client term/application/handlers",
    "term/commands/lsp": "lsp/commands lsp/requests term/application/handlers",
    "term/compositor": "term/render term/application term/ui/overlay",
    "term/events": "term/application event/registry",
    "term/handlers": "term/application/handlers term/terminal",
    "term/handlers/code_action_hint": "lsp/action_hint term/render",
    "term/handlers/completion": "term/handlers/completion lsp/completion term/application/handlers",
    "term/handlers/completion/item": "core/completion lsp/completion",
    "term/handlers/completion/path": "lsp/path core/completion stdx/path_pattern",
    "term/handlers/completion/request": "lsp/requests lsp/completion",
    "term/handlers/completion/resolve": "lsp/completion",
    "term/handlers/completion/word": "lsp/word_index core/completion",
    "term/handlers/diagnostics": "lsp/diagnostics lsp/pull",
    "term/handlers/document_colors": "lsp/commands lsp/decorations term/ui/color",
    "term/handlers/document_highlight": "lsp/commands lsp/decorations",
    "term/handlers/document_links": "lsp/link_cache lsp/links term/commands/goto_file",
    "term/handlers/prompt": "term/prompt term/commands/complete",
    "term/handlers/signature_help": "lsp/completion term/ui/lsp/signature_help",
    "term/handlers/snippet": "core/snippets/active lsp/completion",
    "term/handlers/workspace_trust": "term/configuration loader/workspace_trust",
    "term/job": "term/handlers/shell term/application/handlers platform/process",
    "term/keymap/macros": "@scripts/port_tables.py term/keymap/default",
    "term/lib": "term/ui/preview term/handlers/shell term/commands/goto_file",
    "term/main": "main term/startup",
    "term/ui/lsp": "term/ui/lsp/hover term/ui/lsp/signature_help",
    "term/ui/mod": "term/picker term/render loader/walk",
    "term/ui/picker/handlers": "term/picker term/commands/global_search term/commands/global_search/worker",
    "term/ui/picker/query": "term/ui/picker_query",
    "tui/backend/mod": "tui/backend/termina tui/backend/protocol",
    "tui/widgets/block": "tui/widgets/borders",
    "tui/widgets/mod": "tui/widgets/borders tui/widgets/list tui/widgets/table",
    "view/action": "lsp/action",
    "view/annotations": "term/ui/formatter term/ui/inline",
    "view/annotations/diagnostics": "term/ui/text_decorations/diagnostics",
    "view/events": "view/sync term/application",
    "view/lib": "view/editor view/tree term/ui/formatter term/commands/movement",
    "view/handlers": "view/sync term/application/handlers",
    "view/handlers/completion": "lsp/completion term/application/handlers",
    "view/handlers/dap": "dap/handlers",
    "view/handlers/diagnostics": "lsp/diagnostics lsp/reports",
    "view/handlers/lsp": "lsp/handlers lsp/edits view/workspace_edit view/sync",
    "view/handlers/word_index": "lsp/word_index lsp/word_changes lsp/word_pending lsp/word_worker",
    "view/info": "term/ui/info",
    "view/keyboard": "view/input term/keymap term/keymap/codes",
    "view/view": "view/editor view/jump view/tree view/wrap term/ui/formatter",
    "vcs/git": "vcs/baseline vcs/status git/repository git/refs git/odb git/index git/status git/worktree git/dirwalk git/filter",
    "vcs/lib": "vcs/baseline vcs/service vcs/status_task",
}

# Rust modules with no separate counterpart in the Linux executable.
# Generated method name constants alone do not count as a protocol client.
OMITTED = {
    "core/macros": "Rust collection macro",
    "tui/backend/crossterm": "The Linux build uses the Termina backend",
    "view/macros": "Rust borrow and lookup macros",
}
for crate in ("stdx", "tui"):
    OMITTED[crate + "/lib"] = "Rust crate exports"

# Tests are grouped by behavior. A link means related coverage. Only the
# extracted JSONL fixtures contain the actual upstream generated cases.
TESTS = {
    "core/doc_formatter/test": "test_tui @tests/windows.py",
    "core/test": "@scripts/core_cases.py @scripts/port_cases.py",
    "dap/transport/tests": "test_services @tests/services/integration.py",
    "event/test": "test_services @tests/services/integration.py",
    "lsp/transport/tests": "test_services @tests/services/transport.py @tests/services/integration.py",
    "term/application/cursor_smear_tests": "test_tui_cursor @tests/tui_cursor.py",
    "term/review/tests": "test_review @tests/services/review.py",
    "term/ui/editor/render_cache/tests": "test_tui test_tui_bench",
    "tui/backend/test": "test_tui @tests/terminal.py",
    "vcs/diff/worker/test": "@tests/services/hunks.py test_services",
    "vcs/git/test": "@tests/services/git_store.py @tests/services/git_library.py @tests/services/status.py test_services",
    "view/view/checkpoint_tests": "test_history test_editor @tests/windows.py",
    "helix-core/tests/indent": "test_core_indent @tests/core_indent.py",
    "helix-stdx/tests/path": "test_paths @tests/paths.py",
    "helix-term/tests/test/commands/queued_save_paths": "test_writer @tests/writes.py @tests/terminal.py",
    "helix-term/tests/test/commands/reverse_search": "@tests/core_prompt.py",
    "helix-term/tests/test/commands/workspace_edit": "@tests/services/editor.py @tests/services/resource_sequences.py test_services",
    "helix-term/tests/test/commands/write": "@tests/cli.py @tests/services/editor.py",
    "helix-term/tests/test/config_refresh": "@tests/cli.py @tests/terminal.py",
    "helix-term/tests/test/dap_background": "@tests/services/background.py @tests/services/integration.py",
    "helix-term/tests/test/helpers": "test_cases @scripts/port_cases.py",
    "helix-term/tests/test/highlight_cache": "test_tree_sitter test_tui",
    "helix-term/tests/test/textobject_cache": "test_tree_sitter @tests/core_syntax.py",
    "helix-tui/tests/terminal": "test_tui @tests/tui_protocol.py",
    "helix-tui/tests/text": "test_tui",
    "helix-tui/tests/widgets_block": "test_tui",
    "helix-tui/tests/widgets_list": "test_tui",
    "helix-tui/tests/widgets_paragraph": "test_tui",
    "helix-tui/tests/widgets_table": "test_tui",
    "helix-view/benches/word_index": "test_words @tests/services/words.py",
}

# The matching file is the starting point. Add targets for logic that moved
# as a group when splitting large modules.
ADDITIONAL = {
    "core/history": "core/history/compose",
    "core/diff": "core/diff/myers core/diff/postprocess",
    "core/fuzzy": "core/fuzzy_normalize",
    "core/indent": "core/indent/query",
    "core/search": "core/search/compiler core/search/literal core/search/automaton core/search/matcher core/search/workspace",
    "core/syntax": "core/syntax/tree_sitter core/syntax/layers",
    "loader/grammar": "loader/grammar_build loader/grammar_inputs @tests/grammars.py",
    "lsp_types/semantic_tokens": "lsp_types/schema lsp_types/codec @tests/lsp_types.py",
    "lsp/client": "lsp/connections lsp/requests lsp/buffer @tests/services/transactions.py",
    "lsp_types/window": "lsp/requests term/application/handlers @tests/lsp_client_requests.py",
    "dap/lib": "dap/progress @tests/dap_progress.py",
    "dap/client": "dap/handlers dap/registry dap/progress dap/threads dap/stack @tests/dap_threads.py",
    "dap_types/lib": "dap_types/records dap_types/codec @tests/services/generate.py @tests/dap_types.py",
    "term/application": "term/terminal term/application/handlers term/render term/startup",
    "term/application/diagnostic_batch": "lsp/handlers lsp/bulk_diagnostics lsp/persistent lsp/diagnostic_rows",
    "term/args": "term/startup @tests/startup.py",
    "term/commands": "term/commands/command term/commands/static term/commands/edit term/commands/movement",
    "term/commands/typed": "term/commands/registry term/commands/typed_files term/commands/options",
    "term/review": "term/review/arguments term/review/commands term/review/schema",
    "term/config": "term/settings term/configuration term/config/validation view/settings view/setting_names",
    "term/keymap": "term/keymap/codes term/input @tests/keymaps.py",
    "term/ui/editor": "term/input term/commands/repeat term/render @tests/repeat.py",
    "term/ui/picker": "term/picker term/ui/picker_match term/ui/preview",
    "term/ui/prompt": "term/prompt term/ui/line",
    "view/document": "view/files view/encoding view/detect_encoding view/formatter",
    "view/editor": "view/sync view/jump view/writes stdx/write_job",
}
GENERATED = {
    "core/syntax/config": "core/syntax/config @scripts/port_tables.py",
    "term/keymap/default": "term/keymap/default @scripts/port_tables.py",
    "lsp_types/request": "lsp_types/request @tests/services/generate.py",
    "lsp_types/notification": "lsp_types/notification @tests/services/generate.py",
    "lsp_types/error_codes": "lsp_types/error_codes @tests/services/generate.py",
}
for name in (
    "call_hierarchy code_lens folding_range inline_completion inline_value linked_editing "
    "lsif moniker selection_range trace type_hierarchy"
).split():
    GENERATED["lsp_types/" + name] = "lsp_types/schema lsp_types/codec @scripts/port_protocol.py"
BUILD = {
    "helix-loader/build": "main term/health",
    "helix-term/build": "loader/grammar_build @Makefile",
}


def module(source):
    crate, sep, subpath = source.partition("/src/")
    if sep:
        return crate.removeprefix("helix-").replace("-", "_") + "/" + subpath[:-3]
    return source[:-3]


def destination(source):
    key = module(source)
    if key in OMITTED:
        return "Omitted", OMITTED[key]
    if key in BUILD:
        return "Build", BUILD[key]
    if key in TESTS:
        return "Test", TESTS[key]
    if source.startswith("helix-term/tests/"):
        name = source.removeprefix("helix-term/tests/").removeprefix("test/")[:-3]
        return "Extracted", f"@tests/helix/{name}.jsonl"
    if source.startswith("tests/"):
        return "Sample", "Rust source used as test input"
    if key in MOVED:
        return "Adapted", MOVED[key]
    if key in GENERATED:
        return "Generated", GENERATED[key]
    if key in ADDITIONAL:
        return "Split", key + " " + ADDITIONAL[key]
    return "Same path", key


def links(files):
    result = []
    for name in files.split():
        target = name[1:] if name.startswith("@") else f"src/{name}.goose"
        if not (ROOT / target).is_file():
            raise SystemExit(f"No such port target: {target}")
        label = target.removeprefix("src/")
        result.append(f"[`{label}`](../{target})")
    return ", ".join(result)


def inventory(source):
    git = ["git", "-C", source]
    output = subprocess.check_output(git + ["ls-tree", "-r", "--name-only", REVISION], text=True)
    sources = sorted(f for f in output.splitlines() if f.endswith(".rs"))
    named = set()
    for table in (BUILD, MOVED, OMITTED, TESTS, ADDITIONAL, GENERATED):
        if duplicate := named.intersection(table):
            raise SystemExit(f"Duplicate routes: {sorted(duplicate)}")
        named.update(table)
    if stale := named - set(map(module, sources)):
        raise SystemExit(f"Stale routes: {sorted(stale)}")
    groups = defaultdict(list)
    counts = Counter()
    for f in sources:
        name, local = f.split("/", 1)
        approach, value = destination(f)
        counts[approach] += 1
        target = value if approach in ("Omitted", "Sample") else links(value)
        url = f"https://github.com/mewhhaha/helix/blob/{REVISION}/{f}"
        groups[name].append(f"| [`{local}`]({url}) | {approach} | {target} |")
    lines = [
        "# Helix source map", "",
        f"This index covers all {len(sources)} tracked `.rs` files at "
        f"[`mewhhaha/helix@{REVISION[:8]}`](https://github.com/mewhhaha/helix/tree/{REVISION}). "
        "Goose links below omit the `src/` prefix. Large modules link to their main entry points. "
        "These links track where the work lives. See [verification](porting.md) for what the tests exercise.", "",
        "| Route | Files | Meaning |", "| --- | ---: | --- |",
    ]
    for kind, note in [
        ("Same path", "The crate-relative name is preserved in Goose"),
        ("Split", "The matching module shares behavior with additional files"),
        ("Adapted", "The implementation moved or uses a different abstraction"),
        ("Generated", "A converter reads the original declarations or data"),
        ("Build", "The Goose CLI and build handle versioning and grammar installation"),
        ("Extracted", "The exporter captured cases from the original test generator"),
        ("Test", "Related test coverage or support code, grouped by behavior"),
        ("Sample", "Upstream input data with a Rust extension"),
        ("Omitted", "No separate port for the reason shown"),
    ]:
        lines.append(f"| {kind} | {counts[kind]} | {note} |")
    lines += [
        "",
        "The editor stores UTF-8 bytes in contiguous buffers, so rope readers and chunk iterators "
        "become byte slices and indexed operations. A Linux event loop, subprocesses and deferred work "
        "handle the tasks that use Tokio and thread pools in the Rust application. "
        "Protocol fields are decoded at their call sites when a standalone type is unnecessary.", "",
        "Regenerate this index with `python3 scripts/port_inventory.py ../helix`. "
        "Add `--check` to verify the routes and the checked-in document.", "",
        " · ".join(f"[{name}](#{name})" for name in groups),
    ]
    for name, rows in groups.items():
        lines.extend(["", f"## {name}", "", "| Source | Route | Destination or reason |",
                      "| --- | --- | --- |", *rows])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Checkout containing the pinned Helix revision")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    text = inventory(args.source)
    if args.check:
        if not OUT.exists() or OUT.read_text() != text:
            raise SystemExit("docs/module-map.md needs regeneration")
    else:
        OUT.write_text(text)
    count = sum(line.startswith("| [") for line in text.splitlines())
    print(f"Verified {count} source files in {OUT.name}")


if __name__ == "__main__":
    main()
