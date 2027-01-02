# Terminal, themes, and syntax

Run `make` and open a file with `build/gx path/to/file`. The terminal UI, bundled
themes, language detection, and lexical coloring work offline. The optional
Tree-sitter setup below enables query-based coloring and syntax-aware motions.

## How a frame is drawn

| Original Helix code | Goose implementation |
| --- | --- |
| `helix-view/src/{graphics,input,tree,gutter,theme}.rs` | `src/view/` covers coordinates, normalized keys, split navigation, gutters, and the theme loader. |
| `helix-tui/src/{buffer,terminal,layout,text}.rs` | `src/tui/` builds cells, diffs consecutive frames, and writes changed runs. |
| `helix-tui/src/backend/` | `src/tui/backend/` encodes terminal control sequences and Kitty graphics. |
| `helix-tui/src/widgets/` | `src/tui/widgets/` draws borders, paragraphs, lists, and tables with grapheme-aware reflow. |
| `helix-core/src/doc_formatter.rs` and `helix-view/src/view.rs` | `src/term/ui/formatter.goose` translates logical lines to wrapped screen rows, including tabs and inlay widths. |
| `helix-term/src/ui/` | `src/term/ui/` draws documents, prompts, pickers, completions, popups, status lines, color previews, and cursor effects. |
| `helix-core/src/syntax.rs` and `syntax/` | `src/core/syntax/` loads queries, runs predicates, resolves embedded languages and local references, and exposes captures and trees. `src/term/ui/syntax.goose` maps capture names to theme styles. `src/term/ui/lexer.goose` colors text without a parser. |
| `helix-loader/src/grammar.rs` | `src/loader/grammar.goose` reads grammar sources, fetches pinned revisions, and compiles them. |

The editor uses UTF-8 byte offsets. Each terminal cell keeps its source byte
so mouse clicks and selections survive wide glyphs, soft wraps, indentation,
and inlay hints. A final newline leaves an editable empty row. A view keeps
its own vertical and horizontal scroll anchors. The shared frame caches up
to four highlighted viewport ranges, keyed by document revision, language,
range, and rainbow setting. Changing themes invalidates the cached styles.
On minified files, the renderer highlights separate visible byte ranges
instead of requesting a continuous span through the hidden columns. For
long wrapped lines, it retains up to 4,096 complete-row checkpoints across
16 line layouts. After the first compaction, each layout also saves
up to 128 nearby row starts, spaced at least 512 bytes or hint steps
apart. Local motion can resume from this finer set even after a jump
across a multi-megabyte line. Both sets use the same lookahead to
invalidate rows after edits. When a full row contains ordinary single-cell ASCII,
the formatter checks eight bytes at a time and looks back only far
enough to find a word that can move to the next row. It checks for a
combining mark beyond the edge before taking this shortcut.
[Checkpoints](../src/view/wrap.goose) on lines without annotations
survive edits, undo and redo if the formatter's word and grapheme
lookahead stayed entirely before the first change. This lets typing near
the end of a long line resume from an earlier row.
A checkpoint inside an inlay stores the source byte,
its place in the virtual text and the retained indentation. Unicode
whitespace and leading hints contribute to that indentation. A newline
inside a hint starts a fresh indent, and tabs in the wrap indicator advance
from the retained column. A change to the focused view's inlay
layout invalidates those checkpoints, even when the file is unchanged.
Opening or closing a split and resizing the terminal bring each pane's
cursor into view. Swapping or transposing panes keeps the saved scroll
offsets of inactive panes. Each view tracks the source byte at the top
through edits, undo, redo, and changes to width, indentation, or wrapping.
Turning wrapping off and back on preserves that position if the viewport
has not moved.

Word jumps (`gw`) replace the first two graphemes of each candidate
with its label until the second key or cancellation. The formatter uses
the label widths for wrapping, mouse positions and cursor placement.
The original byte offsets still determine selections and jump targets.
The pending key display includes the first label character.

The renderer can replay up to eight unchanged pane bodies using an 8 MiB
budget for cells, glyphs and annotations. It checks the document revision,
viewport, selections, focus, display settings and annotation contents.
Large selection sets use a binary search for ranges crossing the viewport,
including the cursor at EOF. The cache keeps the primary selection even
when it is offscreen. With cursor columns enabled, every cursor contributes
to the visible columns. The renderer walks them in source order and shares
the current line's wrap points, tab stops and inlay positions. For large
unwrapped selections without inline text or color hints it remembers up to
262,144 cursor positions and their columns. Moving the primary selection
then needs only a check of the unchanged positions. An exact per-column
mask preserves overlapping primary and secondary styles.
When a status line displays `primary-selection-length`, the pane counts
Unicode scalars once per selection. Moving an endpoint in the same revision
counts only the changed edges or the new selection, whichever is smaller.
Combining marks and both bytes of CRLF each count separately.

The renderer clips diagnostic, link and color highlights to the rows it
will paint. Swatches remain in the document layout because they change
line wrapping and cursor motion. Overlapping color values keep the first
provider's priority even when that range starts above the viewport.
It always redraws status lines and skips pane caching when breakpoints
are present. Cursor positions and mouse coordinates travel with the cells.
The terminal diff skips identical rows when both glyph arenas match.
Otherwise it compares the actual UTF-8 bytes behind each changed glyph.
Within a frame the backend sends only changed colors and text attributes.
It emits underline colors and shapes separately for terminals that cannot
parse their colon parameters alongside ordinary color changes.

The `gt`, `gc`, and `gb` commands locate the top, center, and bottom of the
current view. They use the same wrap points, inlay widths, tab stops, and
horizontal scroll offset as the renderer. The `zt`, `zc`, and `zb` commands
align the cursor's visual row within the view. Scrolling past the last
visual row lands at the end of the document. Between keystrokes, the
wrapped viewport follows the cursor by walking back only as far as the
scroll margin. Lines that fit by byte count and have no tabs or inlays
skip the line-break calculation.

LSP diagnostics feed gutter marks, underlines, end-of-line summaries, and
wrapped messages below source lines. By default, warnings and errors
expand 350 ms after the cursor moves to a different line. Each pane
tracks its own delay. Diagnostic motions and picker selections show the
message immediately. Insert mode uses the stricter of the cursor-line
and other-lines filters. Other messages use the available space at
line end. The renderer accounts for inline hints and color swatches
when locating message anchors. Stacked messages reserve physical rows, including the clipped
portion of a stack above the viewport. Page movement, scrolling, alignment,
and window jumps count those rows. Clicks and drags skip them. The `j`
and `k` motions move by wrapped source row. The `gj` and `gk` motions
move by logical line and retain the desired wrap row and column through
shorter lines. Each split keeps the latest diagnostic and inlay
positions for motions between redraws.

Open documents and their picker previews show theme styles for
`diagnostic.unnecessary` and `diagnostic.deprecated`. Tagged warnings and
errors keep their severity style. A zero-length diagnostic has a marker
and message without underlining the next character. If both inline
filters and end-of-line diagnostics are disabled, messages at the
cursor and their codes appear at the right edge of the pane. The panel
uses up to 100 columns and 15 rows. The diagnostics picker displays
the first line of each message and searches all lines.

Inlay hints use type, parameter and fallback styles from the active
theme. Wrapped hints share the formatter's word and grapheme boundaries.
Clicking a hint selects the preceding source grapheme on the same row,
or the first one if the hint comes before it. Rows containing only
virtual text ignore selection clicks and drag events, including input
received between redraws. Each split keeps its own hints and inline
messages for scrolling. The layout cache holds up to sixteen views and
8 MiB, allowing one larger view on its own. Color providers can supply
multiple swatches at the same byte. Swatches retain provider order and the first
non-overlapping value controls each background.

Inline messages use the document formatter's word boundaries. Helix
measures the space from the source anchor and draws text after its
connector. On narrow lines, a following
source row can cover the tail of a wrapped message.

