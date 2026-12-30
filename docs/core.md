# Editing core

The source reference is [mewhhaha/helix at a4148d28](https://github.com/mewhhaha/helix/tree/a4148d280a6f63b36356db23088f70e09a43a406/helix-core/src).
The table maps the Rust files to the implementation used by the editor. It describes the port's scope. A row is not a claim that the two implementations agree on every input.

## Representation and invariants

* The active document holds a contiguous UTF-8 byte array. A position is a gap between bytes, from zero through the byte length. Rust Helix uses Ropey character indices in many of the corresponding APIs. Convert offsets at protocol boundaries, including UTF-16 LSP positions.
* A range keeps its direction. `anchor` stays fixed while extending, and `head` moves. The selected bytes are `lo(r)..hi(r)`. In a forward selection the visible block cursor is on the grapheme immediately before `head`. Normalization sorts ranges, merges overlaps and preserves the primary selection. `ensure_invariants` also snaps endpoints to grapheme boundaries and supplies minimum-width selections where possible.
* Grapheme boundaries follow Unicode 17. Ordered cursor motions start from aligned gaps. For sparse and reversed lookups, the grapheme cursor keeps the start and extent of its current run of regional indicators to resolve flag pairs. The first pair can include preceding Unicode Prepend characters. Character searches for line breaks share one target per source line unless they need to skip an adjacent break.
* Lines and columns start at zero. The default Helix LF and CRLF conventions apply. A final line ending creates an empty last line. CRLF occupies two bytes and forms one grapheme. The optional Rust `unicode-lines` feature is outside this port.
* Copying selections to other lines groups sources by their visual columns, signed height and row modulo height. Overlapping copies then visit each candidate row once per group. Short lines do not count as successful copies. A bitmap skips rows already known to end before the requested column, but a position inside a tab or a wide grapheme leaves the row eligible for later copies. The primary cursor follows its own final copy.
* Line selection reuses the bounds of each source row and indexes destination rows directly. The `select_line_above` and `select_line_below` commands share the remaining count across cursors. The `extend_line` family starts each cursor with the full count.
* Raw columns count graphemes. Visual columns expand tabs from the current cell, account for wide characters and keep combining sequences together. A range remembers its target column and the visual row within a wrapped line during vertical movement.
* `Alt-.` remembers the original motion and count, including paragraphs, syntax jumps, diagnostics and changed lines. A new count repeats the entire motion. Repetition detects cycles in selection direction and keeps the final jumps available for undoing navigation.
* Undo and redo apply available revisions and report a short count when they reach the oldest or newest change. The chronological key bindings visit each intermediate revision, preserving the directed selection from the last step across branches. The typed commands jump directly to the nearest available target.
* A count on dot repeats plain insert or append text in one undoable edit when the key bindings, auto-pair rules and grapheme boundaries allow it. A single delimiter can nest pairs in bulk or skip an existing closer. Steps that change the cursor direction or move past a closing quote run individually before the rest of the count. A one-key movement macro can stop once the full selection stops changing, including saved visual columns.
* Dot can group line splits within leading whitespace and simple line openings above or below the selection. Repeated tabs account for each earlier cursor’s effect on later tab stops. Smart Tab still checks for a syntax jump or an active snippet.
* Repeating Backspace or Delete with dot can remove an ASCII run in one edit. A paired delimiter, indentation or a potential change to a neighboring grapheme boundary needs individual steps. A deletion stops once it leaves the text and all selections unchanged, including an operation that replaces the last line ending with itself.
* Macro recording sees the original key before a completion menu, popup or dialog consumes it. Terminal recordings preserve Shift on uppercase characters, including Unicode, unless the terminal supplied a shifted alternate key. Replay uses Helix’s key parser and removes Shift from character events for command lookup.
* A macro bound to a key executes once regardless of the count and shares the recursion guard of the @ register. When dot replay requests a macro, it runs after the full repeat count finishes. A selected register survives dot, Insert events and next-key callbacks until an ordinary Normal or Select command takes it.
* Interactive insert and append enter Insert before requesting a character. A key consumed by a callback is omitted from dot replay but retained in recorded macros. Counted keys combine independent insertions into a single edit and handle changes to grapheme boundaries or pair rules one step at a time.
* Counted pastes normalize each register item once. Opening and indenting lines and pasting check total growth before allocating the repeated bytes. Text, undo snapshots, edit records and selections each have an independent capacity set by the build’s stack reserve. Oversized edits leave the document intact. Run `make test-limits` to exercise these boundaries with a 16 MiB reserve.
* Text queries accept slices. The default revision of `-1` bypasses the document index. Pass a revision only with the complete active buffer and its matching editor revision. `index_lines` prepares the index, `update_lines` receives a prepared transaction and the resulting text, and `invalidate_lines` drops state when changing buffers. Each indexed chunk stores its cumulative byte and LF counts. Normal chunks cover about 2 KiB. Checkpoints for eight recently visited lines store both grapheme and cell columns. Edits invalidate affected checkpoints.
* Search caches reuse a compiled program and a ring of recent reverse matches while the query, options and document revision agree. The workspace matcher can pause between UTF-8 transitions. Keep the same program, machine, text and iterator while `resume_match` returns a hit starting at `-2`. A start of `-1` means exhausted. A zero deadline completes the current match synchronously.
* The file picker, file explorer and workspace search share one incremental directory walker. `begin_files` takes a snapshot of the options, `next_files` appends complete paths in sorted depth-first order until the absolute deadline, and `cancel_files` discards the stack and active ignore patterns. The walk checks time between entries and between each child of a flattened directory chain. The explorer lists `../` first when available, then sorted directories, then sorted files. A single directory read or filesystem operation can exceed the requested interval.

## File map

Paths omit `helix-core/src/` and `.rs` on the left and `src/core/` and `.goose` on the right. Paths starting with `src/` are relative to the repository root.

| Rust source | Goose implementation | Scope |
| --- | --- | --- |
| `chars`, `graphemes` | `chars`, `graphemes`, `unicode_tables` | UTF-8 decoding, character categories, forward and reverse extended grapheme boundaries, display widths |
| `line_ending`, `position` | `line_ending`, `line_index`, `position` | EOL detection, line offsets, column conversion, revisioned indexes |
| `selection`, `movement` | `selection`, `movement`, `src/term/commands/movement` | Directed ranges, primary selection, horizontal and vertical motions, words, jump labels, subwords and paragraphs |
| `textobject`, `object` | `textobject`, `object`, `structure`, `syntax/cursor`, `syntax/layer_range` | Word, paragraph and pair objects, syntax selections, query captures and object navigation |
| `surround`, `match_brackets` | `surround`, `match_brackets`, `object` | Matching, enclosing pairs, quoted text and syntax-aware matching |
| `auto_pairs`, `comment` | `auto_pairs`, `comment`, `comment/dispatch` | Pair insertion, skipping and deletion, line and block comments, joining lines and language resolution inside injections |
| `indent` | `indent`, `indent/query`, `indent/newlines` | Detection, indentation commands, opening lines, splitting pairs, comment continuation and syntax indentation |
| `case_conversion` | `case_conversion`, `chars` | Case mapping, word boundaries and identifier style conversions |
| `increment/mod`, `increment/integer`, `increment/date_time` | `increment`, `increment/integer`, `increment/date_time` | Signed 128-bit arithmetic, exponent-free integer formats, separators, calendar and clock increments |
| `wrap` | `wrap` | Hard reflow with prefix handling, ASCII space separation and optimal-fit line penalties |
| `doc_formatter`, `doc_formatter/test`, `text_annotations` | `src/term/ui/document`, `src/term/ui/formatter`, `src/lsp/decorations`, `src/test_tui` | Viewport layout, soft wrapping, annotations, display coordinates and rendering tests |
| `search`, regex operations in `selection` | `search`, `search/{program,classes,parser,compiler,size,matcher,unicode,workspace}` | Find and till, regex matching, backward search, select, split, keep, remove and substitution |
| Search commands in `helix-term/src/commands`, `helix-term/src/ui/{mod,prompt}` | `src/term/commands/{search,complete,global_search}`, `src/term/prompt`, `src/term/ui/{line,prompt}`, `src/view/register` | Workspace matches, live previews, query history, register selection, word movement, completion, restoring selections and viewport on cancellation |
| `command_line` | `command_line`, `src/view/expansion`, `src/term/commands/typed` | Tokenization, quoting, escaping, register, Unicode, variable and shell expansion, command dispatch |
| `fuzzy` | `fuzzy`, `fuzzy_normalize`, `src/term/ui/picker_match` | Nucleo pattern atoms, smart case and normalization, scores, ranking and highlighted byte positions |
| File pickers in `helix-term/src/ui/mod`, `helix-term/src/commands` | `src/loader/{walk,ignore,glob}`, `src/term/picker`, `src/term/ui/picker_match` | Incremental traversal, ignore sources, symlink handling, fuzzy ordering and filtered labels |
| `helix-view/src/document::read_and_detect_encoding` | `src/view/{detect_encoding,detector_single,detector_cjk,detector_models}` | Initial document sample, UTF-8 and ISO-2022-JP validation, single-byte and CJK scoring, encoding selection |
| `editor_config` | `editor_config`, `src/loader/editorconfig`, `src/loader/glob` | Section globs, inherited and unset properties, document defaults |
| `transaction`, `history` | `transaction`, `history`, `history/compose` | Edit preparation and application, selection mapping, undo and redo branches |
| `syntax`, `syntax/config`, `config` | `syntax`, `syntax/config`, `syntax/{tree_sitter,transport,layers,query,query_sources,query_result,predicates}`, `src/term/config` | Language table, configuration, parsing, injections and query evaluation |
| `syntax/display`, `syntax/rainbow` | `syntax/highlighter`, `src/term/ui/syntax`, `src/tui/buffer` | Highlight spans, rainbow brackets and display cache |
| `syntax::pretty_print_tree`, `indent::get_scopes`, inspection commands in `helix-term/src/commands/typed` | `syntax/inspect`, `src/term/commands/inspect` | Host syntax scopes, injection layer ancestry, pretty-printed subtrees, and visible highlight names from the active theme |
| `syntax/textobject_cache` | `syntax/textobject_cache` | Per-revision indexes for grouped captures, with layer and query precedence |
| `completion`, `diagnostic`, `diff` | `completion`, `diagnostic`, `diff` | Completion edits, diagnostic ranges and diffs |
| `snippets`, `snippets/{active,elaborate,parser,render}` | `snippets`, `snippets/{active,elaborate,parser,render}` | Snippet syntax, expansion, rendering and tab stops |
| `uri` | `src/lsp/lib`, `src/stdx/path` | File URI escaping, decoding and local paths |
| `lib`, `macros`, `rope_reader` | Imports, helper functions and UTF-8 slices at call sites | Rust crate wiring and Ropey reader adapters have no separate runtime modules |
| `test` | `helix_vectors`, `unicode_tests`, `src/test_core*`, `tests/helix.py` | Translated unit vectors, regression tests and editor-level fixtures |

See [the terminal guide](terminal.md) for grammar setup and [the services guide](services.md) for protocol and snippet coverage. The [porting guide](porting.md) covers the other crates and how to regenerate tables.

## Compatibility boundaries

The query engine uses installed Tree-sitter grammars through `syntax/bridge.c`. It selects a language layer for each position, including injected regions. Structural selection and bracket matching keep separate trees for host and embedded languages. The cursor caches complete trees for layers up to 64 KiB. For larger layers it requests ancestors and up to 64 siblings on each side, plus the first and last siblings. Selecting all siblings requests the complete list. The native bridge still limits the number of nodes it can return.

Cursors on one line share its boundaries, leading whitespace and comment leader. Line joins visit each line boundary once even if thousands of cursors request the same join. Consecutive blank rows form one deletion. The line and block comment commands make a decision over the full selection, then revisit the selected ranges to emit edits without retaining a table of lines. The command resolves the comment leader at the start of each selection’s first line, including injected languages. Tab insertion counts Unicode scalars between consecutive cursors. When one newline edit changes the bytes under another selection, Goose resolves their character offsets against the sequence of original and inserted spans. It clips positions past EOF to a valid gap. Some of these cases cause out-of-bounds assertions in a Rust debug build.

The `simple`, `tree-sitter` and `hybrid` indentation heuristics share the command code. Splits strictly inside the same syntax leaf and line can reuse the indentation result. The command keeps separate results for up to four hybrid baseline lines, keyed by byte position, syntax layer, tab width and indent width. When a built-in profile uses its default grammar and the parser is missing, structural commands can use lexical grouping and indentation can use nearby lines. Lexical matching has less context for macros, strings and embedded languages. With no parser for a custom profile, commands use plain text and simple indentation.

Native parser slots, injection layers, text objects, and highlight caches use the language profile’s numeric ID. Configuration reloads clear them before reusing IDs. The profile name selects query files and can include spaces or Unicode. Only the resolved grammar name is used to construct the shared library path and exported parser symbol.

Counted character, word and paragraph motions scan in cursor order. Overlapping word and paragraph motions share the first and last boundary of the counted span. Each cursor retains its own anchor when it starts within a word. Overlapping searches share the previous result, replacing only the hits skipped by the next cursor. Searches for line endings use the active line index.

Cursors share word and paragraph boundaries when selecting text objects. In plain text, `mm` tracks each bracket type separately and enforces the fork’s 10,000-scalar scan limit per cursor. Explicit pair searches track the target nesting level in each direction. Closest-pair searches use a shared stack for overlapping searches in nested brackets. If bracket types cross, they check each candidate with the fork's mixed-bracket rules. A malformed input such as `)(a` can return the same byte for both delimiters at the start of the buffer. Selection preserves Helix’s direction in that case. Deleting or replacing the same byte twice reports an overlap error in Gooselix. The Rust debug build can panic while constructing that transaction.

A transaction records changes in original byte coordinates. Preparing an unordered batch uses a stable natural merge sort so insertions at the same gap preserve their order. A descending batch takes a single reversal. For multiple edits the editor moves untouched spans in place. It moves spans shifting left in document order and spans shifting right in reverse order. Gaps without a net shift stay in place. The transaction tests compare the result and inverse with independent out-of-place assembly over 32,768 deterministic edits.

Adjacent changes can become a single replacement. Cursor mapping counts the old and new Unicode scalars once, then advances the two byte offsets together if the counts match. Diagnostic boundaries reuse the first and last word offsets for the current edit. When endpoints arrive out of order, the mapper can rewind to a previous change and replay the insertion at its original gap. Tests include the fork’s Unicode word and sticky association cases, compact undo spans and 65,536 adjacent replacements.

Completion requests follow the Insert session and view that issued them. Moving the cursor or leaving Insert cancels a pending request, even when a mapped key returns to the original position or mode. Continued typing keeps the original cursor columns for each provider in its negotiated encoding. For multiple providers, the editor allows up to 100 ms to collect initial responses before publishing suggestions. Local word and path candidates can appear while a server is busy. Later results refresh the menu and retain the selected row when possible.

Snippet expansion reuses a rendered result at cursors with matching indentation and the same position relative to the first nonblank character. The renderer checks each line and choice before appending it, with a 4 MiB limit per expansion and a 100,000-step limit. Preview and acceptance also check the combined insertion, edits and tabstops across cursors. Acceptance reserves undo storage before changing the active snippet. A rejected completion leaves the text, directed selections and preceding undo step intact. The small-reserve tests in `tests/limits.py` distinguish document and undo limits at 120,000 and 115,000 cursors.

Fuzzy filtering uses a sparse score matrix for ASCII patterns up to 64 bytes when the reference matcher would run its optimal search. A mask for each character identifies the matching positions in the query. Processing those positions in descending order prevents the same character from matching twice. For each query position the scorer retains the latest adjacent match and the best score adjusted for its column. This lets it price a gap without visiting every skipped character. The menu runs the full traceback on visible rows to recover highlight positions. The tests compare the two paths on repeated letters, long gaps, path boundaries, CRLF and Unicode suffixes.

Case-insensitive sorting compares whole lowercase strings so a final Greek sigma depends on its surrounding letters. Snippet transforms use per-character lowercase instead. Equal sort keys retain selection order, including for a reverse sort. Increment and decrement write their output directly into the transaction. They track runs of underscores in the source and keep at most 128 significant digits in temporary storage. Date-only values step by days, while times and combined dates and times step by minutes.

The `*` and `Alt-*` commands deduplicate selected fragments using their range indices. Each entry tracks which leading and trailing word boundaries have already been emitted. The generated expression preserves selection order. The fork uses a randomized hash set, so alternatives that match at the same byte can have a different priority. Prompt history grows its byte storage and fragment list independently. When storage is fragmented the editor repacks the current session’s registers and leaves other sessions’ allocations intact.

Search uses a prioritized Thompson automaton with Unicode properties, captures, anchors, word boundaries and scoped flags. Nested classes, set operations and case folds compile to disjoint Unicode ranges with a bitmap for ASCII. Each union expands a property once and recognizes complementary pairs. Large patterns share bracketed classes when their source bytes and matching flags agree. A single repeated character, class or dot with optional anchors uses a sliding window. The scan can pause while moving either edge of a bounded window. Literal searches use Knuth–Morris–Pratt over bytes or case-folded Unicode scalars, including optional word boundaries. Literal alternatives with optional word boundaries share an Aho–Corasick prefix tree. The earliest start wins, with ties resolved by expression order. Literal capture groups store offsets into the matched bytes or folded scalar sequence. A capture surrounding an entire repeated atom or set of alternatives uses the matched span. A group inside a repeated atom records only its last occurrence and remains unset when the repeat count is zero. Fixed blocks of one predicate use scalar offsets across the full match. Other captures use the Thompson machine. For large programs it first locates the winning span and then replays from that starting point to extract captures. Both passes can pause at a deadline. The matcher periodically reclaims discarded capture histories while retaining prefixes shared by live threads. Search uses the document's EOL setting when supplied.

Backward search probes expanding windows for a single scalar or a literal that cannot overlap itself. It preserves enough overlap between windows to detect boundary-spanning matches. Other expressions keep the same forward alignment as Helix, including overlapping alternatives, nullable patterns and greedy repetitions. A ring holds up to 4,096 recent matches. Counted searches update just the overlapping selections. When a reverse search adds hits before all existing selections, it buffers the displaced ranges until the batch finishes or wraps. The viewport follows each hit, reusing the display geometry and cached line boundaries for adjacent hits. Large counts skip complete cycles only after the selection, primary index and viewport repeat on wrapping.

The editor checks a 10 MiB automaton size budget. It accounts for UTF-8 width and Unicode case-fold classes in the fork’s forward and reverse literal automata. For character classes it models both the forward compiler’s sparse UTF-8 transitions and the reverse compiler’s suffix sharing, using the larger 100 MiB budget for workspace searches. Compound patterns, parser errors and resource limits can still differ from Rust. The parser counts concatenation, alternatives, quantifiers and class unions toward the 250-level nesting limit. It reduces repetitions of assertions and empty groups to a single required or optional match. Capture groups share the program budget. Named groups use a hash index for duplicate checks and substitutions. The compiler stores up to 327,674 instructions, with the same bound on parsed nodes, class members and disjoint class ranges.

File pickers, directory explorers and workspace searches score large snapshots in time slices, checking for cancellation every 64 labels. Extending a query narrows the previous result and includes new rows from the walk. Extending a negative atom or replacing an unfinished query triggers a full rescore. Fully scored results are ranked by descending score, shorter grapheme length, then source order. Large result sets sort and merge in slices of up to 8,192 rows. The previous results stay visible while the picker ranks new items. Once the order is known, it formats through the selected row before yielding, so a deep selection may exceed the interval. Scores and highlight positions follow `nucleo-matcher` 0.3.1.

Open-document previews borrow the active or stored text for a single frame. They retain the document identity and revision to detect edits between frames. The jumplist picker keeps its labels and Unicode scalar offsets when reopened with `last_picker`. It resolves those offsets against the latest document revision before displaying or accepting a jump. It merges the ordered ranges of all jumps so it can count rows and scalar offsets in one pass through each document.

Workspace searches apply smart case to literal characters and class endpoints. They support byte-mode expressions alongside Unicode atoms, merge adjacent matching rows for multiline expressions, and decode BOM-marked UTF-16 across read boundaries. The disk reader streams complete lines for single-line expressions and retains an unfinished line across reads. Multiline expressions buffer the decoded file. Matching, row counting and validation can resume after the picker yields to process terminal events. Searches borrow open buffers without copying their text. If a workspace edit changes a document mid-scan, the picker drops the partial results for that file and scans its new revision. Binary detection uses a 64 KiB initial line buffer and 8 KiB UTF-16 transcode reads. Each worker retains its line buffer capacity after unusually long lines. Helix can spread files across several workers while Gooselix processes them sequentially, so a NUL in a later file may suppress a different set of preceding hits.

For unmarked documents with no charset override, the detector examines the initial 8,192-byte buffer with the same zero padding as Helix. ISO-2022-JP and UTF-8 validation come first. The remaining candidates use the language models, punctuation and capitalization rules, frequency bonuses and tie order from chardetng 1.0.0. Some encodings share the same short byte sequences, so the guessed label can depend on surrounding words. These heuristics apply when opening a document. Workspace search has its own decoder.

The ignore walker, EditorConfig, language detection and LSP globs each use their own globset options. These patterns operate on path bytes, so `?` matches one byte. Workspace trust uses a separate scalar-based dialect.

The language loader indexes file patterns by two bytes of a required literal. For a suffix, it checks the last two path bytes. For an interior literal, it scans the path once and visits each matching group once. Shorter patterns remain in a fallback list. The full matcher verifies each candidate, so a hash collision cannot select the wrong language. The longest matching pattern wins, with the last definition taking priority on a tie. Extension and shebang lookups follow if no pattern matched.

Grapheme data follows Unicode 17.0. Cell widths follow the editor's `unicode-width` 0.1.12 with Unicode 15.1 data. Hard wrapping uses the separate 0.2.0 scalar widths used by `textwrap` 0.16.2. They differ for 24 characters, including the soft hyphen and Khmer punctuation. The reflow algorithm retains the current candidates for the lowest-cost line. Two bitsets record the starting byte of each word and its best predecessor. Each sequence is nondecreasing, so setting bit `index + value` preserves duplicates and uses at most two bits per input byte plus a sentinel. A backward pass follows the winning choices, then a forward pass emits the lines. The regex tables use the fork's pinned `regex-syntax` 0.8.11 data. See `src/core/LICENSE.unicode` and `src/core/search/LICENSE.regex`.

## Verification

Run `make test` for the offline suite. It includes 518 translated Helix core vectors, 766 Unicode grapheme break vectors in both directions, 1,000 randomized edits checked against stateless line lookups, dedicated component tests and the upstream editor integration fixtures.

The offline suite includes 132,133 editor scenarios for incremental search, character and paragraph motions, repeating motions, interactive insertion, counted undo and redo across branches, dot replay with delimiters, deletion keys, newlines and tabs, recorded motions, register selection and replay, shifted key recordings, nested macro bindings, register consumption and undo boundaries across command sequences, next-key callbacks and prompts, text objects, matching brackets, line selection, copying, rotating and trimming selections, repeated pastes with mixed line endings, multicursor indentation, alignment, replacement, line-ending conversion, newlines and deletion, sorting and incrementing selections, reflow, case conversion, repeating a match, viewport positioning, selection filters, prompt history, selection searches, register insertion and prompt editing. Forty-seven additional Backspace inputs, including two mapped macros and 25 dot repeats, trigger a grapheme-boundary assertion in the pinned Rust debug build. Those cases check that Gooselix keeps valid cursor positions and selection order after flipping every selection twice. Run `python3 -B tests/core_prompt.py` for that suite alone or `python3 -B tests/core_prompt.py --reference ../helix` to compare each scenario with a Rust checkout.

Run `python3 -B tests/core_parity.py` for 260,725 deterministic comparisons. It checks digests of Helix's wrapped text, movement and selection ranges, text objects, comment transactions, pair edits, increments, casing, indentation detection, regex captures, overlapping literal alternatives, Unicode folds, nested character classes, bounded repetitions and regex size limits, and Nucleo scores and highlight positions for text, file paths and completion prefix matching. The case tests include all 1,112,063 non-NUL Unicode scalars, both alone and around Greek capital sigma. A sequence of 1,024 query changes and source updates checks the same ordered item IDs as the Nucleo worker. Long labels probe Nucleo’s optimal-to-greedy fallback for both ASCII and Unicode. The default run is offline and only builds the Goose tests.

To compare each case against a local Rust build, use `python3 -B tests/core_parity.py --reference-dir ../helix/target/debug/deps`. The directory must contain one compiled library each for `helix_core`, `nucleo`, `nucleo_matcher` and `unicode_segmentation`. Use the Rust compiler that built them. The optional adapters in `tests/core_reference.py` compile in a temporary directory.

Run `python3 -B tests/detect_encoding.py` for 78,099 checks of the encoding detector. These include all one- and two-byte inputs, text in Latin and non-Latin scripts, malformed sequences, Japanese escape sequences, CJK extension ranges and characters split at the 8,192-byte boundary. Use `--reference-dir ../helix/target/debug/deps` to compare directly with the locked `chardetng` library. The detector tables can be regenerated with `python3 -B scripts/port_chardetng.py ../helix /path/to/chardetng-1.0.0.crate` using the crate from a local Cargo cache.

Run `python3 -B tests/core_walk.py` for 122 directory-walker comparisons. Temporary workspaces cover nested repository roots, ancestor ignore files, XDG overrides, symlink cycles, archive filters, malformed ignore files and linked Git worktrees. Add `--reference-dir ../helix/target/debug/deps` to invoke the pinned `ignore` crate directly.

Run `python3 -B tests/editorconfig.py` after `make build/test_core_walk` to compare 9,530 paths across 953 pairs of nested EditorConfig files. The cases check inherited and unset values, root boundaries, invalid input, case folding, indentation, tab width, line endings, encoding, trimming, final newlines and maximum line length. Add `--reference-dir ../helix/target/debug/deps` to run the fork’s `EditorConfig::find` against the same directory trees.

Run `python3 -B tests/core_workspace.py` for 95,436 additional comparisons. They cover 17,000 multiline capture results, 15,311 workspace expressions and inputs, 13,525 encoded or malformed files, and 49,600 path decisions for ignore files, EditorConfig and language globs. Use `--reference-dir ../helix/target/debug/deps` to compare each response with the fork's pinned `helix_core`, `grep_regex`, `grep_searcher`, `ignore` and `serde_json` libraries.

Run `make test-grammars` to install the test grammars and run the native parser checks. To compare indentation on Helix's larger Rust corpus, supply a Helix checkout containing commit `af382768cdaf89ff547dbd8f644a1bddd90e7c8f` or an unpacked archive of that commit.

```sh
GOOSELIX_RUNTIME="$PWD/build/ts_check/runtime" python3 -B tests/core_indent.py ../helix
```

That test visits 18,752 source lines in 31 files. As in Helix's indentation suite, it excludes `health.rs`. The expected value defaults to the existing indentation. `tests/core_indent.txt` records the lines where the fork's `treesitter_indent_for_pos` returned a different width.

The split-line tests check the exact whitespace returned by both `tree-sitter` and `hybrid`. Run `make test-grammars-extended` first. The default command checks 5,464 results across 13 languages. The fixtures cover missing identifiers in empty Python interpolations and hidden zero-width siblings in TSX object types and Bash substitutions. They also include 1,260 splits on blank lines and Unicode whitespace in Rust, Go and Python multiline strings and Rust block comments. Adding `--repo` checks 42,408 more results from the pinned Rust corpus, including mid-line splits and nested macro injections. Use `--reference-dir` to compare each result directly with the Rust build.

```sh
python3 -B tests/core_newlines.py
python3 -B tests/core_newlines.py --repo ../helix --reference-dir ../helix/target/debug/deps
```

The structural tests cover 182,410 operations across 14 languages. They compare selection expansion, shrinking, sibling motion, bracket matching and text object movement, including nested injections. These tests also use the grammars from `make test-grammars-extended`.

```sh
python3 -B tests/core_syntax.py
python3 -B tests/core_syntax.py --reference-dir ../helix/target/debug/deps
```

The inspection tests compare 12,648 popup bodies produced by the editor's command dispatcher. They cover the four `:tree-sitter-*` commands, including syntax errors, embedded languages, anonymous nodes and a document larger than the branch threshold. The reference mode requires both `helix_core` and `helix_view` from the same build.

```sh
python3 -B tests/core_inspect.py
python3 -B tests/core_inspect.py --reference-dir ../helix/target/debug/deps
```

`Alt-o` stores the previous selection in the current pane. Splitting the same document copies this stack. `Alt-i` restores the latest selection if it fits within the current selection, even after editing or switching buffers. These entries keep character positions, so changing the UTF-8 width of earlier text has the same effect as in Helix. Closing the pane frees its entries independently of undo history.

Run the command comparisons after installing the extended grammar set. They exercise 1,200 word jumps, 3,400 syntax selections and movements, 1,536 repeated syntax motions, 3,072 expansion and shrink sequences, 1,024 interactive character commands, 3,800 language-aware edits and 6,144 comment and line-join sequences through the terminal key dispatcher. Each scenario compares buffer text, directed ranges, primary selection, mode and status with Helix. The optional `--reference` run compiles an integration adapter in a temporary copy of the Rust checkout.

```sh
python3 -B tests/core_editor.py
python3 -B tests/core_editor.py --reference ../helix
```

The full grammar build also runs 9,216 editing sessions with embedded languages and 4,736 cursor placements and commands in Rust macros, strings and comments. The suite compares text, selections and their direction, primary index, mode, language, buffer and view state, registers and status. An empty interpolation or a missing expression can produce a zero-width syntax node at the cursor. Gooselix distinguishes point lookups from a tree cursor seeking the first child that extends past that byte.

The same build checks 134,212 structural operations and 4,276 split-line results across the injection fixtures and 1,328 JSDoc inspection popups. If a later injection pattern includes a fenced code example, its priority can change the parser used for the entire comment. The tests inspect positions before, inside and after the example.

With the parsers from `make test-grammars-all`, run

```sh
python3 -B tests/grammar_editing.py
python3 -B tests/grammar_editing.py --reference ../helix
python3 -B tests/grammar_nodes.py --reference-dir ../helix/target/debug/deps
```

For a local microbenchmark, run

```sh
make build/test_core_bench
build/test_core_bench --
```

The benchmark first prepares 16,384 edits in ascending, descending and random order. It also alternates prepared inserts and inverse removals, first without indexing and then with index maintenance. It reports nanoseconds per operation and per lookup, including the total for 8,192 reverse search extensions. On a development x86-64 machine the indexed 8 MiB document took about 110 µs per edit at the start, 56 µs halfway through and 0.3 µs at EOF. Indexed lookups near EOF took less than 1 µs each. These timings exclude command dispatch, parsing, history and rendering. Edits that change byte length must still move the suffix of the contiguous buffer. Large documents with edits near the beginning are the main case where a rope or piece tree can reduce copying.
