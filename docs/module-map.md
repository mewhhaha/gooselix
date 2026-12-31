# Helix source map

This index covers all 281 tracked `.rs` files at [`mewhhaha/helix@a4148d28`](https://github.com/mewhhaha/helix/tree/a4148d280a6f63b36356db23088f70e09a43a406). Goose links below omit the `src/` prefix. Large modules link to their main entry points. These links track where the work lives. See [verification](porting.md) for what the tests exercise.

| Route | Files | Meaning |
| --- | ---: | --- |
| Same path | 106 | The crate-relative name is preserved in Goose |
| Split | 27 | The matching module shares behavior with additional files |
| Adapted | 78 | The implementation moved or uses a different abstraction |
| Generated | 16 | A converter reads the original declarations or data |
| Build | 2 | The Goose CLI and build handle versioning and grammar installation |
| Extracted | 10 | The exporter captured cases from the original test generator |
| Test | 30 | Related test coverage or support code, grouped by behavior |
| Sample | 7 | Upstream input data with a Rust extension |
| Omitted | 5 | No separate port for the reason shown |

The editor stores UTF-8 bytes in contiguous buffers, so rope readers and chunk iterators become byte slices and indexed operations. A Linux event loop, subprocesses and deferred work handle the tasks that use Tokio and thread pools in the Rust application. Protocol fields are decoded at their call sites when a standalone type is unnecessary.

Regenerate this index with `python3 scripts/port_inventory.py ../helix`. Add `--check` to verify the routes and the checked-in document.

[helix-core](#helix-core) · [helix-dap-types](#helix-dap-types) · [helix-dap](#helix-dap) · [helix-event](#helix-event) · [helix-loader](#helix-loader) · [helix-lsp-types](#helix-lsp-types) · [helix-lsp](#helix-lsp) · [helix-parsec](#helix-parsec) · [helix-stdx](#helix-stdx) · [helix-term](#helix-term) · [helix-tui](#helix-tui) · [helix-vcs](#helix-vcs) · [helix-view](#helix-view) · [tests](#tests) · [xtask](#xtask)

## helix-core

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/auto_pairs.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/auto_pairs.rs) | Same path | [`core/auto_pairs.goose`](../src/core/auto_pairs.goose) |
| [`src/case_conversion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/case_conversion.rs) | Same path | [`core/case_conversion.goose`](../src/core/case_conversion.goose) |
| [`src/chars.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/chars.rs) | Same path | [`core/chars.goose`](../src/core/chars.goose) |
| [`src/command_line.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/command_line.rs) | Same path | [`core/command_line.goose`](../src/core/command_line.goose) |
| [`src/comment.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/comment.rs) | Same path | [`core/comment.goose`](../src/core/comment.goose) |
| [`src/completion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/completion.rs) | Same path | [`core/completion.goose`](../src/core/completion.goose) |
| [`src/config.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/config.rs) | Adapted | [`core/syntax/languages.goose`](../src/core/syntax/languages.goose), [`term/configuration.goose`](../src/term/configuration.goose) |
| [`src/diagnostic.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/diagnostic.rs) | Same path | [`core/diagnostic.goose`](../src/core/diagnostic.goose) |
| [`src/diff.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/diff.rs) | Split | [`core/diff.goose`](../src/core/diff.goose), [`core/diff/myers.goose`](../src/core/diff/myers.goose), [`core/diff/postprocess.goose`](../src/core/diff/postprocess.goose) |
| [`src/doc_formatter.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/doc_formatter.rs) | Adapted | [`term/ui/formatter.goose`](../src/term/ui/formatter.goose), [`term/ui/inline.goose`](../src/term/ui/inline.goose), [`view/wrap.goose`](../src/view/wrap.goose), [`core/wrap.goose`](../src/core/wrap.goose) |
| [`src/doc_formatter/test.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/doc_formatter/test.rs) | Test | [`test_tui.goose`](../src/test_tui.goose), [`tests/windows.py`](../tests/windows.py) |
| [`src/editor_config.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/editor_config.rs) | Same path | [`core/editor_config.goose`](../src/core/editor_config.goose) |
| [`src/fuzzy.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/fuzzy.rs) | Split | [`core/fuzzy.goose`](../src/core/fuzzy.goose), [`core/fuzzy_normalize.goose`](../src/core/fuzzy_normalize.goose) |
| [`src/graphemes.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/graphemes.rs) | Same path | [`core/graphemes.goose`](../src/core/graphemes.goose) |
| [`src/history.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/history.rs) | Split | [`core/history.goose`](../src/core/history.goose), [`core/history/compose.goose`](../src/core/history/compose.goose) |
| [`src/increment/date_time.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/increment/date_time.rs) | Same path | [`core/increment/date_time.goose`](../src/core/increment/date_time.goose) |
| [`src/increment/integer.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/increment/integer.rs) | Same path | [`core/increment/integer.goose`](../src/core/increment/integer.goose) |
| [`src/increment/mod.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/increment/mod.rs) | Adapted | [`core/increment.goose`](../src/core/increment.goose) |
| [`src/indent.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/indent.rs) | Split | [`core/indent.goose`](../src/core/indent.goose), [`core/indent/query.goose`](../src/core/indent/query.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/lib.rs) | Adapted | [`core/selection.goose`](../src/core/selection.goose), [`core/transaction.goose`](../src/core/transaction.goose) |
| [`src/line_ending.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/line_ending.rs) | Same path | [`core/line_ending.goose`](../src/core/line_ending.goose) |
| [`src/macros.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/macros.rs) | Omitted | Rust collection macro |
| [`src/match_brackets.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/match_brackets.rs) | Same path | [`core/match_brackets.goose`](../src/core/match_brackets.goose) |
| [`src/movement.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/movement.rs) | Same path | [`core/movement.goose`](../src/core/movement.goose) |
| [`src/object.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/object.rs) | Same path | [`core/object.goose`](../src/core/object.goose) |
| [`src/position.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/position.rs) | Same path | [`core/position.goose`](../src/core/position.goose) |
| [`src/rope_reader.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/rope_reader.rs) | Adapted | [`view/encoding.goose`](../src/view/encoding.goose), [`view/files.goose`](../src/view/files.goose) |
| [`src/search.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/search.rs) | Split | [`core/search.goose`](../src/core/search.goose), [`core/search/compiler.goose`](../src/core/search/compiler.goose), [`core/search/matcher.goose`](../src/core/search/matcher.goose), [`core/search/workspace.goose`](../src/core/search/workspace.goose) |
| [`src/selection.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/selection.rs) | Same path | [`core/selection.goose`](../src/core/selection.goose) |
| [`src/snippets.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/snippets.rs) | Same path | [`core/snippets.goose`](../src/core/snippets.goose) |
| [`src/snippets/active.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/snippets/active.rs) | Same path | [`core/snippets/active.goose`](../src/core/snippets/active.goose) |
| [`src/snippets/elaborate.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/snippets/elaborate.rs) | Same path | [`core/snippets/elaborate.goose`](../src/core/snippets/elaborate.goose) |
| [`src/snippets/parser.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/snippets/parser.rs) | Same path | [`core/snippets/parser.goose`](../src/core/snippets/parser.goose) |
| [`src/snippets/render.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/snippets/render.rs) | Same path | [`core/snippets/render.goose`](../src/core/snippets/render.goose) |
| [`src/surround.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/surround.rs) | Same path | [`core/surround.goose`](../src/core/surround.goose) |
| [`src/syntax.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/syntax.rs) | Split | [`core/syntax.goose`](../src/core/syntax.goose), [`core/syntax/tree_sitter.goose`](../src/core/syntax/tree_sitter.goose), [`core/syntax/layers.goose`](../src/core/syntax/layers.goose), [`core/syntax/cursor.goose`](../src/core/syntax/cursor.goose) |
| [`src/syntax/config.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/syntax/config.rs) | Generated | [`core/syntax/config.goose`](../src/core/syntax/config.goose), [`scripts/port_tables.py`](../scripts/port_tables.py) |
| [`src/syntax/display.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/syntax/display.rs) | Adapted | [`core/syntax/highlighter.goose`](../src/core/syntax/highlighter.goose), [`term/ui/syntax.goose`](../src/term/ui/syntax.goose) |
| [`src/syntax/rainbow.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/syntax/rainbow.rs) | Adapted | [`core/syntax/highlighter.goose`](../src/core/syntax/highlighter.goose), [`core/syntax/transport.goose`](../src/core/syntax/transport.goose), [`core/syntax/bridge.c`](../src/core/syntax/bridge.c) |
| [`src/syntax/textobject_cache.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/syntax/textobject_cache.rs) | Same path | [`core/syntax/textobject_cache.goose`](../src/core/syntax/textobject_cache.goose) |
| [`src/test.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/test.rs) | Test | [`scripts/core_cases.py`](../scripts/core_cases.py), [`scripts/port_cases.py`](../scripts/port_cases.py) |
| [`src/text_annotations.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/text_annotations.rs) | Adapted | [`term/ui/inline.goose`](../src/term/ui/inline.goose), [`term/ui/formatter.goose`](../src/term/ui/formatter.goose), [`term/ui/text_decorations.goose`](../src/term/ui/text_decorations.goose) |
| [`src/textobject.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/textobject.rs) | Same path | [`core/textobject.goose`](../src/core/textobject.goose) |
| [`src/transaction.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/transaction.rs) | Same path | [`core/transaction.goose`](../src/core/transaction.goose) |
| [`src/uri.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/uri.rs) | Adapted | [`stdx/uri.goose`](../src/stdx/uri.goose), [`lsp/lib.goose`](../src/lsp/lib.goose) |
| [`src/wrap.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src/wrap.rs) | Same path | [`core/wrap.goose`](../src/core/wrap.goose) |
| [`tests/indent.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/tests/indent.rs) | Test | [`test_core_indent.goose`](../src/test_core_indent.goose), [`tests/core_indent.py`](../tests/core_indent.py) |

## helix-dap-types

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-dap-types/src/lib.rs) | Split | [`dap_types/lib.goose`](../src/dap_types/lib.goose), [`dap_types/records.goose`](../src/dap_types/records.goose), [`dap_types/codec.goose`](../src/dap_types/codec.goose), [`tests/services/generate.py`](../tests/services/generate.py), [`tests/dap_types.py`](../tests/dap_types.py) |

## helix-dap

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/client.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-dap/src/client.rs) | Split | [`dap/client.goose`](../src/dap/client.goose), [`dap/handlers.goose`](../src/dap/handlers.goose), [`dap/registry.goose`](../src/dap/registry.goose), [`dap/progress.goose`](../src/dap/progress.goose), [`dap/threads.goose`](../src/dap/threads.goose), [`dap/stack.goose`](../src/dap/stack.goose), [`tests/dap_threads.py`](../tests/dap_threads.py) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-dap/src/lib.rs) | Split | [`dap/lib.goose`](../src/dap/lib.goose), [`dap/progress.goose`](../src/dap/progress.goose), [`tests/dap_progress.py`](../tests/dap_progress.py) |
| [`src/registry.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-dap/src/registry.rs) | Same path | [`dap/registry.goose`](../src/dap/registry.goose) |
| [`src/transport.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-dap/src/transport.rs) | Same path | [`dap/transport.goose`](../src/dap/transport.goose) |
| [`src/transport/tests.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-dap/src/transport/tests.rs) | Test | [`test_services.goose`](../src/test_services.goose), [`tests/services/integration.py`](../tests/services/integration.py) |

## helix-event

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/cancel.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/cancel.rs) | Same path | [`event/cancel.goose`](../src/event/cancel.goose) |
| [`src/cpu.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/cpu.rs) | Adapted | [`term/application.goose`](../src/term/application.goose), [`term/terminal.goose`](../src/term/terminal.goose) |
| [`src/debounce.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/debounce.rs) | Same path | [`event/debounce.goose`](../src/event/debounce.goose) |
| [`src/hook.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/hook.rs) | Same path | [`event/hook.goose`](../src/event/hook.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/lib.rs) | Same path | [`event/lib.goose`](../src/event/lib.goose) |
| [`src/redraw.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/redraw.rs) | Same path | [`event/redraw.goose`](../src/event/redraw.goose) |
| [`src/registry.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/registry.rs) | Same path | [`event/registry.goose`](../src/event/registry.goose) |
| [`src/runtime.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/runtime.rs) | Adapted | [`term/application.goose`](../src/term/application.goose), [`lsp/services.goose`](../src/lsp/services.goose) |
| [`src/status.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/status.rs) | Same path | [`event/status.goose`](../src/event/status.goose) |
| [`src/test.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-event/src/test.rs) | Test | [`test_services.goose`](../src/test_services.goose), [`tests/services/integration.py`](../tests/services/integration.py) |