The terminal accepts UTF-8, traditional control and Alt keys, SS3 and CSI
function keys, Linux console F1 through F5, Kitty keyboard reports, SGR
mouse events, focus events, and bracketed paste. The input decoder keeps
incomplete UTF-8, key reports, color replies and paste delimiters across
slow reads. A lone Escape is a key at once, as in Helix. If the rest of a
report, at least two bytes of it, follows within 20 ms, it is still read as one. The Alt-underscore
prefix shared with Kitty graphics waits for 20 ms. An invalid UTF-8 prefix yields a
replacement character and preserves the following key.
As in Helix, raw bytes 0x1C through 0x1F
map to `C-4` through `C-7`. For Kitty character keys the shifted alternate
code point wins when supplied. Without one the reported character is
used directly.
Text from files and popups passes through the cell renderer, which displays
control characters as glyphs. Single-line status messages, menu and picker
rows skip tabs, line breaks and other zero-width graphemes. Helix writes
control characters in an inline diagnostic to the terminal as they are,
where goose-helix shows their glyphs. The backend repositions the cursor
after wide characters so later text stays aligned across different terminal
width tables. As in Helix, a grapheme longer than 28 UTF-8 bytes displays
as `�`. The document keeps its original bytes.

Ordinary keys that are already there share one frame for up to 8 ms of key
handling. Mouse, focus and paste events get separate frames.
In Insert mode, letters, digits and underscores that wait together are
[one edit](../src/term/application/read_ahead.goose) if no key binding,
completion menu, macro recording or language server has to see the text
in between.
Prompts, completion menus and pickers also render between keys, so a page
command sent with the opening key uses the actual menu height. Buffered
events resume immediately after rendering. Incomplete events wait for more
tty input without repeatedly copying the remaining bytes. When a resize
and a click are ready in the same poll, the editor draws the new layout
before dispatching the click. It still processes the input in that poll
so continuous resizing cannot block typing.

Regex previews for `/`, `?`, `s`, `S`, `K` and `Alt-K` scan in 2 ms slices.
Reverse searches can pause inside a cache lookup, a backwards search
window or a forward scan for the last match. A new pattern discards the
unfinished scan. The previous complete selection remains visible until
the next one is ready.
Escape restores the opening selection and viewport. Enter records the
original selection in the jump list and uses the completed result or
finishes the pending scan. A changed document, pattern, search setting
or replacement of the prepared regex triggers a fresh search on the
original ranges. Reading the current selection into the prompt waits
for any pending scan. The `--keys` driver
can yield on the first scan checkpoint when more keys are already queued.
It finishes pending previews before returning the final editor state.

The mouse wheel scrolls the text pane under the pointer. In another
split it also moves that pane's selection when needed to preserve
`scrolloff`. Keyboard focus stays in the active pane. The gutter and
status line ignore wheel events. Right-clicking text places the cursor.
In the gutter, left click toggles a breakpoint and right click edits
its condition. Alt-right click edits its log message. With
`editor.middle-click-paste` enabled, releasing a drag yanks the primary
selection into `editor.mouse-yank-register`. Middle click pastes before
the pointer and Alt-middle click replaces the current selections.

The backend queries terminal capabilities on entry. A reply can arrive
after the first frame and trigger a repaint. OSC and DCS replies for
other applications are consumed through their terminators. The decoder
retains at most 8 KiB between reads for these control strings and skips
larger replies without turning their contents into editor keys. In the default
`editor.kitty-keyboard-protocol = "auto"` mode, the decoder asks for
disambiguated keys and alternate key codes only after the terminal reports
support. A second query verifies the active flags. Incomplete support
restores the original keyboard mode. The `"enabled"` and `"disabled"`
settings skip the probe and force the corresponding behavior. Switching
back to `"auto"` at runtime starts a fresh probe. The first frame can
use synchronized output while discovery is pending. A primary device
attributes reply without mode 2026 support disables synchronization.

### Waiting for colors

Helix parses a document before it shows it, and again before it shows an edit.
In the terminal, goose-helix [draws the text first](../src/core/syntax/patience.goose)
if the parser needs more time. A frame waits 100 ms for the first colors of a
document, which is enough for most files, 10 ms after a jump, and 4 ms when it
already has colors to show. Later frames don't wait for the same reply again.
It stays in the pipe until the main loop finds it and draws the pane again. A parser gets one request at a time. A
later frame or command that needs the parser reads the outstanding reply first.
For a new document of more than 64 KiB the parser pauses a little after the visible
lines and sends their colors ahead. They can differ from the final ones where
a construct ends further down, and the next frame replaces them.
Replies are stored under the revision and range that they answer, so a late one
never colors newer text. Headless runs wait for every reply.

A parser that stops responding doesn't hold up the keys. The part of a reply that
has arrived [is kept](../src/core/syntax/transport.goose) until the rest follows.
Commands that need the tree, such as opening an indented line, wait up to 500 ms,
which is how long Helix lets a parse take. All commands between two frames
share that time. A new parser starts as a fork of the editor and finds the text in its
memory. A change of more than 128 KiB also starts a new parser, because
it could fill the socket. A parser that has read too little of a new
document after 500 ms to finish within its two seconds gives up at once, and the
lexer colors the file.

Until the parser is done, the pane shows the last colors of the document, moved
along with [the edits since then](../src/term/ui/syntax.goose). Text
typed at the end of a word takes its color. A document
without earlier colors is plain for 400 ms and then uses the lexer. Fenced
examples in popups wait 30 ms and start with the lexer. The preview of a
completion item has a parser of its own.

The lexer needs the state at the end of the previous line, so a jump far
into a file without parsed colors has to read everything before it. One frame
reads for 4 ms and then leaves the rest to the next. Until it arrives,
the visible lines are lexed as if none of them started inside a comment or string.

These are medians in milliseconds from `tests/stalls.py` with three
rounds of 15 keys, on an Intel Xeon at 2.30 GHz with four cores and 15 GiB of
memory. goose-helix is the `-O2` x86-64 build and Helix a release build with thin LTO.
“Before” is commit `e916a94`. Every time ends with the frame that shows the result.
A dash means that Helix gave up parsing and showed no colors.

| File | Editor | First text | First color | First jump | Edit at the end |
| --- | --- | ---: | ---: | ---: | ---: |
| Rust, 0.05 MiB | Before | 233 | 237 | 30 | 45 |
| | goose-helix | 115 | 128 | 6.9 | 5.2 |
| | Helix | 135 | 141 | 1.9 | 11 |
| Rust, 1 MiB | Before | 595 | 604 | 13 | 0.8 |
| | goose-helix | 65 | 467 | 6.3 | 5.3 |
| | Helix | 458 | 462 | 1.7 | 241 |
| Rust, 8 MiB | Before | 629 | 642 | 86 | 1.8 |
| | goose-helix | 73 | 474 | 6.5 | 1.1 |
| | Helix | 600 | – | 1.5 | 0.4 |
| Rust, 32 MiB | Before | 723 | 733 | 326 | 4.1 |
| | goose-helix | 100 | 500 | 6.6 | 1.9 |
| | Helix | 619 | – | 1.4 | 0.4 |
| Python, 1 MiB | Before | 560 | 566 | 7.7 | 0.7 |
| | goose-helix | 67 | 343 | 5.4 | 5.1 |
| | Helix | 285 | 288 | 1.3 | 117 |
| Python, 32 MiB | Before | 687 | 694 | 215 | 5.6 |
| | goose-helix | 100 | 105 | 1.3 | 11 |
| | Helix | 598 | 601 | 1.0 | 0.4 |

Before, a Rust file of 1 MiB missed the 500 ms deadline and kept its lexical
colors, which made its edits cheap. It now gets the colors of the parser. The edits in the 32
MiB Python file fall into the time in which the lexer still reads the file.

This is the peak memory in MiB of the editor and its parsers during the same
session. A page that several processes share counts once:

| File | goose-helix, 1 MiB | Helix | goose-helix, 8 MiB | Helix | goose-helix, 32 MiB | Helix |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Rust | 96 | 100 | 194 | 197 | 162 | 214 |
| C | 72 | 75 | 176 | 166 | 203 | 195 |
| JSON | 67 | 68 | 117 | 232 | 194 | 260 |
| Markdown | 89 | 262 | 93 | 210 | 224 | 237 |

