# Gooselix

Gooselix is a Linux terminal editor written in [Goose](https://github.com/mewhhaha/goose-to-wasm). It ports [mewhhaha/helix at a4148d28](https://github.com/mewhhaha/helix/tree/a4148d280a6f63b36356db23088f70e09a43a406), including selection-first editing, split views, the fork’s local review threads, CSS color swatches, and cursor animation.

## Get started

On Linux x86-64, install GNU Make, curl and tar. From the repository root, run

```sh
make bootstrap
make -j2
build/hx --tutor
```

`make bootstrap` downloads checksum-pinned releases of `goosew` and [`wtime-aot`](https://github.com/mewhhaha/wtime) into `.tools/`. Skip it if both tools are already on your PATH. Normal builds and tests use the checked-in Goose sources and runtime data. Cargo is only needed for optional comparisons against the original editor.

The build compiles the editor and its Linux host to memory64 WebAssembly, then uses wtime to link a standalone ELF. `build/hx` links to the `build/gooselix` launcher. Keep the launcher and `gooselix.elf` together. The launcher grants the editor access to files and environment variables with the caller’s permissions. Shell commands, formatters, language servers and debug adapters run as the current user.

```sh
build/gooselix src/main.goose:20:3
build/hx --vsplit src/view/editor.goose src/core/history.goose
build/hx --health rust
build/hx review --help
```

Press `i` to insert text, `Esc` to return to normal mode, and `:wq` followed by Enter to save and exit. `Space` then `f` opens the file picker. `Space` then `?` opens the command palette.

Use `Space` then `/` to search the current working directory, including unsaved edits to files in the tree. For example, `fn main %path src` matches the regex `fn main` and filters the paths by `src`. Press Enter to select the matching lines, `Ctrl-v` or `Ctrl-s` to open a split, or `Esc` to cancel. `Space` then `b` lists buffers in most recently used order. `Space` then `'` reopens the last picker.

Give `:open`, `:vsplit` or `:hsplit` a directory to open its file picker. Press Enter to open the result using the requested layout. For a file, append a line and column as in `:open src/main.goose:20:3`.

Run `make install` for `~/.local/bin/gooselix`. Override `PREFIX` or `DESTDIR` to stage it elsewhere. The install leaves an existing `hx` command alone. On x86-64, `make ARCH=aarch64` cross-compiles into `build/aarch64/`.

### Optimized builds

Run `make native` to build `build/native/hx` with wtime's native CPU setting. Use `make pgo` to train the editor on editing, search, completion and picker workloads in three terminal configurations. The [profile-guided build](docs/porting.md#profile-guided-builds) produces `build/pgo/hx`. Run `make test-pgo` to test that binary and `make install-pgo` to install it as `gooselix`.

### Reference tables

- [Commands you can run with `:` and their aliases](book/src/generated/typable-cmd.md)
- [Keybindable commands and their default keys by mode](book/src/generated/static-cmd.md)
- [Language support and default language servers](book/src/generated/lang-support.md)

## Configuration and grammars

The editor reads `$XDG_CONFIG_HOME/helix/config.toml` or `~/.config/helix/config.toml`. Use `-c FILE` for another config. Review a project's `.helix/` settings before using `:workspace-trust`. Changes to the local settings invalidate prior trust. Use `:workspace-untrust` to revoke it. The trust level, prompt and trusted paths always come from your user configuration, even in a trusted project.

In `editor.workspace-trust.trusted`, a `*` can match across directory boundaries. For example, `~/projects/*` also grants trust to `~/projects/example/nested`. Use an exact path to limit a grant to one workspace. An explicit `:workspace-exclude` overrides these patterns.

Press Tab in the command prompt to complete a command, flag, option, language or file name. Use `:get cursor-shape` to inspect the group, `:set cursor-shape.insert bar` to change one value, or `:toggle line-number absolute relative` to cycle. Use `:get` to see the JSON representation, including quotes around strings. Runtime changes last for this session.

Use `:show-clipboard-provider` to check clipboard support. Configure `editor.clipboard-provider` to use a platform tool, a custom copy/paste command, `"termcode"` for OSC 52 copying or `"none"` for internal registers. Terminal control sequences are disabled in headless mode.

To override the built-in languages, add a `languages.toml` file under `$XDG_CONFIG_HOME/helix/` or `~/.config/helix/`. Gooselix merges entries by name, then applies `gooselix/languages.toml` under the same configuration root and the trusted project's `.helix/languages.toml`. Use `:config-reload` to apply changes to open buffers. Overrides include extensions, path globs, shebangs, indentation, comment tokens, auto-pairs, text width, soft wrapping, rulers, word completion, external formatters, grammar aliases and language servers.

The distribution includes the fork’s language definitions, themes, Tree-sitter queries and tutor. Both `hx --tutor` and `:tutor` look for a file named `tutor` in the runtime directories before using the bundled copy. The lesson opens in a scratch buffer. Use `:write my-lesson.txt` to keep your edits.

For structural syntax features, fetch and compile the grammars you use. Fetching requires Git. The editor compiles grammars itself, without a C toolchain.

```sh
export GOOSELIX_GRAMMARS=rust,python,html,javascript
build/hx -g fetch
build/hx -g build
```

Use `--strict` with either grammar command to fail the command if any grammar fails. A checkout of another revision is removed and fetched again, including your own changes to it. These commands skip a project's `.helix/languages.toml` unless its current contents have been approved with `:workspace-trust`.

The default grammar directory is under `$XDG_CONFIG_HOME/gooselix/runtime` (normally `~/.config/gooselix/runtime`). Set `GOOSELIX_RUNTIME` to choose another location. `HELIX_RUNTIME` is the secondary installation override. The editor can [combine runtime files](docs/terminal.md#optional-grammars) from multiple locations, including your Helix configuration directory. Omitting the filter selects the grammar set in `languages.toml`. The Tree-sitter parser and query engine are ported to Goose and run in separate worker processes. Without the grammar of a file the editor colors it with a simple lexer, and commands for syntax nodes, symbols and text objects have nothing to work on, as in Helix.

## Noninteractive editing

`--keys` runs the same command dispatcher as the terminal. The default output is the final buffer. `--json` also reports directed selections as zero-based UTF-8 byte gaps, the primary index, mode, path, status, and modification state.

```sh
printf 'red red\n' | build/hx --keys '%sred<ret>cblue<esc>'
build/hx --json --keys 'ggw' src/main.goose
build/hx --strict --keys 'iHello<esc>:wq<ret>' greeting.txt
```

Use `:w --no-format` or `:w --no-code-actions` to skip that part of saving. For a rename in the current directory, use `:mv ./new-name`. The fork checks the supplied parent directory, so a bare filename has an empty parent. `:mv!` also creates missing parent directories. Both commands can replace a destination file.

Use `:encoding` to check the file encoding. Saving a character that the encoding cannot represent writes a decimal character reference to disk, as in Helix. For example, saving `β` as Windows-1252 writes `&#946;`. The buffer keeps the original character until you reload. Choose `:encoding utf-8` before saving to keep the character in the file.

Edits reach disk through write commands. Commands in `--keys` can execute programs and change files, so only supply trusted input.

## Development

The tests need Python 3.11 or newer. Run a single suite by its path, as in `make tests/cli.py`.

| Command | What it checks |
| --- | --- |
| `make check` | Goose type checking |
| `make docgen` | Regenerate the command, keybinding and language tables from Goose |
| `make xtask ARGS="theme-check"` | Check bundled themes and their inherited palettes |
| `make xtask ARGS="query-check rust python"` | Compile checkout queries using installed grammars |
| `make xtask ARGS="indent-check rust python"` | Check reindentation and typing against the original fixtures |
| `make xtask ARGS="highlight-check rust python"` | Verify exact syntax highlight names in the original fixtures |
| `make -j4 test` | Core, editor, rendering, real terminal sessions, files, local Git, LSP, DAP and review tests |
| `python3 -B tests/helix.py -v movement` | Detailed replay of selected upstream integration fixtures after building `build/test_cases` |
| `make test-buffers` | Replay [12,374 file sessions](docs/porting.md#file-backed-comparisons) covering panes, reads, saves, moves, encodings and EditorConfig |
| `make bench-words` | Compare serial and parallel word completion on 150,000 distinct words |
| `make bench-cursor` | Time cursor rasterization, individual terminal frames and full playback clips |
| `make bench-latency` | Measure terminal redraw time after individual inserts at the start and end of large files |
| `make test-large` | Edit and verify a 96 MiB file on x86-64 or 32 MiB on AArch64, then exercise file, encoding and history limits on a reduced build |
| `make test-grammars` | Networked integration with four pinned grammars |
| `make test-grammars-extended` | Networked integration with sixteen grammars, including injections and regex highlights |
| `make test-grammars-all` | Build all 301 default grammars and check the full syntax corpus (network access and several GiB of disk space) |

The offline suite uses Git, a shell, a pseudo-terminal, and local loopback sockets. Its 772 source integration cases come from the Rust test generators and also run with a Rust grammar after `make test-grammars`. Only initial state and inputs go into the Goose runner. A separate Python process compares the resulting text, selections, primary indices, and command messages. The [file-by-file source map](docs/module-map.md) links all 281 Rust files in the fork to their Goose counterparts, tests, or reasons for omission. [The porting notes](docs/porting.md) describe the source layout, generated fixtures, and optional live comparisons against the original Rust editor.

### Implementation guides

- [Editing core and differential testing](docs/core.md)
- [Terminal, themes, and syntax support](docs/terminal.md)
- [Language servers, debugging, Git and local review](docs/services.md)

## Compatibility

This is a working port under development. The Linux hosts target x86-64 and AArch64. macOS and Windows backends are outside the current build. The editor uses UTF-8 buffers with an incremental line index and transaction history. Performance on very large documents can differ from Helix’s Ropey implementation. The [build settings](docs/porting.md#building-and-debugging) determine the size limits for open buffers and undo history. The guides list the remaining differences in [the display](docs/terminal.md#known-differences-from-helix) and [language servers](docs/services.md#differences-from-the-fork). Run `--health` to see which tools are available locally.

The code and Helix-derived assets retain the [Mozilla Public License 2.0](LICENSE). Additional notices accompany the [themes](runtime/themes/licenses), [Unicode data](src/core/LICENSE.unicode), [encoding tables](src/view/LICENSE-encoding_rs), [encoding detection](src/view/LICENSE-chardetng), [regex data](src/core/search/LICENSE.regex), [diff algorithms](src/core/diff/LICENSE-APACHE), [Git library](src/git/LICENSE-gitoxide), [CSS color parser](src/term/ui/color/LICENSE-MIT), [polar color math](src/term/ui/color/LICENSE-Arm), [TOML grammar](src/loader/LICENSE-toml_parser), [LSP types](src/lsp_types/LICENSE-MIT), [Goose JSON tree](src/stdx/LICENSE-goose), [Tree-sitter](src/tree_sitter/LICENSE-tree-sitter), its scanners for [HTML](src/tree_sitter/scanners/LICENSE-tree-sitter-html), [YAML](src/tree_sitter/scanners/LICENSE-tree-sitter-yaml) and [Markdown](src/tree_sitter/scanners/LICENSE-tree-sitter-markdown), the grammars of its tests ([parser](tests/tree_sitter_core), [scanners](tests/tree_sitter_scanner)), and [wtime digest implementation](src/stdx/wtime/LICENSE-MIT).