## helix-loader

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`build.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-loader/build.rs) | Build | [`main.goose`](../src/main.goose), [`term/health.goose`](../src/term/health.goose) |
| [`src/config.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-loader/src/config.rs) | Adapted | [`core/syntax/config.goose`](../src/core/syntax/config.goose), [`core/syntax/languages.goose`](../src/core/syntax/languages.goose), [`term/configuration.goose`](../src/term/configuration.goose) |
| [`src/grammar.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-loader/src/grammar.rs) | Split | [`loader/grammar.goose`](../src/loader/grammar.goose), [`core/syntax/bridge.c`](../src/core/syntax/bridge.c), [`tests/grammars.py`](../tests/grammars.py) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-loader/src/lib.rs) | Adapted | [`term/configuration.goose`](../src/term/configuration.goose), [`loader/toml.goose`](../src/loader/toml.goose), [`stdx/path.goose`](../src/stdx/path.goose) |
| [`src/main.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-loader/src/main.rs) | Adapted | [`loader/grammar.goose`](../src/loader/grammar.goose), [`main.goose`](../src/main.goose) |
| [`src/workspace_trust.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-loader/src/workspace_trust.rs) | Same path | [`loader/workspace_trust.goose`](../src/loader/workspace_trust.goose) |

## helix-lsp-types

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/call_hierarchy.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/call_hierarchy.rs) | Generated | [`lsp_types/call_hierarchy.goose`](../src/lsp_types/call_hierarchy.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/code_action.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/code_action.rs) | Adapted | [`lsp_types/responses.goose`](../src/lsp_types/responses.goose), [`lsp/action.goose`](../src/lsp/action.goose), [`lsp/action_hint.goose`](../src/lsp/action_hint.goose) |
| [`src/code_lens.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/code_lens.rs) | Generated | [`lsp_types/code_lens.goose`](../src/lsp_types/code_lens.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/color.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/color.rs) | Same path | [`lsp_types/color.goose`](../src/lsp_types/color.goose) |
| [`src/completion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/completion.rs) | Same path | [`lsp_types/completion.goose`](../src/lsp_types/completion.goose) |
| [`src/document_diagnostic.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/document_diagnostic.rs) | Same path | [`lsp_types/document_diagnostic.goose`](../src/lsp_types/document_diagnostic.goose) |
| [`src/document_highlight.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/document_highlight.rs) | Adapted | [`lsp_types/responses.goose`](../src/lsp_types/responses.goose), [`lsp/commands.goose`](../src/lsp/commands.goose), [`lsp/decorations.goose`](../src/lsp/decorations.goose) |
| [`src/document_link.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/document_link.rs) | Adapted | [`lsp/links.goose`](../src/lsp/links.goose), [`lsp/link_cache.goose`](../src/lsp/link_cache.goose) |
| [`src/document_symbols.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/document_symbols.rs) | Same path | [`lsp_types/document_symbols.goose`](../src/lsp_types/document_symbols.goose) |
| [`src/error_codes.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/error_codes.rs) | Generated | [`lsp_types/error_codes.goose`](../src/lsp_types/error_codes.goose), [`tests/services/generate.py`](../tests/services/generate.py) |
| [`src/file_operations.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/file_operations.rs) | Adapted | [`lsp/file_operations.goose`](../src/lsp/file_operations.goose), [`lsp/file_requests.goose`](../src/lsp/file_requests.goose) |
| [`src/folding_range.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/folding_range.rs) | Generated | [`lsp_types/folding_range.goose`](../src/lsp_types/folding_range.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/formatting.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/formatting.rs) | Adapted | [`lsp/save.goose`](../src/lsp/save.goose), [`lsp/commands.goose`](../src/lsp/commands.goose) |
| [`src/hover.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/hover.rs) | Same path | [`lsp_types/hover.goose`](../src/lsp_types/hover.goose) |
| [`src/inlay_hint.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/inlay_hint.rs) | Same path | [`lsp_types/inlay_hint.goose`](../src/lsp_types/inlay_hint.goose) |
| [`src/inline_completion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/inline_completion.rs) | Generated | [`lsp_types/inline_completion.goose`](../src/lsp_types/inline_completion.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/inline_value.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/inline_value.rs) | Generated | [`lsp_types/inline_value.goose`](../src/lsp_types/inline_value.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/lib.rs) | Same path | [`lsp_types/lib.goose`](../src/lsp_types/lib.goose) |
| [`src/linked_editing.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/linked_editing.rs) | Generated | [`lsp_types/linked_editing.goose`](../src/lsp_types/linked_editing.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/lsif.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/lsif.rs) | Generated | [`lsp_types/lsif.goose`](../src/lsp_types/lsif.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/moniker.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/moniker.rs) | Generated | [`lsp_types/moniker.goose`](../src/lsp_types/moniker.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/notification.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/notification.rs) | Generated | [`lsp_types/notification.goose`](../src/lsp_types/notification.goose), [`tests/services/generate.py`](../tests/services/generate.py) |
| [`src/progress.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/progress.rs) | Same path | [`lsp_types/progress.goose`](../src/lsp_types/progress.goose) |
| [`src/references.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/references.rs) | Adapted | [`lsp/requests.goose`](../src/lsp/requests.goose), [`lsp/commands.goose`](../src/lsp/commands.goose) |
| [`src/rename.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/rename.rs) | Adapted | [`lsp_types/responses.goose`](../src/lsp_types/responses.goose), [`lsp/commands.goose`](../src/lsp/commands.goose), [`lsp/edits.goose`](../src/lsp/edits.goose) |
| [`src/request.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/request.rs) | Generated | [`lsp_types/request.goose`](../src/lsp_types/request.goose), [`tests/services/generate.py`](../tests/services/generate.py) |
| [`src/selection_range.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/selection_range.rs) | Generated | [`lsp_types/selection_range.goose`](../src/lsp_types/selection_range.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/semantic_tokens.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/semantic_tokens.rs) | Split | [`lsp_types/semantic_tokens.goose`](../src/lsp_types/semantic_tokens.goose), [`lsp_types/schema/semantic_tokens.goose`](../src/lsp_types/schema/semantic_tokens.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`tests/lsp_types.py`](../tests/lsp_types.py) |
| [`src/signature_help.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/signature_help.rs) | Same path | [`lsp_types/signature_help.goose`](../src/lsp_types/signature_help.goose) |
| [`src/trace.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/trace.rs) | Generated | [`lsp_types/trace.goose`](../src/lsp_types/trace.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/type_hierarchy.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/type_hierarchy.rs) | Generated | [`lsp_types/type_hierarchy.goose`](../src/lsp_types/type_hierarchy.goose), [`lsp_types/codec.goose`](../src/lsp_types/codec.goose), [`scripts/port_protocol.py`](../scripts/port_protocol.py) |
| [`src/window.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/window.rs) | Split | [`lsp_types/window.goose`](../src/lsp_types/window.goose), [`lsp/requests.goose`](../src/lsp/requests.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose), [`tests/lsp_client_requests.py`](../tests/lsp_client_requests.py) |
| [`src/workspace_diagnostic.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/workspace_diagnostic.rs) | Adapted | [`lsp/pull.goose`](../src/lsp/pull.goose), [`lsp/reports.goose`](../src/lsp/reports.goose) |
| [`src/workspace_folders.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/workspace_folders.rs) | Adapted | [`lsp/client.goose`](../src/lsp/client.goose), [`lsp/connections.goose`](../src/lsp/connections.goose) |
| [`src/workspace_symbols.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp-types/src/workspace_symbols.rs) | Adapted | [`lsp_types/responses.goose`](../src/lsp_types/responses.goose), [`lsp/symbols.goose`](../src/lsp/symbols.goose) |

## helix-lsp

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/client.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp/src/client.rs) | Split | [`lsp/client.goose`](../src/lsp/client.goose), [`lsp/connections.goose`](../src/lsp/connections.goose), [`lsp/requests.goose`](../src/lsp/requests.goose), [`lsp/buffer.goose`](../src/lsp/buffer.goose), [`tests/services/transactions.py`](../tests/services/transactions.py) |
| [`src/file_event.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp/src/file_event.rs) | Same path | [`lsp/file_event.goose`](../src/lsp/file_event.goose) |
| [`src/file_operations.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp/src/file_operations.rs) | Same path | [`lsp/file_operations.goose`](../src/lsp/file_operations.goose) |
| [`src/jsonrpc.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp/src/jsonrpc.rs) | Same path | [`lsp/jsonrpc.goose`](../src/lsp/jsonrpc.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp/src/lib.rs) | Same path | [`lsp/lib.goose`](../src/lsp/lib.goose) |
| [`src/transport.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp/src/transport.rs) | Same path | [`lsp/transport.goose`](../src/lsp/transport.goose) |
| [`src/transport/tests.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-lsp/src/transport/tests.rs) | Test | [`test_services.goose`](../src/test_services.goose), [`tests/services/transport.py`](../tests/services/transport.py), [`tests/services/integration.py`](../tests/services/integration.py) |