A syntax tree takes about 36 bytes per byte of source. Helix has none for most of
the files of 8 and 32 MiB. If goose-helix can finish one, it uses more: up to 350 MiB
for the C file of 8 MiB, and 540 MiB for the Rust file of 8 MiB during edits. Two trees exist while a parser applies an edit. After
200 edits in the middle, the Rust file of 1 MiB takes up to 120 MiB and the
Markdown file up to 175 MiB. Another 2,800 edits add nothing.

With `--busy`, the editors took this long to show a key typed at the top, in the
middle and at the end of a Rust file:

| Size | Before | goose-helix | Slowest | Helix | Slowest |
| --- | ---: | ---: | ---: | ---: | ---: |
| 0.05 MiB | 83, 65, 62 | 9.1, 7.6, 7.7 | 14 | 14, 13, 14 | 19 |
| 1 MiB | 9.5, 9.6, 8.7 | 6.9, 6.8, 6.3 | 17 | 256, 253, 255 | 283 |
| 8 MiB | 19, 18, 20 | 7.9, 8.0, 5.4 | 14 | 2.1, 2.8, 1.5 | 7.3 |

The first jump to the end of one wrapped line takes the time that is needed to
measure all graphemes before it. The [cell widths](../src/core/graphemes.goose)
of common characters come from a table, and plain ASCII is counted 32 bytes at a time.
For lines of 32 MiB, `tests/latency.py --wrap` takes 41 ms for ASCII, 150 ms for
Chinese and 195 ms for mixed text. The next motions and edits take about
1 ms. Helix takes 4.0, 2.4 and 3.2 seconds for the jump and more than 2 seconds for each
edit.

### Large files

The active document is a plain array as long as it is smaller than 1 MiB. An edit in
a larger one [divides it](../src/core/live_text.goose). The text up to 64 KiB behind
the edit stays one slice, the front, and the rest stays where it is, in pieces. An
edit therefore costs the same anywhere, and so do edits with cursors that are far apart.
What runs after a key reads the front only as far as the lines on the screen, or the
lines around a cursor. Language servers, Git, the word index and debuggers get the
changed bytes and only [copy the text](../src/lsp/buffer.goose) when something asks for
all of it. Undo steps of many cursors are combined while you type, so their memory
depends on the number of cursors.

Some commands need all of the text in one slice. They first move the bytes between the
edits back together, which takes 4 to 7 ms in 75 MB. These are searches, `%`, saving, moving
far behind an earlier edit, and every key in a document with a grammar, because the parser
reads one slice. With more than 1,024 cursors, an edit moves the text between them in
one pass.

A file is checked for valid UTF-8 and its lines are counted in parts while it is read,
when each part is still in the processor's cache. Switching between two documents copies
both texts, which takes about 30 ms for 75 MB.

`tests/large_keys.py` sends the same keys to both editors. These are medians in
milliseconds on a machine with 4 cores, with completion and the word index off. The files
have lines of 64 bytes. “All markers” has one cursor in every 32 KiB, which is 8,192
cursors in 256 MiB.

| Step | 32 MiB: goose-helix | Helix | 128 MiB: goose-helix | Helix | 256 MiB: goose-helix | Helix |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Open | 68 | 101 | 122 | 157 | 233 | 294 |
| Type at the start | 1.4 | 1.1 | 1.1 | 1.1 | 1.1 | 0.8 |
| Paste a line at the start | 1.9 | 1.2 | 1.2 | 1.1 | 1.3 | 1.2 |
| Type in the middle | 1.7 | 0.9 | 1.4 | 0.9 | 1.2 | 0.8 |
| Undo in the middle | 1.2 | 1.3 | 1.7 | 0.9 | 1.2 | 0.8 |
| Paste a line in the middle | 1.7 | 1.3 | 2.4 | 1.2 | 1.3 | 1.1 |
| Type at the end | 1.0 | 0.8 | 1.6 | 0.9 | 1.2 | 0.7 |
| Search to the end | 18 | 23 | 53 | 59 | 77 | 84 |
| Search around the end | 11 | 17 | 8.0 | 50 | 8.5 | 73 |
| `%` | 6.0 | 9.9 | 6.8 | 6.8 | 10 | 7.8 |
| `%s` with all markers | 26 | 73 | 63 | 213 | 91 | 377 |
| All markers: type | 3.5 | 6.1 | 21 | 28 | 41 | 49 |
| All markers: undo | 2.6 | 4.5 | 22 | 21 | 41 | 68 |
| All markers: delete lines | 3.4 | 6.5 | 30 | 41 | 46 | 74 |
| `%s` with both ends | 25 | 33 | 55 | 130 | 87 | 276 |
| Both ends: type | 0.8 | 0.9 | 0.8 | 1.2 | 1.2 | 0.9 |
| Save | 61 | 76 | 215 | 667 | 339 | 1,461 |
| Peak memory in MiB | 56 | 66 | 157 | 198 | 292 | 373 |

## Prompts and popups

With `editor.auto-info` enabled, a prefix such as `g`, `z`, or `Space` opens
a key reference. Keys with the same description share a row. Custom bindings
replace the matching entries and `no_op` hides a key. Press `"` to preview
registers or `mi` to see the available text objects.

The file picker, explorer and global search keep the original path
behind each display label. Names containing tabs, line breaks or invalid
UTF-8 can be opened and saved, even when two labels look alike.
`python3 -B tests/picker_paths.py` checks 27 saves and three pairs
of identical labels. Add `--reference ../helix/target/debug/hx` to
compare the same saves in both interactive editors.

The workspace trust prompt and language server action dialogs display
their choices under a centered message. Use the arrow keys to select an
action, Enter to confirm, or Escape to dismiss the prompt.
`Space a` opens code actions in a menu at the cursor with the first
action selected. `Ctrl-n` and `Ctrl-p` move between actions, and
`Ctrl-d` and `Ctrl-u` move by half a menu.

With a paused debug session, `Space G v` displays variables grouped by
scope. Debugger values appear literally, including Markdown punctuation.
Use `Space G s t` for threads or `Space G s f` for stack frames. These
pickers fill the terminal and can preview the selected source location.

The command prompt shows matching names in columns above the input row.
Type `:w` to see the write command's description, aliases and available
flags. The completion grid pages when the selection crosses a screenful.
Path suggestions in `:open` and `:cd` use the theme's `ui.text.directory`
and `ui.text.symlink` styles. Links to directories keep the link color.
The `:open` prompt adds a trailing slash so you can keep completing a path.
Editing a query reads the directory again. Tab and Shift-Tab reuse the
matching labels and their byte offsets, including when a name needs quotes.
A newline inside a UTF-8 filename stays part of that entry when opening a
file, choosing a directory or closing a buffer.
goose-helix keeps the typed directory when a suggestion needs no quotes.
Helix counts its length without backslashes and doubled quotes, so after
`:open my\ dir/` and Shift-Tab it writes `'my dirtwo.txt`, and
`'it''s/` completes to `'it''sb.txt`. Neither names a file. goose-helix
writes `my\ dir/two.txt` and `'it''s/b.txt`. It also quotes a suggestion
that starts with a quote character. As in Helix, these prompts respect
`.ignore` and Git ignore rules. Helix-specific ignore files apply to file
pickers.

Set `editor.bufferline` to `"multiple"` to show file names above the
views when more than one document is open. The other modes are `"always"`
and the default `"never"`. Modified tabs show `[+]`.

The `:sh` command starts a background job in the current directory. Each job
uses the shell and arguments set in `editor.shell`. You can edit or start
another job while it runs. The result appears
in a scrollable popup at the cursor row. Standard error takes precedence
over standard output. Exiting the editor stops unfinished shell jobs and
their process groups. In headless mode, `:sh` waits for completion. Filters
such as `:pipe` always wait so their edits apply to the invoking selections.

Shell filters read each selection through a pipe. Programs can reopen
`/dev/stdin`, `/dev/stdout` and `/dev/stderr`. The editor drains both
output pipes as it writes, even when a command produces more than one
pipe buffer before reading. `:sh`, `:insert-output`, `:append-output`
and `%sh{…}` read from `/dev/null`.

The shell lookup tries names in `PATH` order. A script with a missing
interpreter can yield to a later match. If no candidate starts, the
editor reports the system error separately from a command's exit code.
With empty standard error, a failed command reports its exit code. The
message omits the code if a signal stopped the process. For example,
an explicit `exit 137` differs from a process killed by `SIGKILL`.
Run `python3 -B tests/shell.py --reference ../helix/target/debug/hx`
to compare shell behavior in a terminal with the original editor.

