# Language servers, debugging, Git and local reviews

Run `build/gx` in a terminal to use language servers and debug adapters. goose-helix starts the executables listed in [languages.toml](../languages.toml) when available on `PATH`. Install the servers and debuggers for the languages you use separately. Headless key replay can exercise Git and local completion, but it does not wait for background protocol replies.

## Configuration

The compiled defaults come from [mewhhaha/helix at a4148d28](https://github.com/mewhhaha/helix/tree/a4148d280a6f63b36356db23088f70e09a43a406). The registry includes 202 language-server definitions and debugger defaults for nine languages. User settings come from `$XDG_CONFIG_HOME/helix/languages.toml` and `$XDG_CONFIG_HOME/goose-helix/languages.toml`, falling back to `~/.config` for the config directory. Project-local `.helix/languages.toml` requires workspace trust. Each open file uses its own containing workspace, including files in another split. The `servers` level permits user-defined servers and debugger commands while leaving untrusted project configuration disabled. With `level = "none"`, explicitly trusted projects can still run their servers. Excluded workspaces stay disabled.

For example, this configuration sends Python diagnostics to one server while retaining navigation and completion from another.

```toml
[[language]]
name = "python"
language-servers = [
  { name = "ruff", only-features = ["diagnostics", "code-action"] },
  { name = "pylsp", except-features = ["diagnostics"] },
]

[language-server.pylsp]
command = "pylsp"
timeout = 20
environment = { PYTHONUTF8 = "1" }
required-root-patterns = ["pyproject.toml", "setup.py"]
```

`required-root-patterns` starts that server only if a name at the selected root matches. In a monorepo, set `workspace-lsp-roots` under `[editor]` to a list of workspace-relative directories to limit the upward marker search. An entry on a language in `languages.toml` replaces that editor list.

The root search starts at the file’s parent. It chooses the outermost
directory with a matching marker, stopping at the first configured
ancestor or the editor workspace. Patterns match individual filenames,
including dangling symlinks and names with embedded line breaks.
Without a match, the process runs from the workspace. Its `rootUri`
is null for a document outside the workspace or when the editor only
has a fallback working directory and no manual boundary applies.
A server supplied by a separately trusted project uses that project
as its workspace.

`tests/lsp_roots.py` checks 8,996 combinations of file locations, glob
patterns and configured ancestors. Pass `--reference-dir ../helix/target/debug/deps`
to compare with `helix_lsp::find_lsp_workspace`. Run
`python3 -B tests/services/initialize_roots.py --reference ../helix/target/debug/hx`
to check the actual working directory, initialization parameters and
document URI in 30 interactive sessions per editor.

Editor LSP settings are read from `config.toml`. For example, these settings enable symbol highlighting and cap the display width of inlay hints.

```toml
[editor]
completion-replace = false
preview-completion-insert = true

[editor.lsp]
auto-document-highlight = true
display-inlay-hints = true
inlay-hints-length-limit = 32
auto-signature-help = true
display-signature-help-docs = true
snippets = true
goto-reference-include-declaration = false
```

Language entries in `languages.toml` can override path and word completion and request code actions before formatting a save.

```toml
[[language]]
name = "go"
word-completion = { enable = true, trigger-length = 5 }
path-completion = true
auto-format = true
code-actions-on-save = ["source.organizeImports"]
```

Use `Space G l` to select a debugger template. The editor prompts for each parameter in order, with defaults and filename or directory completion when configured. `:debug-start` and `:debug-remote` also accept template names followed by arguments.

Debug adapters can request an external terminal when `[editor.terminal]` contains an installed `command` and its `args`. goose-helix passes the configured arguments followed by the adapter’s literal argument list. Without a configured terminal the debugger advertises that the feature is unavailable.

A session can override a server executable with `GOOSE_HELIX_LSP` or `GOOSE_HELIX_DAP`. These variables take an executable path or name. An empty `GOOSE_HELIX_LSP` disables automatic language-server startup.

## What runs in the editor

| Area | Source | Behavior |
| --- | --- | --- |
| Event loop | [event](../src/event), [transport](../src/lsp/transport.goose) | Nonblocking reads and writes, partial frames, cancellation, timeouts, revision checks, debounced updates and redraw requests |
| LSP | [lsp](../src/lsp), [lsp_types](../src/lsp_types) | Full and incremental synchronization across open documents, UTF-8/16/32 offsets, multiple providers, definitions, declarations, implementations, type definitions, references, highlights, symbol pickers, hover, signature help, document links, rename, code actions, formatting and workspace commands |
| Diagnostics | [diagnostics](../src/lsp/diagnostics.goose), [decorations](../src/lsp/decorations.goose) | Push and pull diagnostics, picker and motions, diagnostic yank, automatic symbol highlighting, inlay hints and document colors |
| Completion | [completion](../src/lsp/completion.goose), [snippets](../src/core/snippets) | Server items and resolution, word and path candidates, multi-cursor edits, nested placeholders, choice metadata, variable defaults, transforms and tabstops |
| Save | [save](../src/lsp/save.goose), [files](../src/view/files.goose) | Ordered code actions, action resolution, configured external formatter or LSP formatting, write flags |
| Workspace edits | [edits](../src/lsp/edits.goose), [result](../src/lsp/result.goose) | Versioned text changes, multiple files, resource operations, deferred command dispatch and server acknowledgments |
| DAP | [dap](../src/dap), [dap_types](../src/dap_types) | Stdio and TCP startup, launch and attach templates, child sessions, breakpoints, conditions, logpoints, stack and thread pickers, scoped variable display, evaluation, stepping, pause, restart and termination |
| Git | [vcs](../src/vcs), [git](../src/git), [diff](../src/core/diff.goose) | Branch and changed-file status, committed-file comparisons, gutter hunks, change motions and text objects, undoable hunk reset |

Each open buffer keeps its server association and revision across focus changes. Switching files flushes pending changes and keeps unsaved text available for workspace edits, diagnostics and navigation. Closing a buffer sends `didClose`. The client reuses a running server with the same name and workspace root. Servers that support multiple workspace folders share a process across roots and receive folder change notifications when requested. A file without a project root uses the working directory for startup and an empty initial folder list.

The [language server registry](../src/lsp/connections.goose) and [debugger registry](../src/dap/client.goose) grow on demand and reuse disconnected slots. Opening another language leaves existing sessions running. Each transport has separate queues. [Storage pools](../src/lsp/storage.goose) keep protocol buffers, client settings and debugger data in sparse Wasm stacks shared across sessions.

The [JSON tree](../src/stdx/json_tree.goose) shared by the server protocols and review files distinguishes signed integers, unsigned values above the signed limit and floating-point values. It can return nested server metadata with IDs through 18,446,744,073,709,551,615 without rounding. The immediate and incremental decoders share the same number conversion.

During interactive editing, the [incoming decoder](../src/lsp/incoming.goose) processes LSP packets of 64 KiB or more over multiple turns of the main loop. Each turn targets 2.5 ms of parsing and diagnostic preparation. The editor keeps the original packet at the head of its connection until dispatch. Synchronous commands can reuse that packet, and small responses from other servers can still run. A disconnect releases the decoder. The decoder handles a string in 32 KiB steps and keeps escaped UTF-16 pairs together. Preparing picker labels and copying raw diagnostic reports into shared storage also yield between chunks. An individual value, replacing a report in place when storage is tight, or applying edits can still take longer than one turn.

[Ready diagnostic batches](../src/term/application/diagnostic_batch.goose) keep the last push for each server, URI and optional version in arrival order. Empty reports can clear earlier ones. Requests, responses, unrelated notifications and malformed entries end a run. A batch includes up to 64 messages from one connection. It examines up to 64 KiB of complete frames already buffered behind the first one, which can itself be larger. A synchronous command can still take over the original unread messages.

[Diagnostic publication](../src/lsp/bulk_diagnostics.goose) also runs in bounded turns when a short update replaces a large report. [Persistent sources](../src/lsp/persistent.goose) like `rustc` and `clippy` keep their locally mapped ranges until a diagnostic from that source changes. A second decoder reads one previous entry at a time when the raw arrays differ. It can pause inside an item while the new packet remains available. The client matches entries with equal severity and start positions in their original order, then sorts and merges the mapped entries with other providers. A document edit during the merge restarts affected work. Counts, picker data and visible ranges change together.

Each [metadata comparison](../src/lsp/report_values.goose) can pause within an array, a string, a list of related locations or a nested object. It compares arrays in order and objects by key, keeping the final occurrence of repeated keys. The comparison retains only node indices. A canceled or superseded report can release its decoder buffers immediately.

Large completion lists, reference results and symbol trees are [prepared in slices](../src/lsp/projected.goose). The decoder validates every item and keeps only the fields needed for sorting, filtering and display in the JSON tree. The completion cache preserves the original item bytes for `completionItem/resolve`, so selecting one candidate can recover its text edits, command and opaque data without expanding those fields for every other candidate. Each provider's items are sorted once by `sortText`, keeping equal keys in wire order. The client copies the pending list to its [final storage](../src/lsp/option_storage.goose) in bounded chunks and publishes it as a unit. Typing during that copy restarts scoring with the new prefix and keeps the sorted items. Typing more characters refilters the previous matches. For a large list with few matches, each provider keeps the surviving indices in its original sorted order. Shortening the prefix searches all cached options again.

When 4,096 or more matches remain, the menu keeps their ranked indices and formats up to ten rows at a time. Scrolling, documentation, preview and acceptance all use the same indices. Each provider counts label and kind widths while preparing its items, including hidden options. Resolving one item adjusts its two counts and leaves other rows alone. Widths beyond the popup's 120-cell limit share the final bucket.

[Insert-mode path completion](../src/lsp/path.goose) reads directory entries once per request. In the terminal, a [worker](../src/lsp/path_worker.goose) reads filenames and permissions while the editor handles input. The directory scan starts alongside language server requests. The first results wait up to 100 ms for other providers. Later replies can join the visible menu. Typing more of the filename updates the filter on the same scan. Closing the menu or leaving Insert mode cancels it. Only a complete snapshot joins the menu. Scripted input and systems without an available worker run the same scan synchronously. Ties follow filesystem order. The filter starts at the last word of the path, while accepting an item replaces the whole filename. The menu shows control characters as spaces and inserts the original UTF-8 bytes. As in Helix, names that cannot be decoded as UTF-8 are skipped here. The [file picker](../tests/picker_paths.py) can still open them.

The path menu remembers up to eight recent filters from one directory scan, with up to 8 MiB of match data. Each record stores the original directory indices and raw scores. This lets backspace and late provider responses reuse results while still ranking them alongside the latest server and word suggestions. Extending a prefix checks only its earlier matches when available. An ASCII letter check skips impossible matches before fuzzy scoring. Unicode labels still use the full matcher. Starting a new directory scan clears these records.

For multiple cursors the client tracks each cursor's original and current column in every provider's negotiated encoding. If a cursor changes lines or the selection count changes, it discards the filter update before moving any of the cached ranges. When several servers answer, the picker combines prepared rows and completion options in provider order, even when replies arrive in the opposite order. Canceling a group releases its cached results.

On shutdown the editor queues `shutdown` and `exit` in order for every language server without waiting for individual replies. Debug adapters receive nothing, as in Helix: a stdio adapter is stopped, and one reached over TCP ends when its connection closes. A shared one-second deadline caps blocked writes. As each endpoint's queue drains, the editor closes its input and continues reading late output. When all writes complete, it allows up to 250 ms within that deadline for language servers to finish earlier work, or 80 ms when only debug adapters are open. The process manager reaps remaining children together.

When a server requests full-document synchronization, goose-helix retains one pending snapshot per URI between ordinary messages. Switching focus can update a different document in the same batch. Requests, opens, saves and closes preserve their order. The transport escapes snapshot text in 32 KiB chunks as the connection drains. `didOpen`, `didSave` and whole-range incremental replacements use the same streaming path for large documents. Providers can share an immutable snapshot for the same editor revision at 64 KiB or larger. The transport counts escapes for `Content-Length` in bounded passes and caches that count with the snapshot. It resumes unfinished work between terminal events. The main loop waits for the terminal, the servers and the debuggers together, so an answer is read as soon as it arrives, and a full pipe is written to again once the server has read from it. Canceling a queued request releases its payload immediately. A partly sent request finishes its frame before the cancellation goes out.

The editor records transaction boundaries for incremental synchronization. Each edit starts at its position in the updated snapshot and spans the removed text in the server's negotiated encoding. For multi-cursor edits, this leaves unchanged text between selections out of the protocol messages. Diagnostics, inlay hints, links, colors and snippets use the same verified ranges when available. The client takes an edit from its recorded changes and the text that they removed, so the cost depends on the size of the edit rather than the size of the document. A single inserted range of at least 64 KiB streams in chunks at its original protocol location, including after undo or redo. The editor records the steps of an edit only for a document with diagnostics, links, colors, hints or highlights. If the changes before a sync exceed the limits or split a CRLF, the client derives them from the two snapshots. A server that missed an edit receives the whole text. A frame beyond the 64 MiB protocol limit or a connection that would exhaust the configured Wasm storage is closed. Other connections and editor buffers remain open.

Counted undo, redo, `:earlier` and `:later` follow the fork’s `Document::apply_history_steps`. Each intermediate edit updates the document index and view anchors. The [service buffer](../src/lsp/buffer.goose) combines ranges across the intermediate revisions and sends a single change notification for the command. The message preserves unchanged text between disjoint selections.

The [composition checks](../tests/history_changes.py) compare 28,805 states in 4,099 sequences with `helix_core::ChangeSet::compose`. The [live history tests](../tests/services/history_steps.py) check all 51 notifications in 12 terminal sessions using UTF-8, UTF-16 and UTF-32 positions. They compare each transmitted range, replacement string and resulting document, including a branch reached through chronological history.

Revoking trust closes affected documents before any pending text changes are sent. If another workspace shares the server, only the revoked workspace leaves its folder list. A trusted local `.helix/languages.toml` keeps its processes separate from workspaces with different configuration files.

The editor keeps the loaded language settings for server restarts, save
hooks and debugger launches. After editing `languages.toml`, run
`:config-reload` to pick up the changes. A workspace with a changed
explicit trust record needs a new grant before it can supply project
commands. The [workspace tests](../tests/workspace_sessions.py) compare
server selection and debugger templates with Helix on both sides of
a refresh.

As in Helix, a refresh applies the order, names and feature lists of the
servers to the open documents, but it never starts, stops or initializes a
server. That also holds for `lsp.enable`, `lsp.snippets` and
`workspace-lsp-roots`: they apply to documents that are opened later, after
`:set-language` and after `:lsp-restart`. `:cd` leaves open documents with
their servers. `:set-language` opens or closes the document only on the
servers that join or leave it. A document whose server exits keeps it, and
every request fails until the document gets another server by the same means.

Use `:lsp-stop name` to stop all instances of that provider, including those for other roots. This also suppresses automatic startup for newly opened files. `:lsp-restart name` allows startup again and reopens associated files with their current contents. The command checks all names before it stops a running server. Restarting a named provider reports a missing executable. Restarting the full configured list skips unavailable programs.

Tab completion preserves tabs and line breaks in provider names and workspace commands. A command or provider name can also contain a NUL byte. An explicit `:lsp-restart ''` targets a provider whose name is empty. The prompt tracks each option's byte range through matching, quoting and insertion.

Quote a provider name that contains spaces, as in `:lsp-restart 'test server'`. A workspace command takes one command name followed by a stream of JSON arguments. For example, `:lsp-workspace-command 'run fix' true [1, 2]` passes a boolean and an array. With no arguments after the name the request includes an empty argument list. Run `python3 -B tests/services/workspace_commands.py --reference ../helix/target/debug/hx` to compare the terminal messages and the requests received by a test server.

The JSON stream reader used by `:toggle` and `:lsp-workspace-command` preserves each argument's type, keeps the final occurrence of duplicate object keys and reports errors relative to the whole argument stream. A syntax error stops the request before the server sees any of the arguments. The ordinary suite checks 14,846 inputs. Run `python3 -B tests/lsp_arguments.py --extended --reference-dir ../helix/target/debug/deps` for those inputs and 98,061 more comparisons with the fork's `serde_json` library.

A server's [work progress](../src/lsp/progress.goose) drives the statusline spinner for its open documents. Concurrent tasks on one provider share the spinner until its final task ends. Enable `editor.lsp.display-progress-messages` to see the server name, percentage, task title and current message. Finishing without a message clears the status line. Finishing the last task also refreshes pull diagnostics for that provider.

The [progress comparison](../tests/lsp_progress.py) covers 7,278 messages from two servers. It checks creation replies, token counts, spinner state, diagnostic refreshes and exact status text. Invalid notifications leave the last valid task intact. A malformed creation request returns a parse error. Pass `--helix ../helix --reference-dir ../helix/target/debug/deps` to run the fork's status handler with `LspProgressMap`.

The [pull diagnostic scheduler](../src/lsp/pull.goose) keeps a result ID per server and open document. It requests diagnostics on open, debounces edits for 250 milliseconds and refreshes all associated files after one second when the server declares inter-file dependencies. A server can request an immediate workspace refresh. Responses to canceled or superseded requests are ignored.

The [diagnostic store](../src/lsp/reports.goose) keeps the original server reports available for both pickers, even for files that are closed. For open files it maps positions through edits, shifts their line numbers by the lines that an edit adds or removes, and applies the language’s `diagnostic-severity` threshold to the document, including gutter marks and motions. The [entries of a file](../src/core/diagnostic.goose) are in order of position. An edit maps the ones close to it and notes the distance that the later ones have moved. Motions and drawing find their place by binary search. A repeated report from a source in `persistent-diagnostic-sources` keeps those mapped positions until that source’s diagnostics change. The defaults include `rustc` and `clippy` for Rust and `haxe` for Haxe.

`:yank-diagnostic` copies messages overlapping the primary selection to the clipboard (`+`), regardless of the default yank register. Use `:yank-diagnostic a` to write to register `a`. Each message is a separate value, including empty and multiline messages. Pasting distributes them across selections. The [terminal test](../tests/services/yank_diagnostic.py) checks status messages, clipboard contents and saved files. To run it against both editors, use `python3 -B tests/services/yank_diagnostic.py --reference ../helix/target/debug/hx`.

The file and workspace pickers share [rows prepared by each provider](../src/lsp/diagnostic_rows.goose). Each publication sorts its own rows and keeps the original positions, offset encoding and searchable message details. Opening a picker merges those rows by severity, file, position and server without decoding the reports again. The open menu owns its jump paths, so the selected item stays valid even if a server clears its report.

[Large push and pull reports](../src/lsp/bulk_diagnostics.goose) become visible only after all entries have been mapped. The editor checks long tag and related location lists in batches. A malformed push leaves the previous report intact. Code actions keep the recognized tags in their original order, including duplicates. An edit during preparation invalidates versioned reports and restarts unversioned ones on the new text. Long UTF-16 and UTF-32 lines use sparse checkpoints to avoid rescanning from the first character for each position. The same checkpoints convert edited byte ranges back to the protocol coordinates for a code action. Its diagnostic context preserves optional severity and source fields, recognized tag order and opaque data. The incremental reader retains the original JSON tokens for code and data, including nested values and large integer IDs, when replying with a code action. The renderer keeps totals for the whole document and prepares messages near the viewport and cursor. When inline diagnostics on other lines can affect scrolling, it keeps all messages.

Large lists of links, swatches and inlay hints use the same [sparse position cache](../src/lsp/position_cache.goose). The client [prepares each provider's results](../src/lsp/annotations.goose) between input polls, checking the document version and the requesting view again before display. A split can receive its results while another one has focus. A hint request for an area that has scrolled out of view is discarded.

[Document highlights](../src/lsp/document_highlight.goose) are stored separately for each split. The focused pane shows its last published ranges while a request for the new cursor is pending. Edits move both endpoints and remove ranges deleted from the document. An explicit reference selection uses the cursor's position at the time the reply arrives.

After editor input stops for the configured `idle-timeout`, each visible split requests [inlay hints](../src/lsp/inlay_hints.goose) from the first supporting server. The request covers the visible rows and an extra screen above and below. A cached reply can cover a small scroll, and returning to it cancels any pending request for a different area. The editor maps hint positions through edits until the new revision arrives.

[Document colors](../src/lsp/document_colors.goose) use every supporting server when either `display-color-swatches` or `display-color-values` is enabled. A split can show several swatches at the same position in configured server order. The first nonoverlapping range supplies the color of the text. Edits invalidate affected tokens immediately. A refreshed request follows after 250 milliseconds.

The active buffer uses UTF-8 byte offsets. Each server gets positions in its own negotiated encoding. A command that queries several servers keeps the provider ID with each result so selection, resolution and additional edits use the correct server. Editor updates go through [application handlers](../src/term/application/handlers.goose). Multi-file text edits retain one original and one final revision per file, including edits that revisit a file. The editor validates each original file and checks the combined document and undo history sizes before creating any files or applying changes. The user can inspect, undo and save the changes.

As in Helix, repeating a goto, hover, symbol, code action, rename or format command does not cancel the request before it. Each answer is used when it arrives. Edits made in the meantime drop a formatting result and make a rename fail. Only completion, signature help and the workspace symbol search replace their running request.

When several servers answer a hover request, the popup displays the first reply and names its provider. Use `Alt-n` and `Alt-p` to cycle through the replies. Entering insert mode and typing a signature trigger both schedule [signature help](../src/lsp/commands.goose) after 120 milliseconds. The same keys cycle overloads. A selection survives edits while the provider keeps suggesting the same index. A response without signatures closes the popup. Location pickers show a preview of the target and select the returned range with the cursor at its start.

A server can request `window/showDocument` to open a location, including a selection. The editor replies after opening the file. If a popup has focus and the server requests a background open, the selection follows the new buffer. External targets use the desktop opener in interactive sessions.

Use `gf` to follow [document links](../src/lsp/links.goose) across all selections. Each open document keeps its [highlighted link ranges](../src/lsp/link_cache.goose) mapped through edits until the server refreshes them. goose-helix opens distinct known targets in selection order and requests missing targets in the background. The resolved links open in request order, including when a previous link has already changed the active buffer. Selections without links use the editor's path and URL detection.

Use `Space s` for document symbols and `Space S` for workspace symbols. Search specific columns with a query such as `open %kind method %container File %path src`. The workspace picker starts empty and sends the name to the providers after 100 milliseconds of idle time. It applies the other filters locally and cancels older searches. A late reply cannot reopen a closed picker. The diagnostic pickers `Space d` and `Space D` support `%severity`, `%source`, `%code` and message text. Workspace pickers also have a `%path` column.

Without a symbol provider, goose-helix reads Tree-sitter [tags](../src/lsp/tags.goose) of the installed grammar. Without one it reports the same error as Helix. The syntax workspace picker accepts regular expressions of at least three bytes. It scans open buffers first, including unsaved edits, then searches files under the nearest workspace marker using the file picker’s ignore rules. Without a marker, a named buffer searches only open documents. Typing delays the scan by 275 milliseconds. Pasting and recalling the last accepted query with Enter start it immediately.

The [workspace search worker](../src/lsp/tags/worker.goose) uses the file picker’s depth, hidden-file, ignore and symlink settings. It reads disk candidates with the global search matcher, including UTF-16 BOM detection. With smart case enabled, an uppercase literal makes the disk prefilter case sensitive. The name filter within a matching file and in open buffers remains case insensitive, matching the fork’s separate regex builders. Anchors and word boundaries see the text around the name.

The worker [caches parsed definitions](../src/lsp/tags/cache.goose) across queries. A change to a file’s identity, size or modification time invalidates its entry. Typing a new query cancels stale scans and pending parser I/O. Closing the picker releases its worker and parsers. If the editor cannot start a worker, it resumes the same walk locally between files.

To show workspace-wide counts, put `"workspace-diagnostics"` in the statusline layout. Counts include closed files and all reported severities. The `workspace-diagnostics` array under `[editor.statusline]` controls which severities are shown.

Use `Space a` for code actions. The [action menu](../src/lsp/action.goose) combines responses from all supporting servers, omits disabled actions and ranks quick fixes ahead of refactorings. Within a category it prioritizes actions associated with diagnostics, then preferred actions. If the server cannot resolve an incomplete action, goose-helix tries the original edit or command. Put `"code-action-hint"` in a gutter or statusline layout to show an indicator for available actions. The [hint handler](../src/lsp/action_hint.goose) waits 200 milliseconds after the cursor of a split moves or the diagnostics of its document change, and ignores canceled requests.

Word completion builds a shared [word index](../src/lsp/word_index.goose) on first use and updates regions around each edit as buffers change. Each region includes up to 50 extra Unicode scalars on either side, rounded out to grapheme boundaries. A long cluster that spans this padding triggers a scan of 4 KiB on either side of the edit. A word stays available until its final occurrence disappears from an enabled buffer. This includes unnamed scratch buffers, even when they are hidden. The first save gives that buffer a file URI and preserves its dictionary entries and pending edits. The index searches with smart case before the menu applies its case-insensitive prefix preference. It reuses candidate lists of up to 32,768 entries and 2 MiB for repeated queries and ASCII refinements. Adding or removing a word invalidates the list. Equal scores use occurrence count and then spelling to keep the menu stable across launches. The index stores label offsets, occurrence counts and collision links in compact arrays. It reuses equal-length slots directly and packs the live labels together when space runs low. Like the fork, the menu offers every match, up to the best 65,536. In the terminal, [dictionary workers](../src/lsp/word_worker.goose) build and search the index outside the input loop when enabled buffers total at least 256 KiB. At 1 MiB, the editor can use up to four workers. It estimates the available CPUs from Linux scheduler affinity and the cgroup-v2 root quota and uses half of the count left after reserving one CPU for the editor. Each worker reads the snapshots and owns the words assigned to it by hash. All occurrences of a word go to the same worker. The editor merges their sorted pages. A word that misses the page of its own partition would also miss the merged one.

In the terminal, the [word index waits](../src/lsp/word_pending.goose) for one second without edits before publishing small changes. This also applies when the first lookup arrives during typing. A first change that adds and removes more than 1,000 Unicode scalars in total is visible immediately. Once a buffer has pending edits, larger changes to that buffer also restart the timer. Closing a buffer removes its words immediately. The delayed windows have a shared budget of 8,192 records and 2 MiB. An edit that exceeds either bound publishes that buffer immediately. Headless edits are synchronous.

Workers receive edits in order, cancel obsolete lookups and return only the latest requested pages. Typing filters those labels immediately. If they filled the menu, the workers also search the full dictionary again. Closing a large document, losing a worker or exceeding the update queue invalidates the index. The next lookup rebuilds it from open buffers. Headless requests and smaller dictionaries use the same matcher in the editor process.

When ranking a single fuzzy pattern, the matcher keeps a 64-entry cache of character properties for non-ASCII labels. It recomputes grapheme boundaries for each label. Combining marks, emoji sequences, Indic conjuncts and CRLF therefore keep their original positions. Changing the query clears the cache.

The menu remembers up to 64 bytes of one prefix that reached the maximum score for the current query. An identical prefix can reuse the score when the match survives Nucleo’s second case-folding pass. For a one-character query the cache includes the first scalar of the next grapheme to preserve the exact-match bonus on shorter labels. A Unicode query needs a non-ASCII grapheme base in the prefix. Attached marks on ASCII bases may switch the label to byte scoring, so those prefixes use the full matcher. Pickers continue to compute the full label length for tie breaking.

Run `make bench-completions` to measure ranking of 50,000 cached server options for each of 40 queries. The four lists use ASCII names, accented Latin and Greek names, Japanese identifiers, and a mixture of naming conventions. The timer excludes server transport and decoding. It reports the fastest of three runs following one warm-up, in microseconds. The test compares every ranked index with the full traceback scorer and a comparison sort.

Run `make bench-words` to compare serial and two-worker scoring of 150,000 distinct labels. `GOOSE_HELIX_BENCH_WORKERS=4 make bench-words` requests four workers. This local benchmark times each query and checks every returned page against the serial results.

Entering Insert mode and typing both [request completion](../src/term/handlers/completion.goose). A word needs `completion-trigger-len` letters before the cursor and waits for `completion-timeout`. The start of the document satisfies any length. A server's trigger character and `/` ask after 5 milliseconds. Deleting letters keeps a waiting request unless the cursor moves before the text that caused it.

In insert mode, `Ctrl-x` requests completion explicitly and leaves an open menu alone. Selecting a candidate previews its insertion. The [resolution handler](../src/lsp/resolve.goose) waits 150 milliseconds before requesting details, skips intermediate candidates during rapid movement and reuses an in-flight request on acceptance. An item with non-empty documentation, detail and additional edits already has all three fields. A later `completionItem/resolve` reply can update the menu and documentation while preserving that preview. Selecting the item again refreshes the preview, and accepting it uses the resolved edit. Continue typing or press Backspace to filter an unselected menu. Deleting forward keeps it open. The [completion filter](../src/lsp/filter.goose) reuses complete lists, asks providers for updated incomplete lists and maps edits through the text typed since each response. File suggestions replace matching prefixes in the same directory as the primary cursor. Their documentation shows the file type, permissions and path.

Use `Ctrl-n` and `Ctrl-p` to navigate and Enter to accept a selected candidate. A selected item can request documentation from the server. Accepting it with Enter, typing or leaving insert mode waits for an outstanding resolution, up to the server's `timeout`. If the server times out or returns an error, the editor inserts the original candidate. Use `Ctrl-c` to dismiss it. Preview edits use the same insertion ranges and snippet expansion as acceptance, without changing history or sending text updates. The statusline shows `[+]` meanwhile. An item with a `textEdit` replaces the same text around every cursor. Without one, each cursor completes its own word. One malformed item drops the list of its server.

The first occurrence of a tabstop controls later mirrors, even when it is a bare `$1`. Editor completions leave variable names unresolved, so `${TM_FILENAME:fallback}` inserts `fallback`. Custom renderers can opt into path and cursor variables with `snippet::Context.resolve_variables`. Tabs in multiline defaults align with the enclosing indentation. Malformed markers become literal text while later tabstops remain usable.

With Smart Tab enabled, Tab moves between placeholders when at least one cursor follows non-whitespace on its line. Otherwise it inserts indentation. To step explicitly, bind `goto_next_tabstop` and `goto_prev_tabstop` under `[keys.insert]`. Moving any selection outside the inserted snippet, stepping back from the first placeholder or reaching the final stop ends navigation. Choice placeholders preserve the available values in the parsed snippet and act as ordinary tabstops in the editor.

When a server requests a choice with `window/showMessageRequest`, Enter sends the selected action to the server. Escape and `Ctrl-c` cancel the dialog. An unrelated key cancels the dialog and continues to the editor. A newer question covers the older ones and any picker or prompt. Those stay open below it.

An edit, a move to another split or a switch to another document does not invalidate the answer to an interactive command. Only completion items need the text they were requested for. A malformed entry fails the whole answer and a failed request shows the server's error, as in Helix.

### Saving and workspace edits

Language server settings under `[language-server.<name>.config.format]` apply to `=`, `:format` and automatic formatting. The editor sends the current indentation defaults for `tabSize` and `insertSpaces` unless the table overrides them. As in Helix, one value outside the supported string, boolean and signed 32-bit integer types causes the entire table to be ignored.

For each configured save action, goose-helix asks an initialized provider for matching actions in the configured order. It sends each kind verbatim, including duplicates and empty strings. A returned action must have that kind or a sub-kind separated by a period. Standalone commands, disabled actions and actions with no kind are skipped. The editor resolves incomplete actions, applies their text edits, synchronizes affected buffers, then requests the next kind. Commands attached to save actions are skipped. When automatic formatting is enabled, a configured external formatter takes precedence over LSP formatting. Use `:write --no-code-actions` to skip code actions or `:write --no-format` to skip formatting. Each request uses the server's own `timeout`, 20 seconds by default. As in Helix, a request for save actions that fails, times out or has a malformed answer abandons the write and shows the error. The document stays modified. If resolving an action or LSP formatting fails, the editor skips that step and still writes the file. A missing provider adds no wait.

`svc::save_available` checks whether a document has eligible work. `svc::begin_save` starts the sequence. Calling `svc::save_step(false)` between event-loop iterations keeps unrelated protocol requests and keyboard input available. The response stays attached to its original document after a buffer switch. A newer revision invalidates stale edits. `svc::save_step()` can finish the same sequence synchronously before exit.

The editor checks `svc::has_workspace_edits()`, applies `svc::result` and calls `svc::edits_applied(ok)` before clearing the result. The same handoff handles server requests and interactive refactors. It delays the reply to `workspace/applyEdit` until the changed documents have been synchronized. A command supplied with an interactive code action runs after its edit, even if a change in that edit failed.

`svc::writing` records the subscribed language servers at write submission. Only servers requesting `includeText` require a copy of the UTF-8 snapshot. `svc::wrote` sends `didSave` on successful completion, using the original contents even if further edits have since arrived. Closing the document or revoking trust discards outstanding notices.

[Workspace edits](../src/view/workspace_edit.goose) are decoded as a whole and then applied one change at a time. Each change sees the disk and the documents as the previous one left them. The first failure ends the edit and keeps the changes before it, which is the `abort` handling announced during initialization. The reply contains the reason and the index of the failed change. A text edit opens its document if necessary, and is rejected if it names a version that an earlier change in the same request has already replaced.

Before a file is created, renamed or deleted, every server with a matching filter receives `workspace/willCreateFiles`, `workspace/willRenameFiles` or `workspace/willDeleteFiles` and has five seconds to answer. Its answer is a workspace edit like any other. It can include further file operations, which ask the servers in turn. A failed or malformed answer is logged and does not stop the operation. `:move` follows the same path.

File creation, renaming and deletion affect the filesystem immediately. Text edits stay in unsaved buffers. A directory rename remaps the paths of all open descendants, preserving document IDs, text, history and selections. Servers receive close and open notifications for moved documents, followed by one folder operation. Deleting a directory keeps its open documents available. Use `:w!` to recreate missing parent directories when saving. Compare the order of these messages with both editors using `python3 -B tests/services/workspace_edits.py --reference ../helix/target/debug/hx`.

### Debugging and Git

Starting a debugger checks the workspace of the active file. An explicit workspace exclusion takes precedence over implicit trust. With `workspace-trust.level = "none"`, a changed `.helix` directory invalidates the grant for debugging. Language servers may continue running. Review the changes before renewing the grant with `:workspace-trust`.

[Debugger command tests](../tests/dap_commands.py) cover endpoint bytes, ports, IPv6 scope IDs and pre-launch errors. Add `--rustc --reference /path/to/helix/hx` to compare directly with `std::net::SocketAddr` and both editors in a pseudo-terminal. These checks do not open network connections.

A debugger argument marked `filename` or `directory` in an advanced completion uses the physical path when the target exists. For other values, including missing files, Helix keeps the argument as entered. Template strings replace `{0}`, then `{1}` and so on. A replacement can introduce a later placeholder. A string that parses as an unsigned 64-bit integer becomes a JSON number. Object keys stay unchanged. Compare the [template cases](../tests/dap_templates.py) with the original Rust functions using `python3 -B tests/dap_templates.py --helix ../helix --reference-dir ../helix/target/debug/deps`.

A typed `:debug-start` or `:debug-remote` supersedes any adapter still initializing. It leaves an active target available until initialization succeeds. The template picker rejects overlapping launches. `Space G t` cancels a pending startup first. Use it again to terminate an active session.

For a listening adapter, supply a numeric IPv4 address or a bracketed IPv6 address and its port. For example, `:debug-remote [::1]:5678 attach` selects the `attach` template on IPv6 loopback. Scoped IPv6 addresses use a numeric interface index inside the brackets. As in Helix, `127.0.0.1` and `[::1]` select loopback. DNS names and `localhost` are rejected before the workspace trust decision. The language still needs a debugger template for a remote session.

TCP connections are nonblocking. For a spawned TCP adapter, every `{}` in `port-arg` expands to the same loopback port. Each literal space separates arguments, including empty ones. A spawned debugger has up to five seconds to start listening. goose-helix retries a refused connection during that interval and reports the child’s exit status if it quits early. An explicit `:debug-remote` address must already be listening. If it refuses the connection, the error appears immediately. Breakpoint edits during configuration are coalesced by source path. The debugger receives `configurationDone` after the latest request for every path has settled.

The [outgoing request tests](../tests/dap_packets.py) capture 6,528 complete DAP requests over 384 launch and attach sessions. They compare the sequence numbers, commands and arguments sent after initialization, including absent optional fields. Use `--reference-dir ../helix/target/debug/deps` to run a Helix client over in-memory pipes. goose-helix identifies itself by name during initialization and advertises child adapter support for TCP sessions.

Breakpoint IDs, lines and columns use the full unsigned 64-bit range. A new breakpoint appends to its source list. A change or removal applies to the first matching ID in each list. A changed event preserves a missing or null message and can replace it with an empty string. The editor validates the entire `setBreakpoints` reply before applying any entries. The [breakpoint suite](../tests/dap_breakpoints.py) checks seven source paths after each of 6,702 events and replies. Pass `--helix ../helix --reference-dir ../helix/target/debug/deps` to compare directly with the Rust handler.

Each adapter keeps its own [progress state](../src/dap/progress.goose). Starting a task again replaces all of its previous fields. An update preserves omitted fields and accepts an empty message. An end event uses the last message if it omits one, then removes the task. [The progress suite](../tests/dap_progress.py) checks status text and active task counts after 7,947 events, including 383 simultaneous tasks. Pass `--reference-dir ../helix/target/debug/deps` to compare directly with `helix_dap::Event` and `ProgressState`.

The debugger keeps stack frames for each stopped thread. `Space G s t` opens the thread picker and `Space G s f` lists stack frames. Both preview the corresponding source locations. Continuing a thread invalidates its frames. Late responses from earlier stops are ignored. Switching adapters invalidates outstanding variable and evaluation requests while preserving each adapter's stack. A background stop cannot take over the visible source location. When more than one thread can be paused, select a thread in the picker.

A stack-frame jump counts LF line endings and Unicode scalar columns. The end of the document is also a valid line offset. Both endpoints clamp to the final scalar and align to grapheme boundaries, retaining the selection direction. For the active document, the debugger can reuse the editor's line index when revisions match. Language-server coordinates have a separate line index that also recognizes standalone carriage returns. The [position tests](../tests/dap_positions.py) compare 41,664 source selections and frame IDs against the fork's jump code, with and without a cached line index.

Thread IDs use the full signed 64-bit range, including `-1`. Each adapter has a separate [thread state map](../src/dap/threads.goose). Threads stopped together share one copy of their stop reason. A unit test checks 16,384 threads, a 32 KiB reason and ID reuse across adapters. The [event suite](../tests/dap_threads.py) compares status messages, thread selection and seven thread states after each of 7,062 events, including exits with valid and invalid codes. Pass `--helix ../helix --reference-dir ../helix/target/debug/deps` to run the fork's event handlers on an in-memory Helix client. The test delivers thread lists immediately. The [background tests](../tests/services/background.py) cover delayed replies.

Use `Space G v` to show variables grouped by scope and `:debug-eval` to evaluate an expression in the current stack frame. Requesting variables again replaces the previous variables request. An evaluation on the same frame can still finish. Switching frames invalidates both requests. The editor discards stale replies before checking their contents and validates every stack frame before caching any of them. As in Helix, a refused request shows the body of the reply and not its `message`, and a malformed reply shows the error that serde would give. When an adapter ends by itself the editor says nothing: the session stays, and its requests fail.

The debugger fetches variables for up to four scopes concurrently and displays scopes in their original order. It sends every reference, including zero, and retains the heading of a scope whose variables request failed. The [variables suite](../tests/dap_variables.py) checks 1,274 popups and 8,641 requests, with each group of replies delivered in reverse order. Add `--helix ../helix --reference-dir ../helix/target/debug/deps` for a live comparison with the fork's debugger client. `Space G r` restarts the last launch or attach request with the same arguments when the adapter supports restart. A pending edit to a breakpoint follows its adapter ID if the debugger moves it and fails if that breakpoint disappears.

For Git, `]g` and `[g` jump to the next and previous change. Use `mig` or `mag` to select a change and `:diffget` to restore the committed text. This compares against `HEAD`, including when the staging area contains a third version. Restoring a change edits the buffer. Use `:write` to save it. Each open document keeps its own branch, baseline and changes across focus switches, so splits display independent gutters. Use `:reload` or `:reload-all` to refresh both the file and its Git baseline after an external change.

In interactive sessions, Git reads repository data in the background. After the edit debounce, goose-helix compares large documents in up to two copy-on-write child processes. Each child receives an isolated snapshot and sends bounded batches of hunks. The editor keeps the previous gutter until the entire new result is ready. A newer edit, a replaced baseline or a closed document cancels obsolete work. Suspending the editor reaps the children and schedules fresh comparisons on resume. An explicit hunk command waits for the comparison of its own file. A baseline that takes longer than a quarter of a second counts as not available yet.

Two [baseline workers](../src/vcs/baseline.goose) look up committed files with priority for the active document. Each lookup runs in its own forked child without a time limit. It reads the repository itself through the [Git library](../src/git/repository.goose) and starts no `git` process. Canceling a lookup kills the child together with any filter command that it started. The baseline uses the document's encoding. Built-in conversions handle line endings, `ident` and `working-tree-encoding`. External filters run when your own configuration defines them, or when the repository's does and you trust the workspace.

The Git library follows the `gix` crates that the fork pins. It reads loose objects, packs, multi-pack indexes, alternates, SHA-1 and SHA-256 repositories, references, linked worktrees and index versions 2 to 4. It never writes to a repository and checks every size and offset before use, so a damaged object only leaves the file without a baseline. Where `gix` and the Git command differ, the editor does what the fork does: a worktree that Git links with relative paths has no baseline, and replacement references apply only when a trusted `core.useReplaceRefs` turns them off. A touched file whose size is unchanged has to be hashed. For 100 MB this status takes 0.13 seconds instead of 0.27 on a 2.30 GHz Xeon, where the Git command takes 0.21 to 0.25.

The [Git library suite](../tests/services/git_store.py) builds repositories in all these formats, then compares objects, trees and indexes with Git and damaged zlib streams with zlib. It also flips bytes in packs and indexes and checks the branch and baseline of 163 files. Pass `--reference-dir ../helix/target/debug/deps` to compare these lookups with the fork's Git provider. The [second library suite](../tests/services/git_library.py) feeds generated configuration files with includes, ignore rules, attributes, macros, line-ending settings, encodings and filter commands to the Goose code and checks its answers against digests of what `gix` returned. With `--reference-dir` it runs `gix` as well.

The [Git conversion suite](../tests/services/git_filters.py) checks 15,640 combinations of raw blobs, attributes and line endings. The same `--reference-dir` option compares each result with the fork's Git provider under both trust levels. The cases include mixed-case and numeric `core.autocrlf` settings, mixed line endings, legacy encodings, incomplete UTF-8 and an empty encoding label.

`Space g` opens the changed-file picker immediately. Type a path or filter by `%staged` and `%unstaged` while the status job runs. Escape cancels the scan together with every filter command it started. A forked [status worker](../src/vcs/status_task.goose) does all the work, reads the repository itself and starts no `git` process. It has no time limit. The editor drains its results in bounded packets and publishes the rows once the scan ends. The [status provider](../src/vcs/status.goose) combines staged edits and worktree changes, including two successive renames shown as `old -> intermediate -> new`. The picker orders paths by component and lists staged-only rows last.

The [scan](../src/git/status.goose) follows `gix`. It compares the tree of HEAD with the index and the index with the [worktree](../src/git/worktree.goose), then walks [untracked files](../src/git/dirwalk.goose) and looks for moves. In a large repository [several processes](../src/git/scouts.goose) compare the files in the meantime. Like `gix` it honors `core.fileMode`, `core.symlinks`, `core.ignoreCase`, `core.checkStat`, `core.trustCtime`, `core.excludesFile`, `core.attributesFile` and `status.showUntrackedFiles`. A file whose size and times match the index is not read again. The scan never refreshes the index, so a file with new times and old contents is compared every time.

Files go through the [check-in conversions](../src/git/filter.goose) before they are compared. These decode `working-tree-encoding`, normalize CRLF and contract expanded `$Id: … $` strings on a single line. They honor `core.checkRoundtripEncoding`, which defaults to Shift_JIS. The [check-in conversion suite](../tests/services/git_clean.py) compares 21,168 combinations against the fork's pinned `gix` pipeline with the same `--reference-dir` option. External [filter drivers](../src/git/driver.goose) run in a trusted workspace only, both single commands and long-running processes. `gix` would also run those of your own configuration elsewhere.

When a scan fails, the picker reports the reason and keeps the staged rows, the untracked names and the changes that come before the failure in index order. The fork reads the index in parallel, so its rows depend on timing there. Failures include an invalid encoding, a failed round trip, a filter that exits with an error and a submodule that cannot be read. An unknown encoding in `core.checkRoundtripEncoding` prevents every comparison. Malformed Git configuration and a malformed `.gitmodules` show the message `no diff provider returns success` and no rows. Invalid settings for display, such as `diff.renameLimit = bad`, are ignored. For a filter command that quits before it reads its input, the text can differ from the fork's, which depends on timing.

A worktree file replaced by a symbolic link shows as modified. For an executable whose old size equals the length of the link text, the fork reads through the link and compares the target instead. The editor follows such a link only inside the worktree. If it cannot be read, the scan fails with the fork's message and keeps the independent staged rows. If it leads outside the worktree, the editor lists the file as modified without opening the target.

[Rename detection](../src/git/rewrites.goose) matches identical object IDs first, then compares lines using a 50% similarity threshold for up to 1,000 remaining candidate pairs. It visits additions in object ID order, pairs each with the first available deletion that meets the threshold and uses `diff.algorithm`. A move can match a regular file or a symlink with the same link text, but not an empty file. The [rename comparisons](../tests/services/rename_similarity.py) check 42,522 shared byte counts across the Myers, minimal and histogram algorithms and 1,044 blob names in both Git object formats. Pass `--reference-dir ../helix/target/debug/deps` to compare directly with `gix-imara-diff` 0.2.3. Editor hunks use the fork’s separate `imara-diff` version.

The [submodule reader](../src/git/gitmodules.goose) checks project paths against the gitlinks in the index. When `.gitmodules` is missing or a symlink, it uses the indexed blob, then the blob from HEAD. An empty file overrides both fallbacks. Only declared paths contribute submodule changes. The reader respects `submodule.<name>.ignore` in the project configuration and `.gitmodules`. As in `gix`, `diff.ignoreSubmodules` overrides both settings for all submodules in that repository. A submodule is dirty if its HEAD differs from the gitlink or if anything in it changed, including its own submodules. The picker shows it as one modified path. A regular file or symbolic link replacing a gitlink appears as untracked. Replacing a file or link with a repository reports the original path as deleted. If a gitlink, declared or not, contains an ordinary directory, its contents belong to the parent repository’s untracked files.

Line comparisons skip equal prefixes and suffixes before building the line dictionary, keeping them available for hunk placement. The dictionary stores line numbers from the smaller changed region and checks the original bytes on a hash match. They use the [Histogram algorithm](../src/core/diff.goose) with [Myers](../src/core/diff/myers.goose) for highly repetitive input. The [placement pass](../src/core/diff/postprocess.goose) merges adjacent edits where the unchanged lines permit it and ranks equivalent splits by indentation and blank lines. Character edits refine the changed lines after excluding equal prefixes and suffixes. A changed region larger than 16,384 combined characters becomes a single replacement, matching the fork. These algorithms follow imara-diff 0.2.0 by Pascal Kuthe under [Apache 2.0](../src/core/diff/LICENSE-APACHE).

## Local review threads

The source fork exposes reviews through `hx review`. [The Goose CLI](../src/term/review.goose) uses the same JSON sidecars and lock paths as the Rust implementation. For a tracked file on a branch based on `main`, try

```sh
build/gx review start src/main.goose --target main
build/gx review add src/main.goose --line 1 --body "Check this change."
build/gx review list src/main.goose
build/gx review status . --all
build/gx review clean . --dry-run
```

`start` records the target, merge base, current commit and content hashes. `add` rejects a stale snapshot. Lines and columns start at one. Columns count Unicode characters and an explicit end column is exclusive. Use `--side base` for removed lines. A new snapshot preserves thread IDs and anchors. `list` uses quote and context matching to relocate comments after edits. The other mutation commands are `reply`, `edit`, `resolve`, `reopen` and `remove`. Run `build/gx review --help` for their arguments.

If a Git working-tree conversion fails during `start` or `add --side base`, the command leaves the existing review intact. For malformed UTF-8 it reports the byte offset after Git's `ident` expansion and line-ending conversion. If the requested encoding cannot represent a character, the error identifies that character and the encoding.

Comments stay in `FILE.review.json`. Edits take an exclusive lock on `FILE.review.json.lock`, validate the session and atomically replace the sidecar. The [sidecar validator](../src/term/review/schema.goose) checks field names, value types, Unicode escapes and duplicate fields before a write. It handles legacy and current versions, including positional JSON arrays and the full unsigned 64-bit range for IDs. Legacy stores migrate on write. The [anchor matcher](../src/term/review/anchor.goose) finds overlapping quotes in one pass and uses surrounding context to disambiguate repeated text. The commands do not publish comments to GitHub.

## Checks and regeneration

Build with goose-to-wasm and wtime using the repository Makefile. The following tests use temporary directories, local processes and loopback sockets.

```sh
make build/gx build/test_services build/test_review build/test_snapshot
build/test_services --allow-files / --allow-env '*' --
python3 -B tests/dap_commands.py
make tests/services/integration.py
python3 -B tests/services/hunks.py
python3 -B tests/services/diagnostic_sources.py
python3 -B tests/services/language_commands.py --reference ../helix/target/debug/hx
python3 -B tests/services/completion_menu.py --reference ../helix/target/debug/hx
python3 -B tests/services/workspace_edits.py --reference ../helix/target/debug/hx
python3 -B tests/services/debug_sessions.py --reference ../helix/target/debug/hx
python3 -B tests/services/diagnostic_positions.py --reference ../helix/target/debug/hx
python3 -B tests/services/save_kinds.py --reference ../helix/target/debug/hx
python3 -B tests/services/snippets.py
python3 -B tests/services/editor.py
python3 -B tests/history_changes.py --reference-dir ../helix/target/debug/deps
python3 -B tests/services/history_steps.py --reference ../helix/target/debug/hx
python3 -B tests/services/transactions.py
python3 -B tests/services/bursts.py
python3 -B tests/services/review.py --editor build/gx
```

The four suites after the diagnostic sources run on [scripted peers](../tests/services/scripted.py). One script owns the terminal and every server or debugger connection, so it can answer requests late, out of order or incorrectly. With `--reference` the same expectations run on the Rust editor first.

To exercise transport streaming with a small Wasm stack, run the following loopback test. It sends a 3 MiB document that expands beyond 18 MiB when escaped, splits a UTF-8 scalar across two chunks and verifies cancellation after partial writes.

```sh
make BUILD=build/small STACK_RESERVE=16M MAX_PAGES=8388608 build/small/test_services
GOOSE_HELIX_TEST_SERVICES=build/small/test_services python3 -B tests/services/transport.py
```

The integration suite runs Git, two language servers with different offset encodings, multi-document edits and diagnostic refreshes across focus changes, concurrent formatting and save requests, deferred save notifications, workspace folder registration and trust revocation with shared or independent servers, a fragmented stdio debugger, an external terminal recorder, a child debugger and a spawned TCP adapter. The [transport tests](../tests/services/transport.py) check per-document ordering across 1,000 revisions, control and Unicode escapes at chunk boundaries, and cancellations before and during a large write. The [background debugger tests](../tests/services/background.py) cover pending TCP connects, startup cancellation before and after the initialize reply, breakpoint changes during configuration, delayed replies after a step, and an interrupted replacement of a stopped debugger. The [session stress test](../tests/services/sessions.py) holds 15 language servers and seven debug adapters open at once. It checks per-root isolation, seven providers on one document, process reuse, hung peers, child reaping and reclamation of all protocol storage after shutdown.

Set `GOOSE_HELIX_BURST_REPORT=1` when running `tests/services/bursts.py` to measure the slowest interactive command while receiving 8,000 diagnostics on a single line. The same fixture covers edits during a partial report, reordered persistent sources, a single changed Clippy entry among 8,000 diagnostics, ordered replies, resolving an item from a 4,096-entry list with nested data on a 16 MiB build, shutdown with incomplete input, and a 2 MiB save followed by another edit while the server is blocking writes.

The editor suite drives the actual editor over a pseudo-terminal, including foreground, background and external `showDocument` requests, multi-file rename, save ordering, workspace resource requests, changes to hidden buffers, overlapping debugger startup, cancellation and scoped variables, inlay requests during scrolling, multi-server color swatches, column filters, Git reloads in split views, asynchronous publication and reset across 24,000 changes, and worktree renames. The [transaction tests](../tests/services/transactions.py) replay incremental server updates in UTF-8, UTF-16 and UTF-32 across multi-cursor edits, history travel and split views where `:reload-all` shrinks a document with saved jump positions. The workspace tag tests cover matches beyond 1 MiB, file exclusions, disk changes between queries, parser cancellation and child cleanup. Installing the Rust grammar with `make test-grammars` enables the native grammar cases alongside the structural fallback. The optional real-server checks require `pylsp` from `python-lsp-server` on `PATH` and `debugpy` in the active Python environment.

```sh
python3 -B tests/services/pylsp.py
python3 -B tests/services/debugpy_loopback.py
```

The [Git status suite](../tests/services/status.py) checks 1,252 repository states, including staged and unstaged moves, unusual filenames, symlinks, line endings, encoding errors, disabled external drivers, conflicts, links in place of files, malformed settings and submodules with different ignore settings. It runs with the other service integrations and can also compare each result directly with the Rust provider. The optional `--moves` suite checks another 1,002 states before and after staging, including competing moves between several files, duplicate lines, edits at the similarity threshold, binary files and mixed line endings.

The [client request suite](../tests/lsp_client_requests.py) compares 4,106 server messages with the fork's typed request and notification parsers. It checks reply bodies, dialogs, status severity, registration counts and diagnostic refreshes. A malformed registration list fails before any member changes the watcher set. As in the pinned protocol, unregister requests use `unregisterations`. Pass `--reference-dir ../helix/target/debug/deps` to run the Rust comparison. goose-helix additionally advertises and handles `workspace/inlayHint/refresh`. A request to show an external document reaches the desktop opener only after the editor checks the URL.

The [file watcher suite](../tests/lsp_files.py) checks 2,366 groups of registrations and file operation filters on 46 paths. It compares file and directory matches and all three change kinds. Cases cover relative paths, ASCII case ranges, long and empty IDs, replacement and removal. A malformed registration leaves the previous registration in place. A relative glob with a non-file base URI is skipped individually. Run `python3 -B tests/lsp_files.py --reference-dir ../helix/target/debug/deps --helix ../helix` to compare directly with the fork's `Watchers` and `FileOperationFilter`.

A watcher compiles its glob on the first relevant event. Later saves and moves reuse the program. Adjacent relative patterns with the same base share one prefix check. The cache uses a budget of half the document limit, capped at 32 MiB. Patterns outside that budget still run through the one-shot matcher. Removing a registration invalidates compiled programs across servers. The suite warms the cache before replacing or removing earlier registrations.

The [editor watcher test](../tests/services/file_watchers.py) registers watchers from a live language server, waits for each acknowledgement, then checks the exact notifications on disk changes. A successful save sends one matching watcher event. A path missing when the queued write starts counts as created. An existing entry, including a dangling symbolic link, counts as changed. Only explicit resource creation sends `workspace/didCreateFiles`. Run with `--reference ../helix/target/debug/hx` to exercise the same twelve scenarios on both editors.

The [persistent diagnostics suite](../tests/services/diagnostic_sources.py) compares 3,454 report pairs against the fork's typed diagnostic equality. Both the immediate and incremental matchers check six sources, including empty strings and embedded NULs. The [terminal test](../tests/services/diagnostic_positions.py) checks that a repeated report points to the original text after a new line is inserted. Reports without a source take the new positions, even when an empty source name is configured. Other cases cover reordered object keys, stable ties, absent and explicit severity, neighboring unsigned IDs and a change inside a large metadata object.

The hunk suite checks 12,200 line comparisons, 12,057 single-line character edits and 12,200 multiline transactions against digests measured from the Rust checkout. The [snippet suite](../tests/services/snippets.py) compares rendered text and all tabstop ranges in 30,348 cases. These include mixed indentation, malformed markers, escaped literals and nested defaults. To compare individual cases, pass the matching Cargo dependencies directory and use the Rust toolchain that built it.

For differential review tests, build `hx` from the matching Rust checkout. The harness compares JSON, sidecars and concurrent writes by Rust and Goose processes. The directory cases cover tabs and embedded newlines, component ordering, symlinked roots and agreement between cleanup previews and actual removals in a temporary project. Regeneration requires Python 3.11 or newer.

```sh
python3 -B tests/services/status.py --moves --reference-dir ../helix/target/debug/deps
python3 -B tests/services/git_library.py --reference-dir ../helix/target/debug/deps
python3 -B tests/services/hunks.py --reference-dir ../helix/target/debug/deps
python3 -B tests/services/diagnostic_sources.py --reference-dir ../helix/target/debug/deps
python3 -B tests/services/snippets.py --reference-dir ../helix/target/debug/deps
python3 -B tests/services/review.py --editor build/gx --reference ../helix/target/debug/hx
python3 -B tests/services/generate.py ../helix
```

The generator reads protocol constants, debugger record layouts, error codes, server defaults, debugger templates and review help from the Rust checkout. Protocol state, handlers and algorithms are implemented in Goose.

The word index suite checks successive edits against a fresh index built by Helix, including case-sensitive refinements, combining marks, emoji, empty patterns and a 40,000-word dictionary. Run `make test` for the offline fixtures. To compare with the original benchmark code and its eight text corpora, use the same Rust toolchain as the fork and run

```sh
cargo build --manifest-path ../helix/Cargo.toml --locked -p helix-view --features bench,term
make build/test_words
python3 -B tests/services/words.py --reference-dir ../helix/target/debug/deps \
    --corpora ../helix/helix-view/benches/texts
```

The ordered workspace tests compare the filesystem immediately after the request and after saving edited buffers. To run them directly against the Rust editor, use `python3 -B tests/services/resource_sequences.py --reference ../helix` with the fork's Rust toolchain. The regular test target compares the same results with a digest from that run.

## Current limits

- The number of simultaneous sessions depends on available processes, file descriptors and memory. Each sparse stack has a finite reserve, shared by its pool's active allocations.
- As in Helix, an LSP `create` operation always makes a regular file, creating missing parent directories. Two differences from the fork remain, both covered by [workspace edit sessions](../tests/services/workspace_edits.py). A rename onto the path of another open buffer fails. The fork ends up with two buffers for one path. A server that answers every pre-operation request with another operation stops at 32 nested edits. The fork recurses without a limit.
- The editor sends matching post-operation notifications and watched-file events for its own writes, moves, reloads and resource edits. As in Helix, there is no system-wide file watcher, so changes made by other programs produce no event.
- External URLs require a desktop opener in interactive use. Workspace symbols are limited by the build’s document and result storage. Files exceeding the parser’s [source limit](terminal.md#optional-grammars) have no syntax symbols. The per-picker cache retains up to 64 MiB of decoded text, 250,000 definitions and 8,192 files, with smaller limits on builds with small stacks.
- The debugger shares these limits with the fork. TCP endpoints are numeric, because both editors parse a socket address and never resolve a name. A reverse `runInTerminal` request needs a configured external terminal. Every argument reaches the program as it is, including empty ones and ones with spaces. The request's `cwd`, `env` and `argsCanBeInterpretedByShell` have no effect. [Debugger sessions](../tests/services/debug_sessions.py) check the resulting command lines. Breakpoints persist across debugging sessions for the lifetime of the editor.
- Local reviews use the installed Git CLI. Branches, baselines and the changed-file picker need no Git installation. Small files are compared by the editor after a debounce. If the system cannot fork a background worker, the editor computes that comparison locally. A status listing, a file that needs conversion and the text kept for rename detection must each fit in the build’s document limit. Other files are hashed in pieces of 64 KiB. If a baseline, its line index or the complete set of hunks cannot fit in the build’s memory budget, the editor shows no changes for that file. The language server and debugger use sampled line positions when a full line index would be too large. A move appears as two separate changes when its text does not fit. Review diagnostics for invalid Git revisions can differ from the Rust libraries.
- Review locking requires Linux `/proc/self/fd`.

## Differences from the fork

These differences are intentional. Everything else observed by the scripted sessions matches the fork.

- A language server that sends a JSON-RPC envelope of the wrong shape gets an error with code −32600 and stays connected. The fork ends the session. A capability of the wrong type disables only that feature. Errors about malformed answers omit the position that the Rust deserializer adds.
- Answers from several servers appear in configured order. The fork uses the order of arrival, which can change between runs.
- A `completionItem/resolve` request that equals one still in flight is left out. A server that the configuration no longer lists for an open document still receives its changes, so its copy stays correct.
- `relatedDocuments` in a pull diagnostic report are applied. The fork drops them.
- Document versions don't count the previews of completion items, which servers never see. Pasting closes the completion menu. In the fork the menu stays, and choosing an item then removes the pasted text.
- Accepting a previewed item reuses the details that the preview fetched. Selecting an item does not hold up input while its details are pending.
- The client identifies itself as `goose-helix`. It also advertises and handles `workspace/inlayHint/refresh`, which the fork's request parser does not know. The client request suite compares only the methods that both editors know.
- The debugger also advertises `supportsStartDebuggingRequest`, applies `capabilities` events and returns control to the parent when a child session ends. `Space G t` sends `disconnect` to an adapter that cannot `terminate`. The fork forgets such a session and leaves its program running.