## helix-parsec

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-parsec/src/lib.rs) | Adapted | [`core/snippets/parser.goose`](../src/core/snippets/parser.goose) |

## helix-stdx

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/cache.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/cache.rs) | Adapted | [`core/syntax/textobject_cache.goose`](../src/core/syntax/textobject_cache.goose), [`term/ui/editor/render_cache.goose`](../src/term/ui/editor/render_cache.goose), [`term/ui/picker/row_cache.goose`](../src/term/ui/picker/row_cache.goose) |
| [`src/cpu.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/cpu.rs) | Adapted | [`stdx/cpu.goose`](../src/stdx/cpu.goose), [`platform/linux.goose`](../src/platform/linux.goose) |
| [`src/env.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/env.rs) | Same path | [`stdx/env.goose`](../src/stdx/env.goose) |
| [`src/faccess.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/faccess.rs) | Adapted | [`stdx/fs.goose`](../src/stdx/fs.goose), [`stdx/path.goose`](../src/stdx/path.goose), [`platform/linux.goose`](../src/platform/linux.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/lib.rs) | Omitted | Rust crate exports |
| [`src/path.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/path.rs) | Same path | [`stdx/path.goose`](../src/stdx/path.goose) |
| [`src/protocol.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/protocol.rs) | Adapted | [`lsp/protocol.goose`](../src/lsp/protocol.goose), [`lsp/transport.goose`](../src/lsp/transport.goose), [`dap/transport.goose`](../src/dap/transport.goose) |
| [`src/range.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/range.rs) | Adapted | [`core/selection.goose`](../src/core/selection.goose), [`core/transaction.goose`](../src/core/transaction.goose) |
| [`src/rope.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/rope.rs) | Adapted | [`core/chars.goose`](../src/core/chars.goose), [`core/graphemes.goose`](../src/core/graphemes.goose), [`core/line_index.goose`](../src/core/line_index.goose) |
| [`src/uri.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/src/uri.rs) | Same path | [`stdx/uri.goose`](../src/stdx/uri.goose) |
| [`tests/path.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-stdx/tests/path.rs) | Test | [`test_paths.goose`](../src/test_paths.goose), [`tests/paths.py`](../tests/paths.py) |

## helix-term

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`build.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/build.rs) | Build | [`loader/grammar.goose`](../src/loader/grammar.goose), [`Makefile`](../Makefile) |
| [`src/application.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/application.rs) | Split | [`term/application.goose`](../src/term/application.goose), [`term/terminal.goose`](../src/term/terminal.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose), [`term/render.goose`](../src/term/render.goose), [`term/startup.goose`](../src/term/startup.goose) |
| [`src/application/cursor_smear_tests.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/application/cursor_smear_tests.rs) | Test | [`test_tui_cursor.goose`](../src/test_tui_cursor.goose), [`tests/tui_cursor.py`](../tests/tui_cursor.py) |
| [`src/application/diagnostic_batch.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/application/diagnostic_batch.rs) | Split | [`term/application/diagnostic_batch.goose`](../src/term/application/diagnostic_batch.goose), [`lsp/handlers.goose`](../src/lsp/handlers.goose), [`lsp/bulk_diagnostics.goose`](../src/lsp/bulk_diagnostics.goose), [`lsp/persistent.goose`](../src/lsp/persistent.goose), [`lsp/diagnostic_rows.goose`](../src/lsp/diagnostic_rows.goose) |
| [`src/application/event_batch.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/application/event_batch.rs) | Adapted | [`term/application/event_batch.goose`](../src/term/application/event_batch.goose), [`term/terminal.goose`](../src/term/terminal.goose) |
| [`src/args.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/args.rs) | Split | [`term/args.goose`](../src/term/args.goose), [`term/startup.goose`](../src/term/startup.goose), [`tests/startup.py`](../tests/startup.py) |
| [`src/commands.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/commands.rs) | Split | [`term/commands.goose`](../src/term/commands.goose), [`term/commands/static.goose`](../src/term/commands/static.goose), [`term/commands/edit.goose`](../src/term/commands/edit.goose), [`term/commands/movement.goose`](../src/term/commands/movement.goose) |
| [`src/commands/dap.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/commands/dap.rs) | Adapted | [`dap/handlers.goose`](../src/dap/handlers.goose), [`dap/client.goose`](../src/dap/client.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose) |
| [`src/commands/lsp.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/commands/lsp.rs) | Adapted | [`lsp/commands.goose`](../src/lsp/commands.goose), [`lsp/requests.goose`](../src/lsp/requests.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose) |
| [`src/commands/syntax.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/commands/syntax.rs) | Same path | [`term/commands/syntax.goose`](../src/term/commands/syntax.goose) |
| [`src/commands/typed.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/commands/typed.rs) | Split | [`term/commands/typed.goose`](../src/term/commands/typed.goose), [`term/commands/registry.goose`](../src/term/commands/registry.goose), [`term/commands/typed_files.goose`](../src/term/commands/typed_files.goose), [`term/commands/options.goose`](../src/term/commands/options.goose) |
| [`src/compositor.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/compositor.rs) | Adapted | [`term/render.goose`](../src/term/render.goose), [`term/application.goose`](../src/term/application.goose), [`term/ui/overlay.goose`](../src/term/ui/overlay.goose) |
| [`src/config.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/config.rs) | Split | [`term/config.goose`](../src/term/config.goose), [`term/settings.goose`](../src/term/settings.goose), [`term/configuration.goose`](../src/term/configuration.goose), [`term/config/validation.goose`](../src/term/config/validation.goose) |
| [`src/events.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/events.rs) | Adapted | [`term/application.goose`](../src/term/application.goose), [`event/registry.goose`](../src/event/registry.goose) |
| [`src/handlers.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers.rs) | Adapted | [`term/application/handlers.goose`](../src/term/application/handlers.goose), [`term/terminal.goose`](../src/term/terminal.goose) |
| [`src/handlers/auto_save.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/auto_save.rs) | Same path | [`term/handlers/auto_save.goose`](../src/term/handlers/auto_save.goose) |
| [`src/handlers/code_action_hint.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/code_action_hint.rs) | Adapted | [`lsp/action_hint.goose`](../src/lsp/action_hint.goose), [`term/render.goose`](../src/term/render.goose) |
| [`src/handlers/completion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/completion.rs) | Adapted | [`lsp/completion.goose`](../src/lsp/completion.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose) |
| [`src/handlers/completion/item.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/completion/item.rs) | Adapted | [`core/completion.goose`](../src/core/completion.goose), [`lsp/completion.goose`](../src/lsp/completion.goose) |
| [`src/handlers/completion/path.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/completion/path.rs) | Adapted | [`lsp/path.goose`](../src/lsp/path.goose), [`core/completion.goose`](../src/core/completion.goose), [`stdx/path_pattern.goose`](../src/stdx/path_pattern.goose) |
| [`src/handlers/completion/request.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/completion/request.rs) | Adapted | [`lsp/requests.goose`](../src/lsp/requests.goose), [`lsp/completion.goose`](../src/lsp/completion.goose) |
| [`src/handlers/completion/resolve.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/completion/resolve.rs) | Adapted | [`lsp/completion.goose`](../src/lsp/completion.goose) |
| [`src/handlers/completion/word.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/completion/word.rs) | Adapted | [`lsp/word_index.goose`](../src/lsp/word_index.goose), [`core/completion.goose`](../src/core/completion.goose) |
| [`src/handlers/diagnostics.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/diagnostics.rs) | Adapted | [`lsp/diagnostics.goose`](../src/lsp/diagnostics.goose), [`lsp/pull.goose`](../src/lsp/pull.goose) |
| [`src/handlers/document_colors.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/document_colors.rs) | Adapted | [`lsp/commands.goose`](../src/lsp/commands.goose), [`lsp/decorations.goose`](../src/lsp/decorations.goose), [`term/ui/color.goose`](../src/term/ui/color.goose) |
| [`src/handlers/document_highlight.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/document_highlight.rs) | Adapted | [`lsp/commands.goose`](../src/lsp/commands.goose), [`lsp/decorations.goose`](../src/lsp/decorations.goose) |
| [`src/handlers/document_links.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/document_links.rs) | Adapted | [`lsp/link_cache.goose`](../src/lsp/link_cache.goose), [`lsp/links.goose`](../src/lsp/links.goose), [`term/commands/goto_file.goose`](../src/term/commands/goto_file.goose) |
| [`src/handlers/prompt.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/prompt.rs) | Adapted | [`term/prompt.goose`](../src/term/prompt.goose), [`term/commands/complete.goose`](../src/term/commands/complete.goose) |
| [`src/handlers/signature_help.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/signature_help.rs) | Adapted | [`lsp/completion.goose`](../src/lsp/completion.goose), [`term/ui/lsp/signature_help.goose`](../src/term/ui/lsp/signature_help.goose) |
| [`src/handlers/snippet.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/snippet.rs) | Adapted | [`core/snippets/active.goose`](../src/core/snippets/active.goose), [`lsp/completion.goose`](../src/lsp/completion.goose) |
| [`src/handlers/workspace_trust.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/handlers/workspace_trust.rs) | Adapted | [`term/configuration.goose`](../src/term/configuration.goose), [`loader/workspace_trust.goose`](../src/loader/workspace_trust.goose) |
| [`src/health.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/health.rs) | Same path | [`term/health.goose`](../src/term/health.goose) |
| [`src/job.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/job.rs) | Adapted | [`term/handlers/shell.goose`](../src/term/handlers/shell.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose), [`platform/process.goose`](../src/platform/process.goose) |
| [`src/keymap.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/keymap.rs) | Split | [`term/keymap.goose`](../src/term/keymap.goose), [`term/keymap/codes.goose`](../src/term/keymap/codes.goose), [`term/input.goose`](../src/term/input.goose), [`tests/keymaps.py`](../tests/keymaps.py) |
| [`src/keymap/default.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/keymap/default.rs) | Generated | [`term/keymap/default.goose`](../src/term/keymap/default.goose), [`scripts/port_tables.py`](../scripts/port_tables.py) |
| [`src/keymap/macros.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/keymap/macros.rs) | Adapted | [`scripts/port_tables.py`](../scripts/port_tables.py), [`term/keymap/default.goose`](../src/term/keymap/default.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/lib.rs) | Adapted | [`term/ui/preview.goose`](../src/term/ui/preview.goose), [`term/handlers/shell.goose`](../src/term/handlers/shell.goose), [`term/commands/goto_file.goose`](../src/term/commands/goto_file.goose) |
| [`src/logging.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/logging.rs) | Same path | [`term/logging.goose`](../src/term/logging.goose) |
| [`src/main.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/main.rs) | Adapted | [`main.goose`](../src/main.goose), [`term/startup.goose`](../src/term/startup.goose) |
| [`src/review.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/review.rs) | Split | [`term/review.goose`](../src/term/review.goose), [`term/review/arguments.goose`](../src/term/review/arguments.goose), [`term/review/commands.goose`](../src/term/review/commands.goose), [`term/review/schema.goose`](../src/term/review/schema.goose) |
| [`src/review/anchor.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/review/anchor.rs) | Same path | [`term/review/anchor.goose`](../src/term/review/anchor.goose) |
| [`src/review/store.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/review/store.rs) | Same path | [`term/review/store.goose`](../src/term/review/store.goose) |
| [`src/review/tests.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/review/tests.rs) | Test | [`test_review.goose`](../src/test_review.goose), [`tests/services/review.py`](../tests/services/review.py) |
| [`src/ui/color.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/color.rs) | Same path | [`term/ui/color.goose`](../src/term/ui/color.goose) |
| [`src/ui/completion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/completion.rs) | Same path | [`term/ui/completion.goose`](../src/term/ui/completion.goose) |
| [`src/ui/cursor_graphics.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/cursor_graphics.rs) | Same path | [`term/ui/cursor_graphics.goose`](../src/term/ui/cursor_graphics.goose) |
| [`src/ui/document.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/document.rs) | Same path | [`term/ui/document.goose`](../src/term/ui/document.goose) |
| [`src/ui/editor.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/editor.rs) | Split | [`term/ui/editor.goose`](../src/term/ui/editor.goose), [`term/input.goose`](../src/term/input.goose), [`term/commands/repeat.goose`](../src/term/commands/repeat.goose), [`term/render.goose`](../src/term/render.goose), [`tests/repeat.py`](../tests/repeat.py) |
| [`src/ui/editor/render_cache.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/editor/render_cache.rs) | Same path | [`term/ui/editor/render_cache.goose`](../src/term/ui/editor/render_cache.goose) |
| [`src/ui/editor/render_cache/tests.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/editor/render_cache/tests.rs) | Test | [`test_tui.goose`](../src/test_tui.goose), [`test_tui_bench.goose`](../src/test_tui_bench.goose) |
| [`src/ui/info.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/info.rs) | Same path | [`term/ui/info.goose`](../src/term/ui/info.goose) |
| [`src/ui/lsp.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/lsp.rs) | Adapted | [`term/ui/lsp/hover.goose`](../src/term/ui/lsp/hover.goose), [`term/ui/lsp/signature_help.goose`](../src/term/ui/lsp/signature_help.goose) |
| [`src/ui/lsp/hover.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/lsp/hover.rs) | Same path | [`term/ui/lsp/hover.goose`](../src/term/ui/lsp/hover.goose) |
| [`src/ui/lsp/signature_help.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/lsp/signature_help.rs) | Same path | [`term/ui/lsp/signature_help.goose`](../src/term/ui/lsp/signature_help.goose) |
| [`src/ui/markdown.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/markdown.rs) | Same path | [`term/ui/markdown.goose`](../src/term/ui/markdown.goose) |
| [`src/ui/menu.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/menu.rs) | Same path | [`term/ui/menu.goose`](../src/term/ui/menu.goose) |
| [`src/ui/mod.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/mod.rs) | Adapted | [`term/picker.goose`](../src/term/picker.goose), [`term/render.goose`](../src/term/render.goose), [`loader/walk.goose`](../src/loader/walk.goose) |
| [`src/ui/overlay.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/overlay.rs) | Same path | [`term/ui/overlay.goose`](../src/term/ui/overlay.goose) |
| [`src/ui/picker.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/picker.rs) | Split | [`term/ui/picker.goose`](../src/term/ui/picker.goose), [`term/picker.goose`](../src/term/picker.goose), [`term/ui/picker_match.goose`](../src/term/ui/picker_match.goose), [`term/ui/preview.goose`](../src/term/ui/preview.goose) |
| [`src/ui/picker/handlers.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/picker/handlers.rs) | Adapted | [`term/picker.goose`](../src/term/picker.goose), [`term/commands/global_search.goose`](../src/term/commands/global_search.goose) |
| [`src/ui/picker/query.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/picker/query.rs) | Adapted | [`term/ui/picker_query.goose`](../src/term/ui/picker_query.goose) |
| [`src/ui/picker/row_cache.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/picker/row_cache.rs) | Same path | [`term/ui/picker/row_cache.goose`](../src/term/ui/picker/row_cache.goose) |
| [`src/ui/popup.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/popup.rs) | Same path | [`term/ui/popup.goose`](../src/term/ui/popup.goose) |
| [`src/ui/prompt.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/prompt.rs) | Split | [`term/ui/prompt.goose`](../src/term/ui/prompt.goose), [`term/prompt.goose`](../src/term/prompt.goose), [`term/ui/line.goose`](../src/term/ui/line.goose) |
| [`src/ui/select.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/select.rs) | Same path | [`term/ui/select.goose`](../src/term/ui/select.goose) |
| [`src/ui/spinner.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/spinner.rs) | Same path | [`term/ui/spinner.goose`](../src/term/ui/spinner.goose) |
| [`src/ui/statusline.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/statusline.rs) | Same path | [`term/ui/statusline.goose`](../src/term/ui/statusline.goose) |
| [`src/ui/text.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/text.rs) | Same path | [`term/ui/text.goose`](../src/term/ui/text.goose) |
| [`src/ui/text_decorations.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/text_decorations.rs) | Same path | [`term/ui/text_decorations.goose`](../src/term/ui/text_decorations.goose) |
| [`src/ui/text_decorations/diagnostics.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/src/ui/text_decorations/diagnostics.rs) | Same path | [`term/ui/text_decorations/diagnostics.goose`](../src/term/ui/text_decorations/diagnostics.goose) |
| [`tests/integration.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/integration.rs) | Extracted | [`tests/helix/integration.jsonl`](../tests/helix/integration.jsonl) |
| [`tests/test/auto_pairs.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/auto_pairs.rs) | Extracted | [`tests/helix/auto_pairs.jsonl`](../tests/helix/auto_pairs.jsonl) |
| [`tests/test/command_line.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/command_line.rs) | Extracted | [`tests/helix/command_line.jsonl`](../tests/helix/command_line.jsonl) |
| [`tests/test/commands.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands.rs) | Extracted | [`tests/helix/commands.jsonl`](../tests/helix/commands.jsonl) |
| [`tests/test/commands/insert.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/insert.rs) | Extracted | [`tests/helix/commands/insert.jsonl`](../tests/helix/commands/insert.jsonl) |
| [`tests/test/commands/movement.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/movement.rs) | Extracted | [`tests/helix/commands/movement.jsonl`](../tests/helix/commands/movement.jsonl) |
| [`tests/test/commands/queued_save_paths.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/queued_save_paths.rs) | Test | [`test_writer.goose`](../src/test_writer.goose), [`tests/writes.py`](../tests/writes.py), [`tests/terminal.py`](../tests/terminal.py) |
| [`tests/test/commands/reverse_search.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/reverse_search.rs) | Test | [`tests/core_prompt.py`](../tests/core_prompt.py) |
| [`tests/test/commands/reverse_selection_contents.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/reverse_selection_contents.rs) | Extracted | [`tests/helix/commands/reverse_selection_contents.jsonl`](../tests/helix/commands/reverse_selection_contents.jsonl) |
| [`tests/test/commands/rotate_selection_contents.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/rotate_selection_contents.rs) | Extracted | [`tests/helix/commands/rotate_selection_contents.jsonl`](../tests/helix/commands/rotate_selection_contents.jsonl) |
| [`tests/test/commands/workspace_edit.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/workspace_edit.rs) | Test | [`tests/services/editor.py`](../tests/services/editor.py), [`tests/services/resource_sequences.py`](../tests/services/resource_sequences.py), [`test_services.goose`](../src/test_services.goose) |
| [`tests/test/commands/write.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/commands/write.rs) | Test | [`tests/cli.py`](../tests/cli.py), [`tests/services/editor.py`](../tests/services/editor.py) |
| [`tests/test/config_refresh.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/config_refresh.rs) | Test | [`tests/cli.py`](../tests/cli.py), [`tests/terminal.py`](../tests/terminal.py) |
| [`tests/test/dap_background.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/dap_background.rs) | Test | [`tests/services/background.py`](../tests/services/background.py), [`tests/services/integration.py`](../tests/services/integration.py) |
| [`tests/test/helpers.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/helpers.rs) | Test | [`test_cases.goose`](../src/test_cases.goose), [`scripts/port_cases.py`](../scripts/port_cases.py) |
| [`tests/test/highlight_cache.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/highlight_cache.rs) | Test | [`test_tree_sitter.goose`](../src/test_tree_sitter.goose), [`test_tui.goose`](../src/test_tui.goose) |
| [`tests/test/movement.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/movement.rs) | Extracted | [`tests/helix/movement.jsonl`](../tests/helix/movement.jsonl) |
| [`tests/test/splits.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/splits.rs) | Extracted | [`tests/helix/splits.jsonl`](../tests/helix/splits.jsonl) |
| [`tests/test/textobject_cache.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-term/tests/test/textobject_cache.rs) | Test | [`test_tree_sitter.goose`](../src/test_tree_sitter.goose), [`tests/core_syntax.py`](../tests/core_syntax.py) |

## helix-tui

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/backend/crossterm.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/backend/crossterm.rs) | Omitted | The Linux build uses the Termina backend |
| [`src/backend/kitty.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/backend/kitty.rs) | Same path | [`tui/backend/kitty.goose`](../src/tui/backend/kitty.goose) |
| [`src/backend/mod.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/backend/mod.rs) | Adapted | [`tui/backend/termina.goose`](../src/tui/backend/termina.goose), [`tui/backend/protocol.goose`](../src/tui/backend/protocol.goose) |
| [`src/backend/termina.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/backend/termina.rs) | Same path | [`tui/backend/termina.goose`](../src/tui/backend/termina.goose) |
| [`src/backend/test.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/backend/test.rs) | Test | [`test_tui.goose`](../src/test_tui.goose), [`tests/terminal.py`](../tests/terminal.py) |
| [`src/buffer.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/buffer.rs) | Same path | [`tui/buffer.goose`](../src/tui/buffer.goose) |
| [`src/layout.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/layout.rs) | Same path | [`tui/layout.goose`](../src/tui/layout.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/lib.rs) | Omitted | Rust crate exports |
| [`src/symbols.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/symbols.rs) | Same path | [`tui/symbols.goose`](../src/tui/symbols.goose) |
| [`src/terminal.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/terminal.rs) | Same path | [`tui/terminal.goose`](../src/tui/terminal.goose) |
| [`src/text.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/text.rs) | Same path | [`tui/text.goose`](../src/tui/text.goose) |
| [`src/widgets/block.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/widgets/block.rs) | Adapted | [`tui/widgets/borders.goose`](../src/tui/widgets/borders.goose) |
| [`src/widgets/list.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/widgets/list.rs) | Same path | [`tui/widgets/list.goose`](../src/tui/widgets/list.goose) |
| [`src/widgets/mod.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/widgets/mod.rs) | Adapted | [`tui/widgets/borders.goose`](../src/tui/widgets/borders.goose), [`tui/widgets/list.goose`](../src/tui/widgets/list.goose), [`tui/widgets/table.goose`](../src/tui/widgets/table.goose) |
| [`src/widgets/paragraph.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/widgets/paragraph.rs) | Same path | [`tui/widgets/paragraph.goose`](../src/tui/widgets/paragraph.goose) |
| [`src/widgets/reflow.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/widgets/reflow.rs) | Same path | [`tui/widgets/reflow.goose`](../src/tui/widgets/reflow.goose) |
| [`src/widgets/table.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/src/widgets/table.rs) | Same path | [`tui/widgets/table.goose`](../src/tui/widgets/table.goose) |
| [`tests/terminal.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/tests/terminal.rs) | Test | [`test_tui.goose`](../src/test_tui.goose), [`tests/tui_protocol.py`](../tests/tui_protocol.py) |
| [`tests/text.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/tests/text.rs) | Test | [`test_tui.goose`](../src/test_tui.goose) |
| [`tests/widgets_block.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/tests/widgets_block.rs) | Test | [`test_tui.goose`](../src/test_tui.goose) |
| [`tests/widgets_list.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/tests/widgets_list.rs) | Test | [`test_tui.goose`](../src/test_tui.goose) |
| [`tests/widgets_paragraph.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/tests/widgets_paragraph.rs) | Test | [`test_tui.goose`](../src/test_tui.goose) |
| [`tests/widgets_table.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-tui/tests/widgets_table.rs) | Test | [`test_tui.goose`](../src/test_tui.goose) |