Nonempty output appears as a fenced shell code block. It opens at
column two and shifts left when needed. It follows the cursor when
the cursor changes screen rows. It uses the same border and
scrolling controls as hover. Code blocks expand each tab to four spaces.
As in Helix, control bytes such as ESC and backspace take no cell and never
reach the terminal, so command output cannot change its state.

In Insert mode, `Ctrl-x` requests completion. Use `Ctrl-n` and `Ctrl-p`
to select a suggestion. The menu shows up to ten rows at once and keeps
all matching language-server items available for navigation. Each response
sets the menu's column widths, including labels hidden by the current
filter. Changing the selection reuses that measurement and the row index.
When a server resolves an item, its label, kind, deprecation styling and
color swatch update without resetting the selection. Changed labels can
grow or shrink the shared columns.
The temporary view applies a replacement at each
matching cursor and shows the first snippet placeholder. The normal
pointer controls work in the temporary view, including selection inside
inserted text. The preview leaves history and the language server's
document unchanged. `Ctrl-c` restores the original selection. Horizontal
scrolling follows the cursor through previews and cancellation. Typing
accepts the item and then inserts the typed character. Set
`editor.preview-completion-insert = false` to disable the preview.
The first suggestion materializes a temporary copy of the document.
Later suggestions reuse the unchanged prefix. Replacements with the same
byte lengths need only update the edited spans. The original document's
line index stays available while these previews are displayed.
Completion documentation uses the area to the right of the menu when
there is room. The menu keeps its original column during previews on
the same visual row. Deprecated labels are crossed out. Folder labels use
the directory style. A color suggestion shows a swatch when its
documentation ends with a six-digit hex color such as `#0099cc`.

Hover and signature popups wrap documentation to the available space.
Use `Ctrl-d` and `Ctrl-u` or the mouse wheel inside a long popup to scroll
by half a page. When multiple language servers answer `Space k`, the
heading identifies the current server and
its position in the response order. `Alt-n` and `Alt-p` cycle through
these responses or through overloads in signature help. Signature help
uses the active language's syntax colors and highlights the current
parameter. It remains visible during an update and can sit above a
completion menu. When both would need the same space, the menu takes
priority. When both are visible, `Ctrl-c` dismisses the signature first.
Leaving Insert mode dismisses automatic signature help.

Popup Markdown handles nested emphasis and strikethrough,
ATX and Setext headings, reference links, character references, block
quotes, tight and loose lists, and indented and fenced code. Link and
image labels are displayed without loading the destinations. The renderer
matches language IDs and injection expressions against the full decoded
fence label, preserving case. The color preview uses the first word.
The bundled injection expressions form a shared Aho-Corasick trie. It
scans a label once, keeps the leftmost match per expression and respects
alternative order at a shared start. Custom expressions that need the full
regex engine take part in the same comparison. A 512-entry cache stores
short labels. Longer labels are matched in full without retaining them.
Without a grammar, a complete language ID
or alias at the start of the label can still select lexical highlighting.

The renderer caches signature help separately so scrolling through it
can reuse the completion documentation. Hover and completion
documentation keep the last page with its styles and line breaks, whatever
its size. Signature help keeps up to 4 MiB. Theme, syntax and color
settings invalidate the cached content. A resize reflows it.
The `editor.popup-border` choices are `"none"`, `"all"`, `"menu"`, and
`"popup"`. As in Helix, a popup in an area of up to three rows or columns
has no border.

A line ending in CRLF adds a blank row to a code block, and a line break
inside inline code shows as two spaces. Helix displays both this way
because the Markdown parser reports the line feed separately.

Pasted text goes to an open prompt or picker, otherwise to the editor, also
under the workspace trust and language server action dialogs. An open
completion menu stays. Text pasted over a previewed suggestion accepts the
suggestion first, and letters typed after a paste filter on the whole word.
Helix loses the pasted text in the first case and filters without it in the
second.

## Opening files and links

Use `gf` on a path or selection, `Ctrl-w f` for a horizontal split or
`Ctrl-w F` for a vertical split. With one character selected, goose-helix
checks for a path within 1,000 bytes of the cursor on the same line.
With several selections, it opens each trimmed path relative to the
source document. Directories open a file picker. Paths support `~`,
environment variables and defaults such as `${DOCS:-docs}`.

Document links from a language server take precedence when they overlap
a selection. The editor resolves missing targets asynchronously. Select
a complete `file:///` URL to decode its local path, including percent
escapes. In the terminal, external URLs and URLs for binary files go
to the first successful desktop opener, starting with `xdg-open` and
`gio open`. goose-helix passes the URL as one argument. An opener that has
already started can finish after the editor exits. Headless sessions
report the URL as a status message and leave desktop applications alone.

## Pickers

An open document's preview uses its selected language, including an explicit
`:lang text`. A preview read from disk uses filename and shebang detection.
The preview, lexical highlighting cache and status line refer to the profile
by ID so a long custom language name never needs to fit a fixed-size field.

`Space f` browses files, `Space b` lists open buffers, and `Space /` searches
project contents. In the search picker `hello %path src` finds lines matching
the regular expression `hello` and filters the displayed locations with the
fuzzy query `src`. Escape a literal percent with `\%`. A prefix such as
`%p` also selects the path column. Repeated filters for one column are joined
by a space. The buffer picker searches paths by default and offers `%id` and
`%flags`. The jump picker also accepts `%contents`. The heading follows the
caret position, and matching graphemes use the same matcher that ranks rows.
While new rows arrive, `(running)` appears next to the match count.
The indicator starts when a global search begins scanning. It stays
hidden while the editor waits for you to finish typing the query.
Large symbol, diagnostic, buffer and jump pickers filter in short turns
so a new query or Escape can interrupt a scan or sort.

Symbol and diagnostic pickers use the same column syntax. The table keeps
the widest cells seen so far, so filtering preserves header positions.
A 2 MiB cache stores up to 512 cells of measured text and matching
grapheme offsets. Scrolling reuses these positions. A query change
refreshes matches, and the renderer checks the actual label each time
because background searches can reorder the results.
The picker also retains the selected row's byte offset so that scrolling
and loading the next preview do not rescan all preceding rows. It drops
the offset when a query or a new batch of results changes their order.

| Open | Default search | Additional filters |
| --- | --- | --- |
| `Space s` | Symbol name | `%kind`, `%container` |
| `Space S` | Workspace symbol name | `%kind`, `%container`, `%path` |
| `Space d` | Diagnostic message | `%severity`, `%source`, `%code` |
| `Space D` | Workspace diagnostic message | `%severity`, `%source`, `%code`, `%path` |
| `Space ?` | Command name | `%bindings`, `%doc` |
| `Space g` | Changed file path | `%staged`, `%unstaged` |
| `Space G s t` | Thread name | `%state` |

For example, `unused %sev warn %p src` narrows workspace warnings to
matching messages in paths containing `src`. Workspace symbol names go
to the language server or syntax search. Remaining column filters run
locally. Syntax-based symbol pickers omit the container column.

The command palette shows the current mode's bindings after applying
your keymap. Try `%bindings <F8>` to look up a key or `%doc delete` to
search help text. Commands beginning with a colon run as typed commands.
The file and explorer pickers accept `%path` and escaped percent signs
even though they display only one column.

Pickers and prompts consume mouse events. Press `Enter` to confirm a choice.
Use `Tab` and `Shift-Tab` to move by row, `Ctrl-d` and `Ctrl-u` to move by
page, `Home` and `End` to jump to the first and last matches, and `Ctrl-t`
to toggle the preview. `Alt-Enter` opens a selection and keeps the picker
open. `Ctrl-s` and `Ctrl-v` open horizontal and vertical splits.

