# Porting Helix to Goose

The reference is [mewhhaha/helix, commit a4148d28](https://github.com/mewhhaha/helix/tree/a4148d280a6f63b36356db23088f70e09a43a406). Declarative Rust data is converted with Python. Algorithms and stateful modules are ported by hand. The runtime has no dependency on a Rust Helix checkout or binary.

## Source layout

The [file-by-file index](module-map.md) tracks all 281 Rust files in the pinned revision. Run `python3 scripts/port_inventory.py ../helix --check` to verify its routes against Git and the local targets. Five files have no separate implementation. Two define Rust-only macros, two re-export modules and one implements the Crossterm backend, which Helix builds only for Windows. On Linux Helix and goose-helix both follow Termina's input and output conventions, so no terminal behavior is missing here. Both editors ask for and restore the same terminal modes under twelve values of `TERM` and related variables.

| Helix source | goose-helix | Porting approach |
| --- | --- | --- |
| `helix-core/src` | [src/core](../src/core) | Graphemes, selections, transactions, history, movements, text objects, search, syntax, indentation, snippets and diffs |
| `helix-view/src` | [src/view](../src/view) | Documents, editor state, per-pane jump lists, registers, input, themes and splits |
| `helix-term/src/main.rs`, `args.rs`, `application.rs` | [src/main.goose](../src/main.goose), [src/term](../src/term) | CLI, terminal lifecycle, command routing, application events and configuration |
| `helix-term/src/commands*`, `keymap*` | [src/term/commands](../src/term/commands), [keymap](../src/term/keymap) | Generated command registry and default bindings, with handwritten action handlers |
| `helix-term/src/review*` | [src/term/review](../src/term/review) | Review CLI, JSON sidecars, anchors, relocation, locking and migration |
| `helix-tui/src`, `helix-term/src/ui` | [src/tui](../src/tui), [src/term/ui](../src/term/ui) | Terminal cell buffer, widgets, layout, picker, status line and graphics |
| `helix-loader/src` | [src/loader](../src/loader) | Config parser, EditorConfig, traversal, ignore rules, trust and grammar builds |
| `helix-lsp*`, `helix-dap*` | [src/lsp](../src/lsp), [src/lsp_types](../src/lsp_types), [src/dap](../src/dap), [src/dap_types](../src/dap_types) | JSON-RPC, document synchronization, requests, responses, diagnostics and debugging |
| `helix-vcs`, `helix-event`, `helix-stdx` | [src/vcs](../src/vcs), [src/event](../src/event), [src/stdx](../src/stdx) | Git integration, timed work, paths and disk I/O |
| Platform libraries | [host](../host), [src/platform](../src/platform) | Goose host exports for terminal control, signal handling, child processes, file metadata and network sockets |
| `runtime`, `languages.toml`, built-in themes | [runtime](../runtime), [languages.toml](../languages.toml) | Retained data plus generated indexes compiled into the executable |

The module boundaries are adapted to Goose ownership and WebAssembly. A single editor session owns its open documents, register storage, panes and history. The active buffer stores UTF-8 bytes. Ranges use directed byte gaps and move by grapheme boundaries. A revisioned index accelerates line lookup. Transactions store old and new spans, and history preserves branches after an undo. Protocol-specific conversions take place at the LSP, DAP, and disk boundaries.

Names become values when they are read. [Keymaps, macros and the command line](../src/term/commands/command.goose) give a `Command` or a `Typed` with its direction, extension or target, and [the config and `:set`](../src/view/settings.goose) give a `Setting`. Small sets of names, such as the elements of the status line, are [tables of `Named` values](../src/stdx/named.goose). The code that runs them matches on the value.

The terminal and noninteractive modes share the key dispatcher. Headless execution runs commands synchronously and prints the final buffer. Interactive sessions additionally pump asynchronous server and terminal events. Use the terminal for interactive language-server, debugger and picker sessions.

## Protocol libraries

The Goose [LSP types](../src/lsp_types) include library APIs that the source editor does not bind to commands. For example, `semantic_tokens.goose` decodes the five-integer token representation and serializes full responses, partial results and edits. The editor does not request these tokens.

[The protocol converter](../scripts/port_protocol.py) extracts the field names, optional fields, nested arrays, flattened records and enum variants from the fork's Rust declarations. Import `lsp_types.codec` to use `protocol::transcode(protocol::Tag.CallHierarchyItem, node, out)` and the other generated definitions. The function validates a parsed JSON node, appends the serialized result to a byte buffer and returns a Boolean. Invalid input leaves the output unchanged. For LSIF indexes, use `protocol::Tag.Entry` on each JSON line. The codec retains string or numeric IDs, selects the edge or vertex variant and validates its nested payload. The source library's [MIT license](../src/lsp_types/LICENSE-MIT) applies to these conversions.

`make test` checks the conversions offline. For a live comparison, compile the source crate with its proposed inline completion types in a separate target directory.

```sh
python3 -B scripts/port_protocol.py ../helix --check
make build/test_lsp_types
cargo build --manifest-path ../helix/Cargo.toml --locked -p helix-lsp-types --features proposed --target-dir build/reference-lsp
python3 -B tests/lsp_types.py --reference-dir build/reference-lsp/debug/deps
```

The [DAP converter](../tests/services/generate.py) reads all 57 named records in `helix-dap-types/src/lib.rs`, including their 243 fields, serde renames and optional-field policies. It also maps 16 events and 21 request methods to their bodies, arguments and results. The [wire decoder](../src/dap_types/codec.goose) validates nested data and maps positional record fields to their declared names in the transport's JSON tree. Discard a message that fails decoding. The decoder may already have converted its inner records.

The [DAP comparisons](../tests/dap_types.py) cover 20,331 messages and the text of each decoding error, including the thread ID and connection type, nested sources, the two accepted module ID representations and integer range checks. To run them directly against the Rust library, use a checkout with the same revision as the generated tables.

```sh
make build/test_dap_types
cargo build --manifest-path ../helix/Cargo.toml --locked -p helix-dap-types
python3 -B tests/dap_types.py --reference-dir ../helix/target/debug/deps
```

## Reference tables

`make docgen` builds the [Goose maintenance tool](../src/xtask.goose) with the same goosew and wtime settings as the editor. It writes the three Markdown tables in [book/src/generated](../book/src/generated). It uses the actual command, keybinding, language and language server registries and discovers query coverage in `runtime/queries`. Run `make xtask ARGS="docgen --check"` for a read-only comparison. The initial port generated the same bytes as running `cargo run -p xtask -- docgen` at the pinned revision.

The tool also accepts `theme-check` followed by theme names and `query-check` followed by language IDs. Omit the names to check all bundled themes or all languages with installed grammars. The checks read the checkout's files, including inherited queries and uncommitted changes. For example, after `make test-grammars`, run

```sh
GOOSE_HELIX_RUNTIME="$PWD/build/ts_check/runtime" make xtask ARGS="query-check rust"
make xtask ARGS="theme-check default"
GOOSE_HELIX_RUNTIME="$PWD/build/ts_check/runtime" make xtask ARGS="indent-check rust python"
```

`indent-check` runs the fork's 76 fixtures from [tests/indent](../tests/indent). It compares exact leading whitespace and simulates Enter before each line ending. Typing too little indentation fails the check. Extra indentation without a leading outdent is reported for review. Each selected file needs its grammar and any embedded grammars used by that fixture. The grammar test targets select the corresponding subset.

`python3 -B tests/tree_sitter_core.py` runs edit scripts through the
[Tree-sitter port](../src/tree_sitter/parser.goose) and compares the stored
subtrees, cursor walks and node functions with recorded output of the C library
for four small grammars. With grammar sources it builds the
C library and compares both directly, for all grammars or those in
`--languages`. This needs a C compiler and the
[tree-house-bindings 0.3.2](https://crates.io/crates/tree-house-bindings/0.3.2)
crate, unpacked beside the grammar sources. After an edit it leaves out the shape of
repetitions in hidden nodes and the states in which tokens were read, where the port
reuses more than the C library:

```sh
python3 -B tests/tree_sitter_core.py --sources build/ts_all/runtime/grammars/sources
```

A few scanners have undefined results in C. `djot` reads uninitialized
variables. `cmake` reads memory that it has allocated but not written, which
the port fills with nonzero bytes, as a used C heap mostly is. `jsonnet` keeps its state in globals across documents. On some
broken input `earthfile` and `tera` loop forever, where the port gives up on the
parse.
`markdown` crashes there, and the port goes on. The script reports such inputs
and leaves them out. It does report a difference for `smali`: what the C library
returns as the next sibling of an empty node depends on the shape of the
repetition around it, which is not the same after an edit.

`tests/tree_sitter_query.py` does the same for compiled queries, matches,
captures and cursor limits, with good and broken queries. Every error has the
kind and offset of the C library. `tests/tree_sitter_worker.py` compares the
replies of [parser workers](../src/tree_sitter/worker.goose) with those of the
C helper that they replace. Both take `--sources` too.

`tests/tree_sitter_scanner.py` checks the compiler for external scanners.
`features.c` and `features.cc` in its [directory](../tests/tree_sitter_scanner)
exercise the supported language, and their output is compared with what a C or
C++ compiler has produced. `faults.c` breaks the rules of memory, and damaged
`.tsg` files must be refused or stay in their own memory. `--record` runs the
real compilers to write the expected output anew.

It also compares the [ports of scanners](../src/tree_sitter/scanners) with the
original sources, which run on the scanner machine. Both scan the same random
texts from random states and have to find the same tokens, read equally far and
leave the same state. A port only replaces a scanner with exactly the source
that it was made from. If `languages.toml` pins another revision of `html`,
`yaml`, `markdown` or `markdown_inline` whose scanner has changed, its grammar
still works but is slower. To update a port, translate the changes, copy the
new source to the fixtures and set its digest in
[ports.goose](../src/tree_sitter/scanners/ports.goose). Until the digest fits,
the test prints the new one.

These are the times for a parse from scratch in ms, the medians of five runs.
The same source ran in the C library, in this version and in the one before
the ports. The C library and the grammars were built with `-O2` and `-O3`. Each
run took the best of ten parses on a shared x86-64 machine with four cores.

| File | C | Before | Now | Now / C |
| --- | --- | --- | --- | --- |
| YAML, a 14 KB release workflow | 0.74 | 2.23 | 0.90 | 1.2 |
| YAML, a 23 KB lock file | 2.21 | 6.21 | 2.65 | 1.2 |
| Markdown blocks, 279 KB of the Helix changelog | 68 | 170 | 102 | 1.5 |
| Markdown text, 32 KB of the Helix book | 9.9 | 19.7 | 16.0 | 1.6 |
| HTML, 213 KB | 15.6 | 51.2 | 16.6 | 1.1 |
| HTML with 1,980 nested elements | 22.3 | 77.7 | 10.4 | 0.5 |
| HTML with 1,200 nested custom elements | 21.8 | 116 | 6.6 | 0.3 |
| Rust, 251 KB | 36.8 | 42.5 | 38.0 | 1.0 |
| Python, 126 KB | 20.9 | 36.5 | 32.6 | 1.6 |
| Haskell, 35 KB, whose scanner has no port | 3.2 | 9.5 | 9.2 | 2.9 |

The binary for these was linked with `wtime-aot --whole-program`, which inlines
across all functions. This makes parsers about 10 % faster, and linking takes 7
seconds instead of 1. It needs v0.18.65 or later. In v0.18.62 to v0.18.64 some
functions then return wrong results.

Some behavior of the C code is not ported because it is undefined there. An
alias that error recovery looks up past the last production does not exist
in the port. C reads whatever follows the table. C also fails an assertion if
a query disables a pattern that starts with `_`, and wraps the number of
consumed captures of a match at 4,096.

`python3 -B tests/query_inheritance.py` compares all 1,190 bundled query
files with the embedded copies and checks 911 custom queries. It preserves
line endings, inherited file order, repeated parents and whitespace at
directive boundaries. Add `--reference-dir ../helix/target/debug/deps` to
compare expanded bytes with `helix_core::syntax::read_query`. The Goose
reader skips cycles and limits a chain to 128 files and 4 MiB of input
and expanded output.

`highlight-check` reads the 107 original fixtures in [tests/query/highlights](../tests/query/highlights). A caret checks the winning highlight at that byte column in the preceding source line. A leading `!` negates an assertion. Missing grammars are reported and skipped. To inspect the exact spans or check a subset after `make test-grammars`, run

```sh
export GOOSE_HELIX_RUNTIME="$PWD/build/ts_check/runtime"
make xtask ARGS="highlight-check rust python"
make xtask ARGS="highlight-check --dump rust tests/query/highlights/rust/calls.rs"
```

The optional `make test-grammars-all` target uses a separate `build/ts_all/runtime` directory. It fetches and builds every grammar in the default selection. At the pinned revision this means 301 grammars. The checker compiles 1,119 inherited and direct queries, runs both original corpora and compares the 10,734 nonblank winning spans across all 183 files to the Rust results. An additional 434 examples compare 4,175 spans in Markdown, Nix, Typst, mise and Just. They cover fenced language labels and interpreter markers within the first two lines of an injected region. Another 36 Rust documentation blocks check 1,112 spans across line prefixes, Markdown fences, macros and comments inside the macros. Eleven more examples check 75,956 spans in Rust with up to 51 nested macros and HTML with up to 2,500 scripts. The dump follows the same highlight events as the inspection popup. It preserves their order when a combined injection resumes on another line. The eight skipped language configurations comprise six without a pinned grammar and the two excluded by `languages.toml`, Wren and Gemini. To compare each file directly with a local Rust build of the fork, run

```sh
python3 -B tests/grammar_corpus.py --reference ../helix/target/debug/xtask
```

An additional comparison samples real files from the Helix checkout and the grammar sources downloaded by `make test-grammars-all`. Run it from goose-helix with both tools built.

```sh
python3 -B tests/grammar_sources.py --reference ../helix/target/debug/xtask
```

The sources without the twelve grammars on codeberg.org and git.sr.ht give 766 files in 39 languages with 279,891 spans for the default seed. All dumps are identical but for six position-sensitive ones. In these a predicate result in the Rust build depends on where a token falls across Ropey chunks, while goose-helix evaluates the full token. The script calls a result position-sensitive only if adding blank lines to the beginning of the file leaves the Goose dump unchanged and makes the Rust dump match it. It prints those that are not known yet with their spans. Other differences fail the comparison. Use `--strict` to fail on every difference.

[tests/reference_spans.py](../tests/reference_spans.py) has the known cases in a reduced form with their exact spans: `#eq?` and `#any-of?` for eleven tokens in C, HTML, Nix, Python and Rust. It moves each token byte by byte across the boundary between two chunks, in separate files and with edits in one editor session. The spans have to stay the same at every position. With `--reference` it also confirms that Helix has these spans, except where the token is in both chunks. `make test-grammars` runs it for the grammars at hand.

## Regenerating data

From this checkout, with a matching read-only Helix source at `../helix`, run

```sh
python3 scripts/port_tables.py ../helix
python3 scripts/port_protocol.py ../helix
python3 scripts/core_cases.py ../helix
```

The first command reads the source registries and `languages.toml`. Copy modified theme and query assets into `runtime`. The next build picks them up. `scripts/core_unicode.py` and `scripts/core_regex.py` separately regenerate Unicode data and require upstream data or a local cache.

The [encoding converter](../scripts/port_encodings.py) reads the labels, single-byte tables and multibyte WHATWG indexes from the `encoding_rs` crate. It verifies the archive against the Helix lockfile before writing Goose tables. A default Cargo cache after building the fork supplies the input.

```sh
python3 scripts/port_encodings.py ../helix ~/.cargo/registry/cache/index.crates.io-*/encoding_rs-0.8.35.crate
python3 scripts/port_chardetng.py ../helix ~/.cargo/registry/cache/index.crates.io-*/chardetng-1.0.0.crate
```

The generated `src/view/whatwg.bin` contains flat decoder indexes and sorted encoder records. Its offsets and the GB18030 range tables are in `src/view/codec_indexes.goose`. The compiler embeds both into the executable along with the character frequency tables in `src/view/chardetng.bin`. No system transcoder is required. `make test` checks 3,061,174 strict conversions across 36 legacy codecs, 891,514 reads in replacement mode across 39 codecs and 2,435,036 save operations across the 36 legacy codecs. The [detector tests](core.md) also check 78,099 samples against the fork’s chardetng version. To compare each record directly with the library linked into Helix, run `python3 -B tests/codecs.py --reference-dir ../helix/target/debug/deps` after building `build/test_codecs`. Separate checks cover UTF-8, UTF-16, byte order marks and 816 `:encoding` and `:character-info` sessions.

The save encoder uses decimal character references when the selected encoding has no mapping for a scalar. The tests compare exact output bytes, including state changes before an ISO-2022-JP reference and at the end of a file without a newline. Strict conversions for `:character-info` still report an unmappable character. During `:reload` and `:reload-all` a byte order mark can determine how the bytes are read. The document retains its selected encoding and original byte order mark setting for subsequent writes.

The path suite exercises the same Linux regular expressions, environment variable defaults and URI conversions as the fork. Run `make build/test_paths` and `python3 -B tests/paths.py --reference-dir ../helix/target/debug/deps` to compare 24,896 cases directly with `helix-stdx`. File paths containing a NUL are rejected at the host boundary.

To re-extract the original integration cases, install a Rust toolchain compatible with the source fork and run

```sh
python3 scripts/port_cases.py ../helix
make build/test_cases
python3 -B tests/helix.py
```

The exporter works in a temporary copy. It replaces the final assertion helpers with a writer so Rust evaluates the original test strings, configured pairs and selection annotations. The generated JSON Lines files keep inputs apart from expected results. The Goose test executable receives only the inputs. The Python harness checks every expected field and reports the originating test name on failure.

To compare additional generated sequences directly against Helix, run

```sh
python3 scripts/differential.py ../helix
python3 scripts/differential.py ../helix --random 18000 --seed 4221 --insert 9000
python3 scripts/differential.py ../helix --commands-only
python3 scripts/differential.py ../helix --windows-only
python3 scripts/differential.py ../helix --commands --windows --random 25000 --seed 13447 --insert 16000 --insert-seed 3905
python3 scripts/differential.py ../helix --commands --windows --random 45000 --seed 223321 --insert 55000 --insert-seed 82941 --jobs 2
python3 scripts/differential.py ../helix --commands --windows --random 74000 --seed 654211 --insert 65000 --insert-seed 278001 --jobs 2
python3 scripts/differential.py ../helix --commands --windows --random 54000 --seed 9876512 --insert 34000 --insert-seed 77192 --jobs 2
python3 scripts/differential.py ../helix --commands --windows --random 43000 --seed 920661 --insert 55000 --insert-seed 191830 --jobs 2
python3 scripts/differential.py ../helix --commands --windows --random 40000 --seed 470923 --insert 42000 --insert-seed 32189 --jobs 1
python3 scripts/differential.py ../helix --commands --windows --random 12000 --seed 50004 --insert 6800 --insert-seed 83411
python3 scripts/differential.py ../helix --commands --windows --random 31000 --seed 114407 --insert 31000 --insert-seed 118745 --jobs 2
python3 scripts/differential.py ../helix --commands --windows --random 34000 --seed 1552047 --insert 34000 --insert-seed 1788869 --jobs 2
python3 scripts/differential.py ../helix --commands --windows --random 45000 --seed 801689 --insert 48000 --insert-seed 1234892 --jobs 2
python3 scripts/differential.py ../helix --commands --windows --random 45000 --seed 20261231 --insert 48000 --insert-seed 31122026 --jobs 2
```

This optional script exposes the Rust terminal key handler in a temporary source copy. It creates a new application for each input with language servers and word completion disabled. It compares the final text, directed ranges, primary selection, mode, status message, error flag, language, selected register, modified flag, pane count, buffer count and active buffer index. The inputs include 12,876 systematic cases and a seeded sample of mixed commands. The first command adds 4,500 sequences. A different result involving a multi-selection `*` search is reported separately if the Rust editor itself reproduces the Goose outcome on a subsequent run. Helix iterates a hash set of regex alternatives, while goose-helix keeps the alternatives in selection order.

The second command includes 9,000 insert-mode, newline and undo/redo sequences. On the pinned fork it produced 39,875 matching comparisons and one Rust panic. With the cursor at the end of `one\r\ntwo\r\nthree\r\n`, the sequence `2o<down>u<C-u><C-h>}<home><esc>uuU` triggers the `char_idx <= slice.len_chars()` assertion in `helix-core/src/graphemes.rs`. goose-helix completes the edit. The script counts this case separately because there is no reference result to compare.

The third command checks 902 command-line sessions against the Rust editor, including exact status messages. It covers the 123 leaf settings extracted from the fork's serialized configuration, nested groups, validation, flags, history, expansions and Tab completion. Use `--commands` to include these checks with the editing sequences.

Run `python3 -B tests/windows.py --settings-only` for those 902 sessions plus 11,756 settings checks. Add `--reference ../helix` to compare each result with the Rust editor. The offline suite checks the returned states against saved digests. [The generator](../tests/settings.py) starts from the 123 fields and 21 intermediate objects in the initial `:get` results. It tries partial updates, positional fields, duplicate keys, indexed lists, long status lines, Unicode markers, integer boundaries and JSON streams. The Rust debug build panics on seven extreme gutter or diagnostic widths. The CLI suite checks those separately, including the values returned by `:get` after both `:set` and `:toggle`.

[The table converter](../scripts/port_tables.py) reads the names, types, field order and unknown-field policies of 22 Rust configuration structs. Large ruler, gutter and statusline lists use a separate buffer. The terminal keeps that buffer across frames and updates it when a setting changes.

The full `tests/windows.py` replay also checks 1,044 language commands and 1,610 argument combinations across 34 commands. These cover empty and missing values, multiple arguments, register expansions, flag separators and quoted Unicode text.

[Command sequences](../tests/command_mix.py) bind every static command, including the ones without a default key. The suite compares 3,000 random sequences of static and typed commands, 1,378 sessions that close views or buffers while a mode or insertion is pending, and 9,144 sessions that run one command between two vertical motions to check the remembered column. `command_mix(count, seed)` generates other sequences. Runs with five more seeds compared 30,000 of them, and another 31,000 sequences used the installed grammars. The remaining differences are the defects listed in [the core guide](core.md#compatibility-boundaries).

[Viewport sequences](../tests/viewport_mix.py) compare the scroll position as well. After each of 1,556 random mixes of motions, edits, splits and settings, the first visible line, the wrapped rows hidden above it and the first visible column match the fork. Another 18,000 sequences from twelve seeds and 3,000 sequences that move, swap and close up to nine panes agreed too, apart from indentation in languages without an installed grammar.

The [clipboard tests](../tests/clipboard_commands.py) replace the clipboard programs with shell scripts and compare 1,040 sessions across nine providers, including one that fails, one that is missing and one that prints malformed text.

The [search command tests](../tests/search_commands.py) exercise the entire prompt and key sequence. They compare 14,400 forward and backward searches and 13,200 sessions that select, split, keep or remove ranges. Another 1,344 selection and 1,792 motion sessions exercise prompts whose early patterns match hundreds of positions. They cover editing the query, register reads, viewport restoration, acceptance and cancellation. The suite also compares 16,384 live selections with the regex prompt still open. Cases include counts around the wrap shortcut, reverse hits after an edit and undo, repeated searches, empty matches, CRLF and matches inside grapheme clusters. Run `python3 -B tests/windows.py --reference ../helix` for a live comparison of all twelve editor fields.

The fourth command compares 5,212 sessions that switch buffers, split windows, navigate jumps, edit and close documents. Use `--windows` to run these checks with the editing sequences. After building `build/test_cases`, `python3 -B tests/windows.py` replays these command and window suites plus 2,208 scrolling sessions, 4,390 register and macro sessions and 3,158 custom keymap sessions offline against digests of the verified Helix results. The scrolling tests use a 120 by 150 terminal and check page, half-page, alignment and view-relative motions between redraws. Pass `--reference ../helix` to compare every result with the Rust application.

The same test replays 1,048 text transformation and argument-validation cases, 1,668 command previews, 816 encoding commands, 590 shell filters, 1,093 insert sessions and 1,001 pair insertion sessions. The pair tests skip an existing closer while another selection inserts next to a multibyte character, combining mark, emoji or CRLF. The insert tests compare Backspace across adjacent selections when deleting a character changes the UTF-8 width under a neighboring cursor. The preview cases compare changes to the selection, jump list and error status after accepting or cancelling a prompt. Shell tests use fixed commands in a temporary directory, including nonzero exits, stderr and malformed UTF-8 output.

The fifth command combines commands, window changes and a second seed for the generated edits. It produced 59,989 matching results, including the two adjacent-cursor regressions that motivated the insert tests. One more input triggered the Rust grapheme assertion described above. On the same CRLF text and starting point, the sequence was `2o<right><C-h><C-u><backspace><C-s><esc>`.

The sixth command ran 118,986 comparisons with no differences. Four additional inputs triggered the same assertion in Rust.

The seventh command produced 157,988 matching comparisons after fixing insertion next to another cursor that stepped over a closing pair. One match involved a variable Rust search result. Two additional inputs hit the Rust grapheme assertion.

The eighth and ninth commands produced 106,988 and 116,987 matching comparisons. One result from the eighth run matched on retry due to the order of alternatives in Rust's search. Two further inputs in that run and three in the ninth triggered the same grapheme assertion.

The tenth command produced 100,987 matching comparisons. Three more inputs hit the Rust grapheme assertion on the same CRLF text, including a directed two-selection edit.

The eleventh command compared all twelve fields. Of 37,790 sessions, 37,788 matched. The Rust debug build stopped on the grapheme assertion once and on a subtraction overflow during repeated auto-pair insertion once.

The twelfth command matched all twelve fields for all 80,990 sessions. The run recorded no variable outcomes or Rust panics.

The thirteenth command matched all twelve fields for 86,989 sessions. The Rust editor hit a grapheme assertion in one other session, after opening lines, moving right and deleting across a CRLF with the whole document selected backwards.

The fourteenth command matched 111,986 sessions across all twelve fields. One search result matched on retry due to the order of alternatives. Four CRLF examples triggered the grapheme assertion in Rust.

The fifteenth command matched all twelve fields for all 111,990 sessions, with no variable outcomes or panics.

The offline suite also checks all twenty-four inputs where the source editor panicked. Three additional checks follow the reversed CRLF selection through the original insertion, undo and a second redo. It checks valid UTF-8 endpoints, the primary index, normal mode and undo restoration where applicable. These are separate from the comparison totals.

The exit-status suite checks 54 invocations of `:cquit` and `:cquit!` in a terminal and through `--keys`. The editor parses a signed 32-bit integer, falls back to one if it is missing or invalid, and preserves the code if unsaved changes initially prevent quitting. Use `:cq -- -1` to pass a negative number. Linux reports the low eight bits to the shell. Run `python3 -B tests/exit_status.py --reference ../helix/target/debug/hx` to exercise the fork in a terminal too.

The startup tests exercise 142 file placements, 15 argument errors and 17 configuration and log path sessions. The file cases cover alternate spellings of a path, multiple cursor positions, line numbers, UTF-8 data, split windows and literal filenames that resemble options. To run both executables use `python3 -B tests/startup.py --reference ../helix/target/debug/hx` with an interactive Helix build. The test edits the selections and verifies the saved file in a temporary directory.

A relative `--log` path is opened in the launch directory. A relative `--config` path is read after applying `-w` or the first directory argument. The `:config-open`, `:config-reload` and `:log-open` commands resolve the supplied name from the current directory. Changing directory alone keeps the loaded user settings, even if a different file has the same name there.

Another 12,336 [selection sessions](../tests/keymaps.py) check mode changes, primary selection rotation and deletion, direction flips and EOF points next to nonempty ranges. They include custom Insert bindings where `exit_select_mode` leaves the editor in Insert mode.

An additional 12,800 sessions cover moving between buffers and panes, creating splits and navigating the jump list while editing. A switch restores an append cursor and removes temporary indentation before saving the old view. A split of the current file copies the selection as it stood before that restoration. A forward jump can read a saved selection without committing the current insert. Its scalar offsets are converted to bytes using the pending patches and the current text.

The `g.` motion uses the first change in the committed transaction that overlaps the original primary selection. If none overlap, it uses the first change. The tests compare 10,929 sessions with typing, automatic pairs, multiple selections, undo, redo and Insert bindings. In 15 other cases the previous position falls beyond the shortened buffer and Rust hits a grapheme assertion. goose-helix clamps the jump to EOF. Separate tests check the jump, another motion and undo. Another 24,576 mixed sessions check `g.` on multilingual text after editing, navigating the jump list and traversing undo branches.

The mapped command suite binds 187 commands to `Q` in Normal, Select and Insert mode. Its 11,872 comparisons cover counts, typing before dispatch, multibyte text and reversed ranges. A terminal test checks a manual `signature_help` binding once the asynchronous handler has posted its response.

The keymap tests pass the same TOML through both editors. They cover command lists, cancellation of nested insert bindings, sticky menus, Unicode chords and the action repeated by dot. When a binding moves the cursor and switches to Insert mode, dot runs the action that entered Insert and replays the following input.

The completion checks cover 181 insert sessions, including filtered word suggestions, Unicode prefixes, directed selections, macro recording, cancellations, counted repeats and undo boundaries. Run `python3 -B tests/repeat.py --reference ../helix/target/debug/hx` with an interactive Helix build to compare the resulting files through a pseudo-terminal. The regular test target checks the same sessions offline. A separate language-server fixture verifies that dot reuses the accepted edit without requesting the completion a second time.

The language editing suite replays 893 sessions with no installed grammars
and the same 893 with Rust and Go parsers. It checks insertions, closing
delimiters, spaces and backspaces with global and per-language auto-pairs.
Eight sessions use Tab to complete a language name containing whitespace,
a quote, punctuation, non-ASCII text or NUL. The resulting comment syntax
checks which profile was selected.
The suite uses custom profiles that borrow the Rust grammar. Names include
spaces, Unicode, shared prefixes and lengths on either side of the Linux
255-byte filename limit. Even longer names can select the parser and the
profile’s auto-pairs. A query directory must fit in one path component.
When the primary
selection has no syntax layer, Helix uses the global map. For a syntax layer,
`auto-pairs = true` selects built-in pairs, `false` inherits the editor map
and `{}` supplies an empty map. A global `false` disables all three.

The suite also exercises indentation, reflow, line and block comments,
continuation on new lines and joining commented lines. A missing list of
comment tokens, an empty list and a list containing an empty token have
distinct effects. For example, an empty block list inserts the default
`/* */` pair but recognizes no existing pair for removal.
In 140 sessions the test waits for the terminal to report a successful
configuration reload before editing again. Refreshing re-detects the
language for each open file and preserves the document's current indentation
and line ending.
Run `make test-grammars-extended` to prepare the runtime.

```sh
python3 -B tests/language_editing.py --reference ../helix/target/debug/hx
python3 -B tests/language_editing.py --reference ../helix/target/debug/hx --runtime build/ts_check/runtime
```

The `:character-info` command, configuration diagnostics and `xtask` highlight dumps share Rust's character and string quoting rules. The default tests check the results for every Unicode scalar. With the fork's Rust toolchain on the path, run `python3 -B tests/debug_text.py --rust` for a direct byte comparison of both forms.

The build also runs 6,415 macro parser cases. These include the 53 named key codes extracted from `helix-view/src/input.rs`, all modifier orders and combinations, and malformed names and function keys. Run `python3 -B tests/keys.py --reference-dir ../helix/target/debug/deps` to check the canonical recordings and parser errors directly against a built copy of `helix-view`.

For the review protocol, build a matching Rust `hx` and pass its location to the comparison suite. It works in temporary Git repositories.

```sh
python3 -B tests/services/review.py --editor build/gx --reference ../helix/target/debug/hx
```

## Startup configuration

`make test` runs `tests/configuration.py` against 7,713 pairs of user and
optional workspace TOML files. The inputs include each editor option,
positional and named fields, redefinitions, quoted dotted keys, multiline
strings, dates, numeric limits, custom clipboards, themes and keymaps.
The test records whether the files loaded and compares every serialized
editor field on success. Separate keymap tests check the resulting actions.

For an independent comparison, build the pinned fork's `helix-term` library
and pass a directory containing a single build of it and of `serde_json`.

```sh
make build/test_config
python3 -B tests/configuration.py --reference-dir ../helix/target/debug/deps
```

The optional adapter invokes `Config::load` for the user file first.
For a trusted workspace it then reads both files and restores the user's
workspace trust policy, following `Config::load_default`. The two editor
tables merge up to depth three. Arrays concatenate within that depth, and
a matching named table moves to the end of its array after merging.
A local theme replaces the global one. Both keymaps extend the defaults.

A rejected file is explained in the words of Helix's TOML and Serde
libraries, including the line, the marked columns and the path of the
setting. An interactive start prints the explanation, waits for Enter and
continues with the default configuration or the compiled languages. With
`--strict` or `--headless` it exits instead. `tests/config_errors.py`
compares 536 malformed or mistyped files with the text recorded from
Helix. Two explanations differ. An integer that does not fit in 64 bits
is reported even if an unknown field precedes it, and a date in place of
an enum variant or a key binding is treated as a string.

The workspace trust suite compares 41,818 decisions from 406 lists of
patterns with `helix_loader::workspace_trust::build_trusted_globs`. It
also checks 994 decisions and the corresponding on-disk
records for 142 directories. It covers nested and empty directories, symlinked
files, invalid UTF-8, embedded newlines and names whose component ordering
differs from byte ordering of the whole path. Reopen each grant in another
process and compare the results with `helix_loader::workspace_trust` using
`python3 -B tests/workspace_trust.py --reference-dir ../helix/target/debug/deps`
after building `build/test_core_walk`. The editor hashes regular files in
32 KiB chunks. It retains only the requested configuration files from
that pass. The editor parses both settings and languages from those
verified bytes. Grammar commands request just the language file.
The tests compare each retained file byte for byte before and after a
workspace change and after exclusion.
`make test-limits` adds a folder with more than 20 MiB of data, including
one file larger than the 16 MiB reserve. It also checks a 17 MiB grammar
header. A change to its last byte triggers a rebuild even if its length and
modification time stay the same.

The three workspace commands use the focused document’s workspace. A
scratch buffer keeps its initial workspace across `:cd`. A move or a
completed save-as associates it with the destination workspace.
`tests/workspace_sessions.py` checks the resulting files after 39 sessions
in both drivers. Add `--reference ../helix/target/debug/hx` to compare
the same actions with interactive Helix. Another 23 sessions check the
workspace prompt for plain text, built-in servers and debuggers, language
overrides and workspace files. The warning badge follows the active
document. Each project can prompt once per session, including when a
document from that project opens in the background.

Eight interactive sessions exercise `:cd`, `:pushd` and `:popd` with
and without a workspace marker. These commands keep the current theme,
manual language selection and `:set` changes. goose-helix takes an extra
precaution when a trusted project supplied global settings or language
definitions. Leaving its root drops those overlays, restores the corresponding user
settings from the last successful load and adds "settings of the previous
project no longer apply" to the message with the new directory. Use
`:config-reload` to apply the new workspace's approved settings. It leaves
an unapproved workspace on the user settings. Helix keeps the project's
key bindings and settings active in whichever directory follows.

Six startup sessions check a missing, empty or populated global config.
Helix reads the global file before merging project keymaps and settings.
Without it the editor starts with defaults, while a previously trusted
project can still supply languages. Accepting trust saves the grant.
If the global file is absent the refresh reports the missing file and
the project’s languages take effect at the next startup.

Runtime changes to the workspace policy apply to existing documents.
Twelve sessions check debugger access after changing trust levels,
toggling options and replacing or editing the list of trusted paths.
The live service test switches between a user server, a project server
and denied access. It checks which server received each open and close
and that neither received edits or saves during the denied periods.

`configuration_defaults.json` contains the reference settings in struct
field order. The offline digests include both documents and their results.
The runner clears desktop environment variables and uses an empty search
path so installed terminal and clipboard programs cannot change defaults.

The language configuration suite checks 342 bundled language profiles,
202 server definitions, and 2,020 overrides and malformed inputs. It compares
the fields used for file detection, editing, formatting, language servers
and debug launches. Each fixture identifies a language and optionally a
server. The reference adapter keeps just those defaults, merges each file
with `helix_loader::merge_toml_values` at depth three, and deserializes
the resulting `helix_core::syntax::config::Configuration`. It checks the
acceptance decision as well as the resolved fields. The pinned digests
also cover the inputs.

```sh
make build/test_language_config
python3 -B tests/language_config.py --reference-dir ../helix/target/debug/deps
```

The lookup tests run the same 31,780 inputs through the generated profiles
and the runtime TOML loader. They check filename globs and extension
precedence, Unicode whitespace and digits in interpreter lines, `env`
options, language IDs and scope names. The custom language cases exercise
equal-length globs, shared extensions, empty values and embedded newlines.
The two loaders preserve each list element, including an empty extension
that matches a trailing dot. To compare both paths directly with the
Helix syntax loader, run

```sh
make build/test_languages
python3 -B tests/language_detection.py --reference-dir ../helix/target/debug/deps
```

When Cargo produces multiple copies of a library for host and target, the
comparison script follows the dependency fingerprints of `helix_core` to
select the matching libraries.


## File-backed comparisons

`make test-buffers` exercises 13,857 sessions, including 621 focused operations, 1,800 mixed sessions, 450 additional save sessions, 1,386 language and encoding changes, 1,008 EditorConfig sessions, 360 changes to an open workspace’s EditorConfig file, 864 encoded file sessions, 565 file argument and write cases, 1,399 saves and moves onto existing files, 609 quoted paths, 330 paths containing NUL, 135 paths at the Linux component length limit, 1,315 file insertions, 1,629 open commands, 1,167 file jumps, 135 navigation requests and 84 returns to the last modified buffer. Each starts in an isolated directory and checks the active document, directed selections, mode, modification flag, open buffer count, active index, view count, selected register, active language, status text, error flag and resulting directory tree. The ordinary test suite runs 89 focused cases, 49 saves over existing files, 18 language and encoding cases, 16 file argument cases, 31 read and open cases, 51 file jumps and 44 EditorConfig cases.

The `:read` sessions insert files at directed and multiple selections, then check undo, redo and saving. The `:open`, `:hsplit` and `:vsplit` sessions include multiple paths and line and column suffixes. The file jumps cover `gf`, `Ctrl-w f` and `Ctrl-w F` with quoted paths, multiple selections and paths relative to a nested file. Opening the current file in a split starts at the beginning of the file. A plain `:hsplit` or `:vsplit` copies the existing selection and scroll offset. Both preserve the view's jump history. The navigation cases send `gd`, `gD`, `gy`, `gi` and `gr` without a language server. Each runs in a separate Rust process because the job queue is global. The adapter processes callbacks until the editor reports the failed lookup.

Each document keeps its resolved EditorConfig settings. Opening, changing the path and reloading the configuration can read new settings. Reloading the text or changing languages uses the stored settings. An explicit `charset` selects the initial output encoding without a byte order mark. The decoder still recognizes a mark in the input. Reloads, moves and save-as operations preserve subsequent encoding choices.

With `:config-reload`, the fork reads the user config file before any local settings. A missing file reports an error even though a fresh editor can start with defaults. The old `editor-config` flag governs EditorConfig lookup during the refresh. Indentation and line endings are retained until a language change, reload or other detection step.

The encoded files cover UTF-8 and both UTF-16 byte orders with byte order marks, Latin text, ISO-2022-JP escape sequences and mixed scripts. Each session compares the on-disk bytes as well as the decoded buffer after writes, reloads, undo and reopening a saved file. Non-UTF-8 files use hex in the comparison output.

Run `python3 -B tests/buffers.py --reference ../helix` to compare directly with the Rust editor. It builds an integration adapter in a temporary copy and waits for pending pre-save jobs and disk writes before the next key. Mixed save-all cases check state after Escape since concurrent writes may finish in either order. The focused cases also check the status message after a single save.

`python3 -B tests/permissions.py` runs 331 more file sessions on files and folders that the user may not read, write or enter. Under root they run as `nobody`. Pass `--oracle` with the executable that `tests/buffers.py --reference` builds to repeat them in the Rust editor.

One mixed session undoes `:reload-all` on a document with selections in two panes. The fork gets its history view from the first key in a hash map. Both selections occurred in live comparisons. The adapter retries a differing reload result on fresh files and requires the complete state to match a real Rust outcome. goose-helix prefers the focused pane if it already has a selection for that document.

## Working directories

goose-helix keeps the shell’s logical working directory when the absolute path in PWD identifies the same directory as the process. This retains a symlinked workspace name for command arguments, configuration lookup and file names. It keeps the last known path after a directory is removed. File names inside the working directory are shown relative to it. Names elsewhere under HOME use the tilde prefix.

The directory stack holds ten entries, newest first. As in the pinned fork, a push records the previous directory even if the change fails. Use the command `:cd -- -` to return to the last directory. The option parser treats a lone dash as a flag until the double dash.

## Language health reports

`python3 -B tests/health.py` checks 502 reports. It covers every built-in language, misspelled IDs, user-defined tools and grammar filters, and both piped output and terminals from 24 to 200 columns. The ordinary suite runs 130 reports using custom profiles. Set `NO_COLOR=1` to suppress diagnostic colors. Like Helix, the terminal table still uses bold headings.

The language reports read `.helix/languages.toml` from the current workspace, including before a trust decision. Explicitly excluded workspaces are skipped. The reports look up the programs without starting them. The filter for `--health languages` follows the grammar installer’s separate trust check. The tests exercise both lookups from a nested directory. A readable empty query file counts as present and can disable a lower priority query.

Add `--reference ../helix/target/debug/hx` to compare each report with the interactive Helix build. The default comparison uses a temporary runtime with the checked-in queries and no parsers. Add `--runtime build/ts_all/runtime` after `make test-grammars-all` to compare both editors with the same installed grammars.

## File writes

A `%u{0}` expansion can insert a NUL byte into an argument. Linux cannot represent a NUL inside a filename. Commands reject these paths without using the part before the NUL as a filename. The fork can create an in-memory buffer named with a NUL via `:open`, `:vsplit` or `:hsplit`. goose-helix rejects that name with "file name contained an unexpected NUL byte" because file and service interfaces use NUL delimiters. The part before the NUL never reaches the file system or a language server.

The Linux host reports the device, inode, modification time and size used to detect external changes. Helix compares only the modification time, so it overwrites a file that another program replaced with an older one. goose-helix asks for `:w!` there. An ordinary atomic save writes a private temporary file in the same directory, copies the group and permissions, flushes it, and renames it over the original. A single symbolic link points to the file to replace. For hard links or additional symbolic links, the editor makes a temporary backup and writes through the open descriptor to keep the target inode intact. A failed write restores from that backup in 64 KiB chunks. If recovery also fails, the error gives the location of the retained copy.

As in the fork, `:write-buffer-close` looks up the buffer to close before a save-as changes the path. Supplying a new name writes it, leaves it open and reports that the old buffer list had no entry for the new name. Use `:write new-name` followed by `:buffer-close` to close the renamed buffer. `:write-all` reports modified scratch buffers. `:write-all!` skips them without assigning a filename.

As in Helix, `:w name` replaces a file that is not open if it was last modified before the document was read or saved. A newer file needs `:w!`. For the document's own file goose-helix also compares the inode and size, so it notices a replacement with an older timestamp. If the file is gone, `:w` creates it again. Devices and pipes are written in place. A failed write reports the operating system's error. It restores an existing file and, unlike the fork, removes a new file that it could not finish.

goose-helix keeps one editable buffer per file path. It rejects a save-as or a move onto a different open buffer with "A buffer for this file is already open", even with `!` and however the path is spelled. Save or close the other buffer first. It also does not let `:move` give a buffer without a file the path of an existing one. Helix replaces the file, which leaves two buffers with one path, two language-server documents for one URI and the unsaved edits of the first buffer behind a stale file. After the refusal both buffers keep their text, undo history and server document. A symbolic link counts as its own path here, as in Helix. Saving to it writes the file behind it.

An omitted save destination writes the current file. An explicit empty argument such as `:w ''` or an empty register expansion is a directory destination and fails, including with `!`. Commands that wait for a write, such as `:wq`, keep the pane open if it fails. As in the original editor, `:exit` and `:exit!` skip the write entirely for an unchanged buffer, even with a file name.

The CLI tests use a process file-size limit to induce short writes and verify both hard-link names, file contents and cleanup. They also cover repeated save-as and write-quit in a split. In an interactive session, `:write`, `:update`, `:write-all` and auto-save can run disk writes in the background. Each writer receives a copy-on-write snapshot and returns filesystem metadata to the editor. Edits made during the write remain dirty. A second save of the same file waits for its predecessor. Opening either name while a save-as operation is pending waits for the path to settle. This prevents a second buffer from taking the destination. Closing by filename leaves unrelated later formatters queued and cancels manual formatting of the closed buffer. Operations such as reload, move and quit collect the relevant results first. Up to four writers can run concurrently. Excess jobs, headless sessions and combined write-and-close commands use the synchronous path.

Language server code actions and formatting also advance between input events. Each requested action sees the version produced by its predecessor. Switching buffers keeps the original document as the save target. When another edit makes a formatting response stale, the editor skips that response and saves the latest revision. A language server requesting text with `didSave` receives the exact UTF-8 snapshot sent to the writer.

External formatters receive the UTF-8 snapshot on stdin and run in the directory containing the file. The editor expands variables and registers in each configured argument. If the command is missing, it tries the language server. In an interactive session, both manual formatting and format-on-save drain stdout and stderr alongside terminal input. Closing the document cancels a pending manual formatter. A failed manual command reports an error, while a failed automatic command leaves the text unchanged and allows the save to continue.

## Building and debugging

`make check` is the quickest type check. It uses the older of goosew's two compilers, while `make` only takes the newer one (`--compiler gosling-only`): goosew would otherwise switch without a word to the older one for code that the newer one refuses, and the editor would be several times slower. `make` then runs `goosew` with `--target wasm-direct --wasm-memory64 --wasm-sparse-stacks` and passes both the editor module and a host module to `wtime-aot`. The two host entry points select the x86-64 or AArch64 Linux syscall ABI. Sparse stacks have a virtual stride of 1 GiB each on x86-64 and 257 MiB each on AArch64, whose kernels can offer less address space. Physical memory is committed as a stack grows. On x86-64, rebuild with `make STACK_RESERVE=64M MAX_PAGES=8388608` for a smaller address space, which also reduces the maximum size of a document or search result. More than `4G` is not possible, because the history stores offsets in 32 bits. Change `OPT`, `GOOSEW` or `WTIME_AOT` on the Make command line to experiment. Changing `STACK_RESERVE` regenerates the host’s size constant and rebuilds the guest. Clean first when changing other compiler flags.

The editor reads the first file directly into its UTF-8 editing array and writes valid, BOM-free UTF-8 without a second output buffer. JSON snapshots escape the document in chunks. The editor leaves two 64 KiB pages per region for the Wasm guard and temporary values. The combined open-buffer budget counts each document at its largest editable size so undo and redo have room to restore it. Closing a document releases its reservation. The undo byte arena has a separate budget of the same size, shared across documents. Commands that construct large intermediate results, language servers, syntax highlighting, search results and physical memory can impose smaller practical limits.

An edit in a document of at least 1 MiB [divides the active text](../src/core/live_text.goose). The front is a plain slice that reaches from the start of the text to 64 KiB behind the last edit. The bytes after it stay where they are, as a stack of pieces whose last one follows the front. An edit within the front moves at most the rest of the front. An edit before it pushes what lies between as another piece, and a reader that needs more takes pieces back into the front. Short pieces move to a spare array. Reading only ever adds to the two arrays, so slices of the front stay valid until the next edit. Reading a file and activating a stored document leave up to 8 KiB free before the text, as far as the document limit allows, so that edits near the start can move the bytes in front of them instead. Selections, history and language-server offsets always start at the first byte of text. A transaction with more than 1,024 edits and documents with a grammar use one run.

A text of that size also stays where it is when another document becomes active. There are four such places, and the line index waits with the text. The services read it there as their own snapshot of the inactive document, and only copy it once it is about to change. Smaller texts, and large ones without a free place, move to a pool.

The foreground service snapshot is the active array itself. Before each change, the editor records its range and the bytes that it removes, and combines them with earlier changes since the last sync. `svc::snapshot_text` returns the array while there are none. If something asks for the old text between an edit and the sync, it takes the changes back in a copy. So does switching to another document, unless the text stays in its place. Changes that exceed the limits also leave a copy, and the services then compare the two texts. Changes of the line index wait until something asks for a row. Dense indexes of at least 4,096 lines store a shared byte adjustment, so that only the rows outside the longest run between two edits move. LSP recognizes CR, LF and CRLF here. Git hunk lookups convert back to absolute offsets and count LF bytes only. Sampled indexes are rebuilt when edits touch line endings. The snapshot test compares the text and line positions with a scalar scan after 18,000 revisions.

Use `make test-limits` to exercise a 16 MiB build, including expansion during text decoding and encoding, failed edits, stdin, undo capacity and switching between fragmented buffers. `make test-large LARGE_MIB=256` also creates a 256 MiB file, edits both ends, undoes and redoes changes, and checks the hashes of both stdout and the saved file. It also checks an edit with 256 simultaneous cursors and one that selects both ends using `\A.|.\n\z`. It reports elapsed time and peak resident memory for the editor.

Run `make bench-latency LARGE_MIB=64` to measure the time between sending one insert-mode key and receiving the end of a synchronized terminal frame. The test opens plain text with 64 bytes per line in a 100 × 28 pseudo-terminal and disables completion and language servers. It reports the median and range of 13 inserts at each end of the document and verifies the inserted text on disk. Use `python3 -B tests/latency.py --size-mib 8 32 --samples 50 --editor build/gx` to choose other workloads. Elapsed times include scheduling delays. Run the benchmark outside other build and test jobs for comparisons. `tests/stalls.py` measures opening, jumping and editing with grammars and language servers, also in Helix. The [results](terminal.md#waiting-for-colors) are listed with the machine they come from.

Run `python3 -B tests/latency.py --multi --size-mib 8 64` to measure inserts with 8 and 256 adjacent cursors near the top and with cursors on the first and last text characters. The test waits for insert mode before timing, checks the final file size and verifies each insertion at its expected offset. With `--history` in place of `--multi`, it prepares two revisions at the same sites and measures alternating `2u` and `2U` commands. Each sample pair contains one counted undo and one counted redo.

For a focused test, build and run a test executable directly. The permissions before the standalone `--` belong to wtime. Editor arguments come after it.

```sh
make build/test_transaction build/test_editor
build/test_transaction --
build/test_editor --allow-files / --allow-env '*' --
```

## Profile-guided builds

The [training script](../contrib/pgo.py) adapts the fork’s `contrib/pgo.py` to wtime. Build and train on the target machine. The normal executable runs on every x86-64-v2 processor, or on the one that `make TARGET_CPU=x86-64-v3` names. `make native` selects `--target-cpu native` and `make install-native` installs this variant. The normal executable, native build and profile-guided build use separate directories.

| Command | Result |
| --- | --- |
| `make pgo-build` | Compile the instrumented `build/pgo/instrumented/gx` with `--pgo-gen` |
| `make pgo-train` | Run the standard training sessions and merge their profiles when the instrumented build changes |
| `make pgo-merge` | Merge current standard and manual profiles without running the workload |
| `make pgo` | Build, train and compile `build/pgo/gx` using `--pgo-use` |
| `make test-pgo` | Run the optimized binary through CLI, terminal and integrated service tests |
| `make install-pgo` | Install the optimized executable under `$(DESTDIR)$(PREFIX)/bin` |

Training uses an isolated temporary home and generated source files. It drives a 120-column, 40-row pseudo-terminal with xterm, Kitty and Ghostty settings. Each session edits a buffer, opens a completion menu, undoes the change, scrolls, searches, filters file and buffer pickers, switches buffers and opens and closes split views. The two large Rust fixtures each have 24,000 assignments. Language servers stay disabled during training.

To include a manual session, run `make pgo-build`, use `build/pgo/instrumented/gx` and exit normally. It writes `build/pgo/session.wtpgo` on exit. Each manual run replaces that file. Move it to a unique name under `build/pgo/raw/` before another run to keep more than one profile. Run `make pgo-merge` and `make pgo` to use the result. The merger ignores files older than the instrumented ELF, checks the wtime module identifier and edge layout, and sums counters with saturation. wtime validates the merged profile against the WebAssembly module before compiling it.