## helix-vcs

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/diff.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/diff.rs) | Same path | [`vcs/diff.goose`](../src/vcs/diff.goose) |
| [`src/diff/line_cache.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/diff/line_cache.rs) | Same path | [`vcs/diff/line_cache.goose`](../src/vcs/diff/line_cache.goose) |
| [`src/diff/worker.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/diff/worker.rs) | Same path | [`vcs/diff/worker.goose`](../src/vcs/diff/worker.goose) |
| [`src/diff/worker/test.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/diff/worker/test.rs) | Test | [`tests/services/hunks.py`](../tests/services/hunks.py), [`test_services.goose`](../src/test_services.goose) |
| [`src/git.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/git.rs) | Split | [`vcs/git.goose`](../src/vcs/git.goose), [`vcs/attributes.goose`](../src/vcs/attributes.goose), [`vcs/jobs.goose`](../src/vcs/jobs.goose) |
| [`src/git/test.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/git/test.rs) | Test | [`tests/services/editor.py`](../tests/services/editor.py), [`test_services.goose`](../src/test_services.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/lib.rs) | Same path | [`vcs/lib.goose`](../src/vcs/lib.goose) |
| [`src/status.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-vcs/src/status.rs) | Same path | [`vcs/status.goose`](../src/vcs/status.goose) |