A pane wider than 72 columns can show the selected file, directory, or a
message for missing, binary, and oversized files. Open documents use their
unsaved text directly, including their language, indentation and wrapping
overrides. Jumping between matches reuses the active line index or the
last preview position in an inactive document. A large open file reuses
its existing syntax tree when available. Previews respect the detected
language's tab width, text width, and soft-wrap settings. A buffer or
jump can target the empty line after a
final newline. Files of up to 32 KiB show their text at once. Everything
else waits for 75 ms of stable selection, and so do the colors of a grammar.
Then a separate instance of the same Goose executable loads them. The editor
keeps processing keys while that worker reads the file or directory, decodes
the text and queries optional grammars. A new selection cancels the
previous request and wakes a worker waiting for its parser. Only one request
can run and one can wait. Headless mode and environments without a usable
`/proc/self/exe` retain synchronous previews.

Disk previews reuse up to 32 entries and 32 MiB of text and highlight
data, rechecking file metadata before reuse. Individual disk previews
are limited to 10 MiB.
Directory previews show up to 256 entries, include the parent directory,
and honor the explorer's hidden-file and flattening settings.
When no line is selected the editor retains up to 64 KiB of decoded preview
text. Jumping to a search result reloads the complete file if needed, centers
the matching range and highlights every line in that range. Native disk
previews use the whole file for parsing context and keep a window of scope
names near the selected line, so the active theme supplies their colors.
Without a matching grammar or outside the prepared range, the preview
lexer uses up to 4 KiB of preceding context. It can miss a comment or
string opened earlier. The reader accepts
UTF-8, UTF-16, and UTF-32 byte-order marks before checking for binary data.
The document loader and disk previews share a Goose decoder that supports
the WHATWG labels recognized by Helix, including Big5, Shift_JIS, EUC-JP,
EUC-KR, GBK, gb18030, and ISO-2022-JP. Without a byte-order mark or an
explicit EditorConfig charset, the loader runs the [encoding detector](core.md)
on the first 8 KiB. Short samples can be ambiguous. A malformed sequence
in the chosen encoding displays as U+FFFD (�). Use `:encoding` to see the current name or
`:encoding LABEL` to set the encoding for the next write. A character
that it cannot represent is written as a decimal character reference.

## Custom clipboard commands

Helix's `CommandProvider` reads `yank-primary` and `paste-primary` from
`[editor.clipboard-provider.custom]`. The example in the pinned fork's
book reverses these names. Its deserializer ignores `primary-yank` and
`primary-paste`, as does goose-helix.

As in the fork, pasting from `*` runs `yank` even if `yank-primary` is set.
Yanking to `*` does run `paste-primary`.

The yank command reads the clipboard and writes to stdout. The paste
command receives the selected text on stdin. With Wayland's `wl-clipboard`
installed, the following configuration also writes the primary selection.

```toml
[editor.clipboard-provider.custom]
yank = { command = "wl-paste", args = ["--no-newline"] }
paste = { command = "wl-copy" }
yank-primary = { command = "wl-paste", args = ["--primary", "--no-newline"] }
paste-primary = { command = "wl-copy", args = ["--primary"] }
```

A program that is missing, fails, stops reading or prints invalid UTF-8 is
reported with the message of Helix and logged. Programs run in a session of
their own without a terminal, so that one like `xclip` can stay behind and
serve the selection after the editor has exited.

Use `:get clipboard-provider` to check the resolved settings. Each argument
is passed literally, including empty strings. A NUL inside an argument
prevents the command from running.

## Appearance

Use `:theme` to see the current name and `:theme NAME` to switch. Theme
sources include `theme.toml`, `base16_theme.toml`, and `runtime/themes/`.
Custom files are searched in the following order.

1. `$XDG_CONFIG_HOME/helix/themes` and `$XDG_CONFIG_HOME/goose-helix/themes`
2. `$GOOSE_HELIX_RUNTIME/themes`
3. The `runtime/themes` directories under the goose-helix and Helix config directories
4. `$HELIX_RUNTIME/themes` and `runtime/themes` alongside the executable
5. The bundled themes

`gx --health` lists the runtime directories in order and identifies each
missing, empty or symlinked directory.

`XDG_CONFIG_HOME` defaults to `$HOME/.config`. The two default themes are
built in. A theme can inherit from a same-named file in a lower-priority
directory. A missing parent, an inheritance cycle or a syntax error keeps
the active theme, and `:theme` shows the reason. The loader merges palettes
before resolving style scopes. Mistakes inside a theme match Helix. One
invalid palette entry disables the whole palette, an invalid style keeps the
attributes that precede the mistake in sorted order, and the log names each
of them. Every top-level key is one scope, so quote dotted names as in
`"ui.cursor"`. A theme needs `ui.selection`. Without it the theme in use
stays. At startup, and after `:config-reload`, there are then no syntax
colors until a complete theme is chosen.

Blank cells use `ui.background`. Text adds `ui.text` where characters are
drawn, so its colors and modifiers leave blank space and status lines
untouched. Menus and the buffer line start with the terminal defaults
before applying their own theme scopes.

A constant theme uses `theme = "default"`. An adaptive theme can follow
the terminal's light and dark preference through mode 2031.

```toml
theme = { dark = "ayu_dark", light = "ayu_light", fallback = "default" }
```

The optional `fallback` is used until the terminal reports a preference.
Without a fallback the dark theme is used. `:theme NAME` replaces an adaptive
theme until the terminal reports another preference.

The backend checks environment variables, terminfo extension names and
terminal reports for RGB colors and extended underline styles. The options
`editor.true-color = true` and `editor.undercurl = true` force support if
detection misses it. A terminal without RGB support uses `base16_default`
when a theme requires RGB foreground or background colors. Standalone RGB
swatches are approximated with the xterm indexed palette. A terminal
that answers the OSC 11 query gets its original background restored on
exit. If discovery completes without a color reply, OSC 111 restores
the terminal default. A terminal that answers nothing for 100 ms has no
extensions. As in Helix, `:theme` accepts an RGB theme only if the
environment, terminfo or `editor.true-color` announce RGB colors. The editor skips background changes under tmux.

A short `config.toml` example enables wrapping, rainbow brackets, and the
fork's optional graphical cursor.

```toml
theme = "default"

[editor]
rainbow-brackets = true
bufferline = "multiple"
popup-border = "all"
gutters = ["diagnostics", "spacer", "line-numbers", "spacer", "diff"]
rulers = [80, 100]
end-of-line-diagnostics = "info"

[editor.inline-diagnostics]
cursor-line = "warning"
other-lines = "error"

[editor.whitespace.render]
tab = "all"
newline = "all"

[editor.whitespace.characters]
tabpad = "·"

[editor.soft-wrap]
enable = true
wrap-indicator = "↪ "

[editor.cursor-smear]
enabled = true
duration = 120
frame-rate = 60
max-distance = 40

[editor.statusline]
left = ["mode", "spinner", "file-name", "file-modification-indicator", "spacer", "version-control"]
right = ["diagnostics", "selections", "position", "file-encoding"]
```

The spinner tracks language server work for each pane's document. Set
`editor.lsp.display-progress-messages` to `true` for progress titles,
percentages and messages on the bottom row. The spinner remains active
when messages are hidden. Use `spacer` between elements when you want a
gap, for example between the change indicator and the Git branch.

Cursor smear requires a directly connected Kitty or Ghostty terminal that
reports cell pixel dimensions. It stays off in tmux, Zellij, and GNU Screen. The
backend uses Kitty graphics with chunked RGBA frames. Supported Ghostty
1.4 or newer releases can play a bounded clip in the terminal. The
editor tracks playback from the completed placement write. A subsequent
movement starts from the estimated on-screen shape even when generating
and sending the preceding clip took several frame intervals. Other
supported terminals receive timed updates from the editor. Automatic key
help temporarily restores the ordinary cursor. The completed command
animates from the position before the prefix, including a `gw` jump that
scrolls the view. Scrolling without moving the document cursor resets the
animation. So do focus, view and mode changes.

## Optional grammars

The following example fetches and builds four grammars for the current
user. Omit `GOOSE_HELIX_GRAMMARS` to honor the `use-grammars` setting and
build the full configured set. The full set requires many Git downloads.

```sh
export GOOSE_HELIX_GRAMMARS=rust,python,javascript,html
build/gx -g fetch
build/gx -g build
build/gx example.py
```

Fetching uses Git. The build needs no other program. It reads the
generated `src/parser.c` of each grammar and its external scanner, and
compiles both to a `.tsg` file with the parse tables, lexer automata and
scanner bytecode. Grammar source settings come from the embedded
`languages.toml`, then user `helix/languages.toml` and
`goose-helix/languages.toml`. Grammar definitions and language settings use
the same typed TOML parser and three-level merge. An entry with just a
grammar name inherits its source. Specifying a source replaces the entire
previous source, so a local path can override a Git checkout. Both inline
arrays and `[[grammar]]` tables are supported.
A local grammar `source.path` is a filesystem path relative to the build
process's working directory unless absolute. The filesystem resolves
symbolic links before a following `..`. A leading `~` is a literal directory
name here. A string `path` selects a local grammar even when the table
contains Git fields. A malformed `only` filter falls back to `except`
if that list is valid. Run `python3 -B tests/grammar_config.py
--reference-dir ../helix/target/debug/deps` after `make build/test_grammar`
to compare 2,686 layered configurations with the Rust loader.

Grammar names allow ASCII letters, digits, `_`, `+`, `-` and
`.`. They must not start with a dot or a hyphen. They can use up to 251
bytes. A language name can contain Unicode and select another grammar by
setting `grammar`.

The builder checks the parser, selected scanner, C and C++ files under `src`
and ancestor `common` directories, including shared headers beside a local
dialect. A build stamp records content digests and the size and time of the
goose-helix executable, so another version builds the grammars anew. If a build
fails, the previous grammar stays in place. Concurrent builds use a separate
lock for each grammar. A waiting builder checks the stamp again before starting.
The builder also checks every index in the tables of a grammar. The editor
only compares the digest in the file when it loads one.

An external scanner may be written in C11 with the usual GNU extensions, or in
C++ with classes, single inheritance, overloads, references, templates of
classes and functions, `auto`, range loops, lambdas and the common containers
and algorithms of the standard library. The [builder](../src/tree_sitter/cc) has
its own headers for the C library functions that Tree-sitter lets scanners
use. Virtual methods, exceptions that are caught, multiple inheritance,
member templates, template specializations and inline assembly are not
supported and give an error with the file and line.

Building and using a grammar never runs native code. Parse tables are data,
and scanners run in an interpreter that checks every memory access and
bounds the number of steps. A faulty scanner fails the parse. The scanners of
HTML, YAML and both Markdown grammars have a
[port in Goose](../src/tree_sitter/scanners), which is several times as fast
and accepts the same tokens. The builder recognizes their sources by a digest
of the files. A grammar at another revision whose scanner has changed runs in
the interpreter like any other. The grammar
commands still read a project's `.helix/languages.toml` only with a current
on-disk `:workspace-trust` record. Changes anywhere in `.helix/` invalidate
that record. Relaxing the editor's trust level does not opt a project into
grammar builds.

`-g fetch` skips local grammar directories. Both commands report individual
failures and continue working on the rest of the selection. Add `--strict`
to return a nonzero exit status for any failed grammar. Errors that stop
the whole job, including an invalid configuration or a missing Git
installation, always return a nonzero status.
Independent grammar jobs run in parallel, with four workers by default.
Set `GOOSE_HELIX_GRAMMAR_JOBS` to a number from 1 through 32 to change
that limit. Use 1 for a serial build on machines with limited memory.

The grammar commands install into `GOOSE_HELIX_RUNTIME`, then `HELIX_RUNTIME`
if the first variable is unset, or `$XDG_CONFIG_HOME/goose-helix/runtime`
by default. Sources go under `grammars/sources`, and `.tsg` files under
`grammars`. The editor does not use the `.so` files that Helix or older
versions of goose-helix have built.

Before it was renamed, the editor read `$XDG_CONFIG_HOME/gooselix` and
`GOOSELIX_RUNTIME`. It still uses that directory for languages, themes and
grammars if there is no `goose-helix` directory. `GOOSELIX_RUNTIME` comes
directly after `GOOSE_HELIX_RUNTIME`.

The editor checks each runtime file independently in the following order.

1. `GOOSE_HELIX_RUNTIME`
2. `$XDG_CONFIG_HOME/goose-helix/runtime`
3. `$XDG_CONFIG_HOME/helix/runtime`
4. `HELIX_RUNTIME`
5. The `runtime` directory beside the installed ELF
6. The queries inside the executable

To override just one query, place it at
`queries/<language>/<kind>.scm`. A present empty file disables the lower
copy. Each `; inherits:` directive uses the same lookup order for its parents.
The build appends the themes, queries, `languages.toml`, the tutor and the tables
of old encodings to the executable. [bundle](../src/stdx/bundle.goose) reads one
from there when it is needed, so they cost nothing at start.

The parser and query engine in [src/tree_sitter](../src/tree_sitter) are a
port of Tree-sitter's C library as pinned by Helix (`tree-house-bindings`
0.3.2). Trees, error recovery, incremental parsing, query analysis and
capture order match the original, with [one difference](../src/tree_sitter/repetition.goose):
after an edit, the C library visits each item of every list around it, such as all
functions of a file. The port reuses the unchanged parts of a list as a whole.
The [license](../src/tree_sitter/LICENSE-tree-sitter)
applies to these files, and those of the grammars to the
[ported scanners](../src/tree_sitter/scanners).

Each parser runs in a [worker process](../src/tree_sitter/worker.goose) that
the editor forks when it first needs a grammar. A worker loads one grammar
and closes every descriptor except its socket. A parse that fails or takes
too long can then be dropped without affecting the editor. The editor
[sends](../src/core/syntax/transport.goose) source bytes, included ranges
and query text, and receives byte offsets and capture metadata. Each range of
an injection starts at row and column zero, as in Helix. Language
selection, query inheritance, predicate evaluation, nested injections, local
names, rainbow brackets, and styling run in the editor process.

A worker accepts sources up to the editor’s document limit or 1 GiB,
whichever is smaller. The editor [notes each change](../src/core/syntax/source_change.goose)
of a document in transactions, undo and redo. The next syntax request sends
the new bytes of each changed part, with the row and byte column of the first.
More than 4,096 parts go as one, from the first to the last. The worker
edits its previous tree and reads the new source through a gap buffer. A new
worker, another document or an injection receives the full source and parses
it from scratch.

Comments that form one Markdown text, such as `///` in Rust, have to be found in
the whole document before the first of them gets colors. The worker
[marks](../src/tree_sitter/query_marks.goose) the parts of its tree that have any,
as soon as the editor has asked for nothing for 20 ms. After an edit
only new parts need this.

Workers store compiled queries in `goose-helix-queries` in Helix's cache directory,
because compiling one takes up to 25 ms. [A file](../src/tree_sitter/query_cache.goose)
serves only the same query, grammar file and executable.