## helix-view

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`benches/word_index.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/benches/word_index.rs) | Test | [`test_words.goose`](../src/test_words.goose), [`tests/services/words.py`](../tests/services/words.py) |
| [`src/action.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/action.rs) | Adapted | [`lsp/action.goose`](../src/lsp/action.goose) |
| [`src/annotations.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/annotations.rs) | Adapted | [`term/ui/formatter.goose`](../src/term/ui/formatter.goose), [`term/ui/inline.goose`](../src/term/ui/inline.goose) |
| [`src/annotations/diagnostics.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/annotations/diagnostics.rs) | Adapted | [`term/ui/text_decorations/diagnostics.goose`](../src/term/ui/text_decorations/diagnostics.goose) |
| [`src/clipboard.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/clipboard.rs) | Same path | [`view/clipboard.goose`](../src/view/clipboard.goose) |
| [`src/document.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/document.rs) | Split | [`view/document.goose`](../src/view/document.goose), [`view/files.goose`](../src/view/files.goose), [`view/encoding.goose`](../src/view/encoding.goose), [`view/detect_encoding.goose`](../src/view/detect_encoding.goose), [`view/formatter.goose`](../src/view/formatter.goose) |
| [`src/editor.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/editor.rs) | Split | [`view/editor.goose`](../src/view/editor.goose), [`view/sync.goose`](../src/view/sync.goose), [`view/jump.goose`](../src/view/jump.goose), [`view/writes.goose`](../src/view/writes.goose), [`stdx/write_job.goose`](../src/stdx/write_job.goose) |
| [`src/events.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/events.rs) | Adapted | [`view/sync.goose`](../src/view/sync.goose), [`term/application.goose`](../src/term/application.goose) |
| [`src/expansion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/expansion.rs) | Same path | [`view/expansion.goose`](../src/view/expansion.goose) |
| [`src/graphics.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/graphics.rs) | Same path | [`view/graphics.goose`](../src/view/graphics.goose) |
| [`src/gutter.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/gutter.rs) | Same path | [`view/gutter.goose`](../src/view/gutter.goose) |
| [`src/handlers.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/handlers.rs) | Adapted | [`view/sync.goose`](../src/view/sync.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose) |
| [`src/handlers/completion.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/handlers/completion.rs) | Adapted | [`lsp/completion.goose`](../src/lsp/completion.goose), [`term/application/handlers.goose`](../src/term/application/handlers.goose) |
| [`src/handlers/dap.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/handlers/dap.rs) | Adapted | [`dap/handlers.goose`](../src/dap/handlers.goose) |
| [`src/handlers/diagnostics.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/handlers/diagnostics.rs) | Adapted | [`lsp/diagnostics.goose`](../src/lsp/diagnostics.goose), [`lsp/reports.goose`](../src/lsp/reports.goose) |
| [`src/handlers/lsp.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/handlers/lsp.rs) | Adapted | [`lsp/handlers.goose`](../src/lsp/handlers.goose), [`lsp/edits.goose`](../src/lsp/edits.goose), [`view/workspace_edit.goose`](../src/view/workspace_edit.goose), [`view/sync.goose`](../src/view/sync.goose) |
| [`src/handlers/word_index.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/handlers/word_index.rs) | Adapted | [`lsp/word_index.goose`](../src/lsp/word_index.goose), [`lsp/word_changes.goose`](../src/lsp/word_changes.goose), [`lsp/word_pending.goose`](../src/lsp/word_pending.goose), [`lsp/word_worker.goose`](../src/lsp/word_worker.goose) |
| [`src/info.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/info.rs) | Adapted | [`term/ui/info.goose`](../src/term/ui/info.goose) |
| [`src/input.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/input.rs) | Same path | [`view/input.goose`](../src/view/input.goose) |
| [`src/keyboard.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/keyboard.rs) | Adapted | [`view/input.goose`](../src/view/input.goose), [`term/keymap.goose`](../src/term/keymap.goose), [`term/keymap/codes.goose`](../src/term/keymap/codes.goose) |
| [`src/lib.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/lib.rs) | Adapted | [`view/editor.goose`](../src/view/editor.goose), [`view/tree.goose`](../src/view/tree.goose), [`term/ui/formatter.goose`](../src/term/ui/formatter.goose), [`term/commands/movement.goose`](../src/term/commands/movement.goose) |
| [`src/macros.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/macros.rs) | Omitted | Rust borrow and lookup macros |
| [`src/register.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/register.rs) | Same path | [`view/register.goose`](../src/view/register.goose) |
| [`src/theme.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/theme.rs) | Same path | [`view/theme.goose`](../src/view/theme.goose) |
| [`src/tree.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/tree.rs) | Same path | [`view/tree.goose`](../src/view/tree.goose) |
| [`src/view.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/view.rs) | Adapted | [`view/editor.goose`](../src/view/editor.goose), [`view/jump.goose`](../src/view/jump.goose), [`view/tree.goose`](../src/view/tree.goose), [`view/wrap.goose`](../src/view/wrap.goose), [`term/ui/formatter.goose`](../src/term/ui/formatter.goose) |
| [`src/view/checkpoint_tests.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/helix-view/src/view/checkpoint_tests.rs) | Test | [`test_history.goose`](../src/test_history.goose), [`test_editor.goose`](../src/test_editor.goose), [`tests/windows.py`](../tests/windows.py) |

## tests

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`indent/rust.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/tests/indent/rust.rs) | Sample | Rust source used as test input |
| [`query/highlights/rust/calls.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/tests/query/highlights/rust/calls.rs) | Sample | Rust source used as test input |
| [`query/highlights/rust/chains.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/tests/query/highlights/rust/chains.rs) | Sample | Rust source used as test input |
| [`query/highlights/rust/constructs.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/tests/query/highlights/rust/constructs.rs) | Sample | Rust source used as test input |
| [`query/highlights/rust/edge.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/tests/query/highlights/rust/edge.rs) | Sample | Rust source used as test input |
| [`query/highlights/rust/match_patterns.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/tests/query/highlights/rust/match_patterns.rs) | Sample | Rust source used as test input |
| [`query/highlights/rust/parameters.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/tests/query/highlights/rust/parameters.rs) | Sample | Rust source used as test input |

## xtask

| Source | Route | Destination or reason |
| --- | --- | --- |
| [`src/docgen.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/xtask/src/docgen.rs) | Same path | [`xtask/docgen.goose`](../src/xtask/docgen.goose) |
| [`src/helpers.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/xtask/src/helpers.rs) | Same path | [`xtask/helpers.goose`](../src/xtask/helpers.goose) |
| [`src/main.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/xtask/src/main.rs) | Adapted | [`xtask.goose`](../src/xtask.goose), [`xtask/queries.goose`](../src/xtask/queries.goose), [`xtask/themes.goose`](../src/xtask/themes.goose), [`xtask/indent.goose`](../src/xtask/indent.goose), [`xtask/highlight.goose`](../src/xtask/highlight.goose), [`Makefile`](../Makefile) |
| [`src/path.rs`](https://github.com/mewhhaha/helix/blob/a4148d280a6f63b36356db23088f70e09a43a406/xtask/src/path.rs) | Same path | [`xtask/path.goose`](../src/xtask/path.goose) |