A pool retains up to six active parser processes. Injected code
and transient previews use different trees from edited documents. For
example, parsing a Rust macro's arguments no longer replaces the tree of
the containing Rust file. Multiple documents in the same language can
retain their own parse trees. The pool protects the most recently used
document while displaying many embedded languages. Fenced examples in
hover and completion documentation use available grammars, up to 16
examples and 128 KiB per page. When the pool fills, another example
reuses a transient slot before displacing an edited document. A separate 16 MiB
cache retains up to four sets of local declarations from before the
viewport. After an edit it checks the transaction history for an unchanged
prefix and verifies the enclosing scopes against the updated tree. This
works even beyond 16 MiB. For an untracked change it compares source bytes
if a copy of the prefix fits in the cache.
Helix waits up to 500 ms for a parse and then gives up on it. Outside the
terminal and in commands that need the tree, the editor waits as long.
In the terminal a parse may take two seconds, because
[frames do not wait for it](#waiting-for-colors). The worker discards an
incomplete tree. After such a timeout the document keeps its lexical colors
and has no syntax nodes for a minute, and after a lost worker for five
seconds. Each further failure in a row doubles the wait, up to 80 seconds. A separate two-second
guard covers a worker that stops in the middle of a reply.
If a worker times out while displaying a suggestion, subsequent
suggestions on the same document revision use the lexical fallback for
five seconds. This delay leaves the underlying document, later revisions
and unrelated previews free to use their own parsers.

Injections are looked up in the visible part of a document, and further
ahead while the view scrolls. The worker extends the search to whatever takes part in
the same decisions: everything that a combined injection such as Rust
documentation comments captures, and the text of captures that include their
children, where another pattern can win. The editor keeps the source ranges that it found
until the next edit. A change to a file with many
combined injections can still require parsing all the embedded text.

Ranged node requests for indentation seek to the relevant subtree and retain ancestors,
the last preceding leaf, and following siblings. A branch request walks
the ancestor chain at a byte and includes its immediate siblings. It
keeps the first and last child in bounded mode and records the parser's
child lookup result for hidden token gaps. Embedded syntax ranges exclude
only nonempty children and merge adjacent pieces of the same capture.
For identical ranges, the deepest embedded language supplies the highlight.
Rainbow queries receive the direct parent of each capture to distinguish
delimiters from comparison operators.
A shared scope stack preserves the surrounding colors across language
injections. A language entry in `languages.toml` may override the global
`editor.rainbow-brackets` setting with `rainbow-brackets = true` or
`rainbow-brackets = false`. Open buffers and file previews both honor it.
Embedded languages keep the byte offset, row and byte column of their
source in the document. The parser sees the same
coordinates as in the document even when the fragment arrives on its own.
This affects error recovery for partial expressions such as preprocessor
arguments.

Highlights arrive in Tree-sitter capture order. This resolves
ties between nodes covering the same bytes, including Dart identifiers
and RON fields. Captures from a repeated pattern share the operands of
their predicates.

## Verification and limits

- `python3 -B tests/frames.py` replays 91 sessions in a pseudo-terminal and
  compares every cell, color, cursor shape and Kitty image on the screen
  with 2,079 frames recorded from Helix. The sessions in
  `tests/frame_cases.py` cover splits, scrolling, resizing, soft wrap,
  gutters, the status line, pickers, prompts, completion and Markdown
  popups, inline diagnostics, the file explorer, mouse input, themes,
  color previews, cursor smear and shell output. `tests/frame_server.py`
  is the language server they use. A few sessions compile the small grammars
  of `tests/small_grammars.py` for syntax colors, injections and movements. After
  adding a session, record it from a debug build of the fork with
  `--record ../helix/target/debug/hx NAME`. `tests/frames.json` never holds
  goose-helix output.
- `python3 -B tests/prompt_paths.py` completes nested, quoted, escaped and
  Unicode paths with Tab and Shift-Tab. It cancels or accepts each one and
  checks the prompt, its cursor and the name of the opened file.
- `make test` exercises the offline path, including input, rendering,
  previews, theme loading, clipping, split movement, and grammar settings.
  `tests/tui_cursor.py` independently decodes the generated Kitty packets
  with Python's base64 and zlib implementations. The compressor tests
  round-trip 1,221 byte streams, including every possible DEFLATE match
  length, runs starting between pixels, random data and 1 MiB canvases.
  `tests/tui_protocol.py`
  sends simulated terminal replies over a real pseudo-terminal and checks
  keyboard negotiation, adaptive colors, completion preview cancellation
  and acceptance, command and prefix help, CJK soft wrapping, the
  bufferline, and restoration on exit.
- `python3 -B tests/tui_color.py` checks 54,361 CSS and LSP color cases.
  It also checks the foreground contrast for all 16,777,216 RGB
  backgrounds and 12,544 swatch styles, including reversed text
  with an inherited foreground. The parser and range cases include
  named colors, Lab, OKLab, polar coordinates, relative
  expressions like `rgb(from red g r b / calc(alpha / 2))`, alpha
  blending on RGB and indexed backgrounds, and byte offsets in CSS
  declarations and Tailwind comments. With a debug build of the fork,
  `python3 -B tests/tui_color.py --helix ../helix` compares every result
  directly with its color parser and compositor. Add `--extended` for
  another 537,092 cases with fractional components, nested expressions
  and angles with decimal exponents from −38 to 38.
- `python3 -B tests/tui_cursor_frames.py` checks the pixel bounds and
  complete RGBA contents of 7,488 frames. Two changes of direction per
  movement test the transition between in-flight animations. The suite
  covers block, bar and underline cursors, single-pixel cells, wide glyphs
  and jumps that would exceed the raster budget. Run
  `python3 -B tests/tui_cursor_frames.py --helix ../helix --extended`
  with a debug build of `hx` to compare all 102,336 frames directly
  against the fork's `cursor_graphics.rs`. The same test independently
  decodes 144 Ghostty playback clips and checks each frame's rectangle,
  timing and pixel data, then retargets the cursor during playback.
- `make bench-cursor` measures small movements and long horizontal and
  diagonal jumps. It times rasterization, preparation of a timed Kitty
  frame and preparation of a Ghostty clip separately. Each result gives
  the best of three runs in nanoseconds per operation and the mean size
  of the raw or encoded result. It checks the byte count across runs.
- `python3 -B tests/tui_prompt.py` times the first `:open` directory
  listing, six filtered queries and repeated Tab and Shift-Tab presses
  through a pseudo-terminal. It creates 25,000 empty files in a temporary
  directory. Use `--entries` to change this count or `--editor` to select
  another build.
- `python3 -B tests/tui_entities.py` checks the HTML5 named character
  references used by popup Markdown against the Python standard library.
  Pass `--write` to regenerate the table.
- `python3 -B tests/tui_aliases.py` checks 17,852 language labels,
  including custom injection expressions, scope names, labels up to
  128 KiB and equal-length matches after configuration changes. A direct
  language ID wins. Otherwise the first expression in the merged
  configuration with the longest match wins. Anchors apply to
  the full label unless the expression enables multiline matching.
  Pass
  `--reference-dir /path/to/target/debug/deps` to compare each label
  with the fork's built `helix_core` library.
- `python3 -B tests/tui_formatter.py` checks screen positions through EOF
  for 9,456 soft-wrap layouts, including long language and editor wrap
  indicators with tabs and wide characters. The `--reference-dir` option compares
  each document grapheme with the fork's formatter. In 109 cases with
  `max-wrap` set to 0 or 1, the reference stops when a two-cell word
  grapheme crosses the right edge. goose-helix matches the emitted prefix
  and continues rendering the remaining text on the next row.
- `python3 -B tests/tui_markdown.py` compares displayed text and emphasis
  for 3,251 nested list, quote and code block examples, 1,168 cases
  covering block-level `<code>` tags and indentation in lists, 7,260
  heading and whitespace cases, 3,790 link definition and nested
  inline cases, 3,925 reference labels, 8,502 inline link and
  image cases and 5,687 documents with CRLF line endings. The inline parser uses a bracket stack, so nested
  images and links need no recursive label rendering. A matched
  link disables open links around it and leaves images active.
  The label tests also check
  all 1,112,064 Unicode scalar values against the case folding used by
  `unicase` 2.7.0. The fork uses this library for reference links only.
  Its three-character mappings emit the third character first.
  These tests run offline using reference digests.
  Add `--reference-dir /path/to/target/debug/deps` to compare directly
  with Helix. This also checks 1,135 distinct pulldown-cmark 0.13.4
  inputs from the Cargo cache and seven additional examples, each with
  LF and with CRLF. Pass
  `--spec` to select the parser's `tests/suite/spec.rs` file explicitly.
  If only that file is available, the parser corpus consists of its
  652 CommonMark examples. Adding `--helix ../helix` also
  checks 3,703 Markdown documents, paragraphs and Rust doc comments
  from the pinned checkout.
- `python3 -B tests/tui_themes.py` compares the Goose loader with Python's
  standard TOML parser across every bundled theme and scope. This test
  requires Python 3.11 or newer.
- `make test-grammars` builds Rust, Python, JavaScript, and HTML parsers in
  `build/ts_check`. `make test-grammars-extended` adds TypeScript, TSX,
  Markdown, Markdown inline, CSS, JSON, Go, Bash, TOML, YAML, Lua, and regex.
  The extended target also exercises a 16 MiB build with a dense Python
  array. It checks that an oversized tree or capture list leaves the
  parsed document usable for smaller viewport queries. Both targets
  require network access on the first run.
- Run `python3 -B tests/latency.py --regex --size-mib 4 64` to measure
  the time from `%s\A.|.\n\z<ret>i` to the first Insert frame. It checks
  both edit locations in the saved file. The incomplete expression matches
  almost every character before the final anchor limits it to two ranges.
  The benchmark also exercises forward and reverse searches for a match
  at the end of the document and verifies the edited bytes.
- Run `python3 -B tests/latency.py --dense --size-mib 1 4` to measure a
  selection for every letter. The test waits for the full selection count,
  confirms the preview, rotates the primary selection and enters and exits
  Select mode. It checks each result on the status line before the next key.
- Run `python3 -B tests/latency.py --wrap --size-mib 4 16 32` to measure
  the first jump to the end of one wrapped line, then horizontal motion,
  vertical motion and typing near that point. It also jumps back to a
  marker halfway through the line and times moving left after the jump.
  Each run checks the cursor
  updates and verifies every byte in the saved ASCII, CJK or mixed file.
- Run `python3 -B tests/latency.py --selection --size-mib 8 64` to
  time selecting a whole file and moving the head of the selection.
  The benchmark checks the scalar count on every status line for both
  ASCII and mixed UTF-8 documents. It reports the first selection and
  subsequent endpoint motions separately.
- After building the grammars, run
  `python3 -B tests/latency.py --grammar-runtime build/ts_check/runtime --size-mib 8 24`.
  This measures inserts inside Python comments near both ends of a file and
  verifies that the Python parser stayed active and the saved edits are
  correct. If a parser times out or is unavailable, the benchmark labels
  those timings as fallback and returns a nonzero exit status.
  Use `--lexical` in place of `--grammar-runtime DIR` to benchmark the
  same edits with no installed grammar.
- `python3 -B tests/large_keys.py --editor build/gx HELIX --size-mib 32 256`
  times single keys at the start, in the middle and at the end of a large file,
  with one cursor, two and thousands. Each time ends when the status line shows
  the result. `--memory` adds the peak memory and `--words` leaves the
  word index and completion on.
- `python3 -B tests/stalls.py --runtime DIR --size-mib 1 8` times the first
  text, the first key, the first colors, the first jump to the end and edits
  there. With `--busy` a language server sends 5,000 diagnostics, inlay hints
  and 20,000 completion items for every edit at the top, in the middle and at
  the end, while words and Git changes are indexed. Add
  `--reference /path/to/release/hx --reference-runtime DIR` to
  time Helix with its own compiled grammars.
- `python3 -B tests/pending_colors.py` stops or kills the parser of an open
  document. It checks that text, cursor and edits still appear, that known
  colors follow the edits, and that the final colors and the saved file are
  those of an undisturbed session.
- `make build/test_tui_bench` builds a rendering benchmark. Run
  `build/test_tui_bench --allow-files / --allow-env '*' -- 10000` from the
  repository root. Set `GOOSE_HELIX_RUNTIME="$PWD/build/ts_check/runtime"`
  to repeat with the Rust grammar after the integration tests.
  Both runs measure cursor motion with inlays and diagnostics, including a
  single 65,000-byte wrapped line with 64 hints. Both runs also measure
  120,000 selections with a stationary primary cursor, a moving primary
  cursor and cursor columns enabled. A fourth case puts 600 selections
  on a single wrapped line with 64 hints. Three more cases ingest 15,000
  diagnostics, color values or color values with swatches per frame.
  That run measures
  scrolling and editing with Rust macro arguments
  and with two Rust documents of up to 12,000 lines each side by side.
  When Markdown is installed it also exercises Rustdoc injections.
  An optional second argument such as `src/term/ui/document.goose`
  supplies a real source file for the split tests. The paired timings
  compare full redraws with cached redraws, cold and warm picker rows,
  navigation halfway through 100,000 matching files or diagnostics,
  navigation in a 25,000-item completion menu, and scrolling a detailed
  signature while completion documentation
  remains open. Each pair checks the total number of terminal bytes emitted.
  The diagnostic pickers also report the longest filtering turn and check
  that processing rows in batches preserves every label and its source index.
  Separate completion previews near the end of a 7.92 MB text file
  measure repeated suggestions, same-length edits and length changes.
  Timings depend on the machine and the selected runtime.

The lexical fallback recognizes literal query tokens and common language
constructs. It saves up to 4,096 lexer states at complete line boundaries,
increasing the distance between checkpoints as the file grows. Across
edits, undo and redo, the lexer only reuses states before the first
changed byte. If the necessary transactions have fallen out of the last
128 changes, it starts again at the beginning of the file. It cannot reproduce a full parse. The worker protocol limits
query text, range storage and individual replies to 32 MiB each. Decoded
syntax records must also fit in the build’s stack reserve. The injection
walker visits children iteratively and stops cycles that would parse the
same language at the same offsets. Its layer and range tables each use up
to 32 MiB or the build's document limit, whichever is smaller. On exhaustion
it keeps complete layers already collected. Very large responses, incompatible
grammars and unsupported queries leave the lexical colors. A language defined
in the user's configuration without a grammar stays plain, as in Helix.
The integration suite covers a subset of the grammar catalog. The first jump
deep into a long wrapped line must establish line breaks up to the target.
Popup Markdown
enables strikethrough as its only extension to CommonMark, as Helix does.
Tables, footnotes and task lists appear as ordinary text.

### Known differences from Helix

These displays differ for the same input every time:

- Helix does not repaint the second half of a two-cell character that a box
  or a later cell has covered, so the terminal keeps whatever an earlier
  frame left there. goose-helix leaves a blank cell.
- A built-in language without an installed grammar gets the lexical colors
  described above. Helix shows plain text. Everything else that needs a
  grammar behaves as in Helix without one.
- With `max-wrap` set to 0 or 1, Helix stops at a wide word character in the
  last column of a row and leaves the rest of the pane or message blank.
  goose-helix shows the text.
- Clearing a `:theme NAME` prompt with `Ctrl-u` and then leaving it keeps the
  previewed theme in Helix. goose-helix returns to the theme in use.
- Path completion keeps the typed directory after quotes and backslashes,
  as described under [Prompts and popups](#prompts-and-popups).
- Helix panics in windows of about three by five cells. goose-helix draws
  what fits.
- In a pane too small for a row of text, each Helix frame can move the hidden
  scroll position, which page keys then start from. Helix panics on `Ctrl-b`
  there. goose-helix keeps the position.
- `:lsp-stop` leaves the color swatches of the stopped server in Helix until
  the next edit. goose-helix removes them at once.
- A click in the text below a previewed suggestion can open signature help in
  Helix. goose-helix asks for it once the suggestion is accepted.
- A click in another pane leaves the completion menu of the old one open in
  Helix, which then panics on the next inserted character if an item was
  selected. goose-helix keeps the text of that item and closes the menu.
- After a click elsewhere in the same pane, Helix keeps filtering that menu
  with what is typed there, and accepting an item drops the typed text.
  goose-helix closes the menu with the first character.
- While a suggestion is previewed, Helix draws the inlay hints that follow it
  inside the inserted text. goose-helix moves them along.
- Helix writes the control characters U+0080 to U+009F of a file to the
  terminal. goose-helix shows each as U+FFFD.
- After `:write` to another path, Helix asks a server that only answers
  diagnostic requests again at the next edit, and shows none until then.
  goose-helix asks for the new path at once.
- `Alt-Enter` on a directory in the file explorer opens a second explorer over
  the first in Helix, and `Escape` returns to the first. goose-helix replaces it.
- Undo after a click away from a previewed suggestion takes one step in Helix
  and two in goose-helix.
- A signature with an empty label opens a blank popup in Helix.
- Clicks and wheel events one column past the edge of the window, which
  terminals only send during a resize, go to different panes.

These depend on timing or on the terminal, and are not gaps in the port:

- Signature help and completion arrive from separate requests. Which one
  is drawn first depends on the server.
- The in-between frames of cursor smear and spinners depend on when the
  editor wakes up. The final position and the path of the animation are
  the same.
- Output from a job that finishes while the editor exits may or may not
  be shown.
- Both editors use the keyboard protocol, colors, styled underlines and
  Kitty images only after the terminal announces them. With `COLORTERM`
  set but empty Helix also resets the background color on exit.
- Malformed UTF-8 from the terminal is dropped and the next key is kept.
