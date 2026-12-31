# GNU Make. Use the private toolchain when bootstrapped or use commands on PATH.
GOOSEW ?= $(or $(wildcard .tools/bin/goosew),goosew)
WTIME_AOT ?= $(or $(wildcard .tools/bin/wtime-aot),wtime-aot)
PYTHON ?= python3
PREFIX ?= $(HOME)/.local
NATIVE := $(shell uname -m)
ARCH ?= $(NATIVE)
ifeq ($(ARCH),x86_64)
BACKEND := x64
HOST := x64
else ifeq ($(ARCH),aarch64)
BACKEND := aarch64
HOST := arm64
else
$(error Unsupported Linux architecture $(ARCH))
endif
BUILD := $(if $(filter $(ARCH),$(NATIVE)),build,build/$(ARCH))
OPT ?= -O2
# Sparse regions reserve virtual address space. Pages are committed on use.
STACK_RESERVE ?= $(if $(filter aarch64,$(ARCH)),64M,1G)
GOOSE_FLAGS = --target wasm-direct --wasm-memory64 --wasm-max-pages 16384 --wasm-sparse-stacks --wasm-stack-reserve $(STACK_RESERVE) $(OPT)
HOST_FLAGS = --library --target wasm-direct --wasm-memory64 --wasm-max-pages 128 --wasm-fixed-regions --wasm-outline -O2
LINK_FLAGS = --backend $(BACKEND) --host $(BUILD)/host.wasm
SRC := $(BUILD)/host-src/entry.goose $(shell find src -name '*.goose' ! -name 'test_*.goose') \
       theme.toml base16_theme.toml $(wildcard runtime/themes/*.toml) languages.toml \
       $(wildcard runtime/queries/*/*.scm src/tree_sitter/cc/*.txt) \
       runtime/tutor src/view/whatwg.bin src/view/chardetng.bin src/tui/goose_highlights.scm src/term/usage.txt Makefile
UNITS := platform encoding transaction history snapshot languages core core_lines core_command_line core_fuzzy core_loader core_syntax \
         editor tui tui_color tui_preview tui_cursor grammar tree_sitter
TESTS := $(addprefix $(BUILD)/test_,$(UNITS) keys codecs detector paths core_walk core_parity core_workspace cases config language_config parser_core scanner query worker services words writer lsp_types dap_types store git)
RUN_FLAGS := --allow-files / --allow-env '*' --
PGO := $(BUILD)/pgo
VARIANTS := $(BUILD)/native $(PGO)/instrumented $(PGO)

.PHONY: FORCE all xtask docgen bootstrap clean check run test test-buffers bench-words bench-completions bench-cursor bench-latency test-large test-limits test-grammars test-grammars-extended test-grammars-all install
.DELETE_ON_ERROR:
all: $(BUILD)/gooselix $(BUILD)/hx

bootstrap:
	$(PYTHON) -B scripts/bootstrap.py

$(BUILD):
	mkdir -p $@

# Keep the editor's size check in sync with --wasm-stack-reserve. The
# generator updates the timestamp only if the generated program changed.
$(BUILD)/host-src/entry.goose: host/$(HOST).goose scripts/host.py Makefile FORCE
	@$(PYTHON) -B scripts/host.py $< "$(STACK_RESERVE)" $@

$(BUILD)/host.wasm: $(BUILD)/host-src/entry.goose host/$(HOST)/sys.goose host/linux.goose host/process.goose Makefile
	cp -R host/$(HOST) host/linux.goose host/process.goose $(BUILD)/host-src/
	$(GOOSEW) $< $(HOST_FLAGS) -o $@

$(BUILD)/gooselix.wasm: src/main.goose $(SRC) | $(BUILD)
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@
	@grep -aq 'goose.reserve' $@ || { echo "Missing goose.reserve export for wtime" >&2; exit 1; }

$(BUILD)/gooselix.elf: $(BUILD)/gooselix.wasm $(BUILD)/host.wasm
	$(WTIME_AOT) $< $(LINK_FLAGS) -o $@.tmp
	mv $@.tmp $@

$(BUILD)/gooselix: scripts/gooselix $(BUILD)/gooselix.elf
	install -m 755 $< $@

$(BUILD)/hx: $(BUILD)/gooselix
	ln -sf gooselix $@

$(BUILD)/xtask.wasm: src/xtask.goose $(SRC) | $(BUILD)
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@

$(BUILD)/xtask: $(BUILD)/xtask.wasm $(BUILD)/host.wasm
	$(WTIME_AOT) $< $(LINK_FLAGS) -o $@

xtask: $(BUILD)/xtask
	$< $(RUN_FLAGS) $(ARGS)

docgen: $(BUILD)/xtask
	$< $(RUN_FLAGS) docgen

$(BUILD)/test_%.wasm: src/test_%.goose $(SRC) | $(BUILD)
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@

$(BUILD)/test_%: $(BUILD)/test_%.wasm $(BUILD)/host.wasm
	$(WTIME_AOT) $< $(LINK_FLAGS) -o $@

check:
	$(GOOSEW) src/main.goose --check

run: $(BUILD)/gooselix
	$< $(ARGS)

test: check all $(TESTS) $(BUILD)/xtask
	$(BUILD)/xtask $(RUN_FLAGS) docgen --check
	$(BUILD)/xtask $(RUN_FLAGS) theme-check
	GOOSELIX_XTASK="$(abspath $(BUILD)/xtask)" $(PYTHON) -B tests/xtask.py
	@set -e; for t in $(UNITS); do $(BUILD)/test_$$t $(RUN_FLAGS); done
	$(PYTHON) -B tests/pgo.py
	$(PYTHON) -B tests/history_changes.py --binary $(BUILD)/test_snapshot
	$(PYTHON) -B tests/core_walk.py
	$(PYTHON) -B tests/editorconfig.py --binary $(BUILD)/test_core_walk
	$(PYTHON) -B tests/workspace_trust.py --binary $(BUILD)/test_core_walk
	$(PYTHON) -B tests/core_parity.py
	$(PYTHON) -B tests/core_branch_search.py
	$(PYTHON) -B tests/search_commands.py
	$(PYTHON) -B tests/core_prompt.py
	$(PYTHON) -B tests/core_workspace.py
	$(PYTHON) -B tests/windows.py
	$(PYTHON) -B tests/unicode_editing.py
	$(PYTHON) -B tests/configuration.py --binary $(BUILD)/test_config
	$(PYTHON) -B tests/config_errors.py
	$(PYTHON) -B tests/language_config.py --binary $(BUILD)/test_language_config
	$(PYTHON) -B tests/grammar_config.py --binary $(BUILD)/test_grammar
	$(PYTHON) -B tests/lsp_roots.py --binary $(BUILD)/test_language_config
	$(PYTHON) -B tests/language_detection.py --binary $(BUILD)/test_languages
	$(PYTHON) -B tests/query_inheritance.py --binary $(BUILD)/test_tree_sitter
	$(PYTHON) -B tests/tree_sitter_core.py --binary $(BUILD)/test_parser_core
	$(PYTHON) -B tests/tree_sitter_scanner.py --binary $(BUILD)/test_scanner
	$(PYTHON) -B tests/tree_sitter_query.py --binary $(BUILD)/test_query
	$(PYTHON) -B tests/tree_sitter_worker.py --binary $(BUILD)/test_worker
	$(PYTHON) -B tests/keys.py
	$(PYTHON) -B tests/debug_text.py
	$(PYTHON) -B tests/codecs.py
	$(PYTHON) -B tests/detect_encoding.py
	$(PYTHON) -B tests/paths.py
	$(PYTHON) -B tests/tui_cursor.py
	$(PYTHON) -B tests/tui_color.py
	$(PYTHON) -B tests/tui_cursor_frames.py
	$(PYTHON) -B tests/tui_themes.py
	$(PYTHON) -B tests/tui_aliases.py
	$(PYTHON) -B tests/tui_formatter.py
	$(PYTHON) -B tests/tui_markdown.py
	$(PYTHON) -B tests/tui_entities.py
	$(PYTHON) -B tests/helix.py
	$(PYTHON) -B tests/cli.py
	$(PYTHON) -B tests/health.py --quick --binary $(BUILD)/hx
	$(PYTHON) -B tests/grammars.py
	$(PYTHON) -B tests/startup.py
	$(PYTHON) -B tests/exit_status.py
	$(PYTHON) -B tests/shell.py
	$(PYTHON) -B tests/workspace_sessions.py
	$(PYTHON) -B tests/picker_paths.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/path_completion.py
	$(PYTHON) -B tests/buffers.py --quick
	$(PYTHON) -B tests/permissions.py
	$(PYTHON) -B tests/repeat.py
	$(PYTHON) -B tests/language_editing.py
	GOOSELIX_WRITER_BIN="$(abspath $(BUILD)/test_writer)" $(PYTHON) -B tests/writes.py
	$(PYTHON) -B tests/terminal.py
	$(PYTHON) -B tests/tui_protocol.py
	$(PYTHON) -B tests/frames.py
	$(PYTHON) -B tests/prompt_paths.py
	$(PYTHON) -B tests/lsp_types.py
	$(PYTHON) -B tests/dap_types.py --binary $(BUILD)/test_dap_types
	$(PYTHON) -B tests/lsp_arguments.py --binary $(BUILD)/test_services
	$(PYTHON) -B tests/lsp_files.py --binary $(BUILD)/test_services
	$(PYTHON) -B tests/lsp_progress.py --binary $(BUILD)/test_services
	$(PYTHON) -B tests/lsp_client_requests.py --binary $(BUILD)/test_services
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_commands.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_templates.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_progress.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_threads.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_breakpoints.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_positions.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_variables.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" $(PYTHON) -B tests/dap_packets.py
	$(PYTHON) -B tests/services/words.py
	$(PYTHON) -B tests/services/hunks.py
	$(PYTHON) -B tests/services/diagnostic_sources.py
	$(PYTHON) -B tests/services/git_filters.py --binary $(BUILD)/test_store
	$(PYTHON) -B tests/services/git_store.py --binary $(BUILD)/test_store
	$(PYTHON) -B tests/services/git_library.py --binary $(BUILD)/test_git
	$(PYTHON) -B tests/services/git_clean.py --binary $(BUILD)/test_git
	$(PYTHON) -B tests/services/rename_similarity.py --binary $(BUILD)/test_git
	$(PYTHON) -B tests/services/snippets.py
	$(PYTHON) -B tests/services/integration.py
	$(PYTHON) -B tests/services/debug_sessions.py
	$(PYTHON) -B tests/services/workspace_edits.py
	$(PYTHON) -B tests/services/language_commands.py
	$(PYTHON) -B tests/services/completion_menu.py
	$(PYTHON) -B tests/services/initialize_roots.py
	$(PYTHON) -B tests/services/save_kinds.py
	$(PYTHON) -B tests/services/file_watchers.py
	$(PYTHON) -B tests/services/diagnostic_positions.py
	$(PYTHON) -B tests/services/yank_diagnostic.py
	$(PYTHON) -B tests/services/workspace_commands.py
	$(PYTHON) -B tests/services/editor.py
	$(PYTHON) -B tests/services/history_steps.py
	$(PYTHON) -B tests/services/transactions.py
	$(PYTHON) -B tests/services/bursts.py
	$(PYTHON) -B tests/services/resource_sequences.py
	$(PYTHON) -B tests/services/review.py --editor $(BUILD)/hx

LARGE_MIB ?= $(if $(filter aarch64,$(ARCH)),32,96)
test-limits:
	$(MAKE) BUILD="$(BUILD)/small" STACK_RESERVE=16M all "$(BUILD)/small/test_services" "$(BUILD)/small/test_core_walk"
	$(PYTHON) -B tests/workspace_trust.py --large --binary "$(BUILD)/small/test_core_walk"
	GOOSELIX_TEST_BIN="$(abspath $(BUILD)/small/hx)" $(PYTHON) -B tests/grammars.py GrammarCLI.test_large_header
	GOOSELIX_TEST_BIN="$(abspath $(BUILD)/small/hx)" $(PYTHON) -B tests/limits.py
	GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/small/test_services)" $(PYTHON) -B tests/services/transport.py
	GOOSELIX_TEST_BIN="$(abspath $(BUILD)/small/hx)" GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/small/test_services)" \
	    $(PYTHON) -B tests/path_completion.py

test-buffers: all
	GOOSELIX_TEST_BIN="$(abspath $(BUILD)/hx)" $(PYTHON) -B tests/buffers.py

bench-words: $(BUILD)/test_word_perf
	$(BUILD)/test_word_perf $(RUN_FLAGS)

bench-completions: $(BUILD)/test_completion_perf
	$< $(RUN_FLAGS)

bench-cursor: $(BUILD)/test_cursor_perf
	$<

bench-latency: all
	GOOSELIX_TEST_BIN="$(abspath $(BUILD)/hx)" $(PYTHON) -B tests/latency.py --size-mib $(filter-out $(LARGE_MIB),1 8 32) $(LARGE_MIB)

test-large: all test-limits
	GOOSELIX_TEST_BIN="$(abspath $(BUILD)/hx)" $(PYTHON) -B tests/large.py --size-mib $(LARGE_MIB)

# Networked, optional tests with pinned grammars.
test-grammars test-grammars-extended: all $(BUILD)/test_cases $(BUILD)/test_core_indent $(BUILD)/xtask
	tests/tui_tree_sitter.sh $(if $(filter test-grammars-extended,$@),extended)
	GOOSELIX_XTASK="$(abspath $(BUILD)/xtask)" GOOSELIX_TEST_GRAMMAR_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(PYTHON) -B tests/xtask.py
	GOOSELIX_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(BUILD)/xtask $(RUN_FLAGS) query-check
	GOOSELIX_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(BUILD)/xtask $(RUN_FLAGS) indent-check rust python javascript jsx $(if $(filter test-grammars-extended,$@),bash css go html json jsonc lua toml tsx typescript yaml)
	GOOSELIX_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(BUILD)/xtask $(RUN_FLAGS) highlight-check rust python javascript jsx $(if $(filter test-grammars-extended,$@),bash go lua tsx typescript)
	GOOSELIX_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(BUILD)/test_core_indent $(RUN_FLAGS)
	GOOSELIX_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(PYTHON) -B tests/helix.py
	$(PYTHON) -B tests/reference_spans.py --goose "$(BUILD)/xtask" --runtime "$(CURDIR)/build/ts_check/runtime"
	if [ "$@" = test-grammars-extended ]; then $(PYTHON) -B tests/language_editing.py --runtime "$(CURDIR)/build/ts_check/runtime"; fi
	+if [ "$@" = test-grammars-extended ]; then $(PYTHON) -B tests/core_syntax.py && $(PYTHON) -B tests/core_newlines.py && $(PYTHON) -B tests/core_editor.py && $(PYTHON) -B tests/core_inspect.py; fi

# Use a separate runtime so the four- and sixteen-grammar runs stay reproducible.
ALL_RUNTIME ?= $(abspath $(BUILD)/ts_all/runtime)
test-grammars-all: export GOOSELIX_RUNTIME = $(ALL_RUNTIME)
test-grammars-all: export XDG_CONFIG_HOME = $(abspath $(BUILD)/ts_all/config)
test-grammars-all: export GOOSELIX_GRAMMARS =
test-grammars-all: all $(BUILD)/xtask $(BUILD)/test_cases
	$(BUILD)/hx --strict -g fetch
	$(BUILD)/hx --strict -g build
	$(BUILD)/xtask $(RUN_FLAGS) query-check
	$(PYTHON) -B tests/grammar_corpus.py --goose "$(BUILD)/xtask" --runtime "$(ALL_RUNTIME)"
	$(PYTHON) -B tests/reference_spans.py --goose "$(BUILD)/xtask" --runtime "$(ALL_RUNTIME)"
	$(PYTHON) -B tests/grammar_editing.py --runtime "$(ALL_RUNTIME)"
	+$(PYTHON) -B tests/grammar_nodes.py --runtime "$(ALL_RUNTIME)"

install: $(BUILD)/gooselix
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 $(BUILD)/gooselix $(BUILD)/gooselix.elf "$(DESTDIR)$(PREFIX)/bin/"

# Native and profile-guided builds keep the portable launcher intact.
# The WTPGO2 header binds the collected counters to this exact Wasm module.
.PHONY: native pgo-build pgo-train pgo-merge pgo test-pgo install-native install-pgo
native: $(BUILD)/native/hx
pgo-build: $(PGO)/instrumented/hx
pgo-train: $(PGO)/merged.wtpgo
pgo-merge: pgo-build
	$(PYTHON) -B contrib/pgo.py merge "$(PGO)"
pgo: $(PGO)/hx

$(BUILD)/native/gooselix.elf: $(BUILD)/gooselix.wasm $(BUILD)/host.wasm
	mkdir -p "$(@D)"
	$(WTIME_AOT) $< $(LINK_FLAGS) --target-cpu native -o "$@.tmp"
	mv "$@.tmp" "$@"

$(PGO)/instrumented/gooselix.elf: $(BUILD)/gooselix.wasm $(BUILD)/host.wasm
	mkdir -p "$(@D)"
	$(WTIME_AOT) $< $(LINK_FLAGS) --target-cpu native --pgo-gen "$(abspath $(PGO)/session.wtpgo)" -o "$@.tmp"
	mv "$@.tmp" "$@"

$(PGO)/merged.wtpgo: $(PGO)/instrumented/hx contrib/pgo.py
	$(PYTHON) -B contrib/pgo.py train "$(PGO)"

$(PGO)/gooselix.elf: $(BUILD)/gooselix.wasm $(BUILD)/host.wasm $(PGO)/merged.wtpgo
	$(WTIME_AOT) $< $(LINK_FLAGS) --target-cpu native --pgo-use "$(PGO)/merged.wtpgo" -o "$@.tmp"
	mv "$@.tmp" "$@"

$(addsuffix /gooselix,$(VARIANTS)): %/gooselix: scripts/gooselix %/gooselix.elf
	install -m 755 $< "$@"

$(addsuffix /hx,$(VARIANTS)): %/hx: %/gooselix
	ln -sf gooselix "$@"

test-pgo: pgo
	GOOSELIX_TEST_BIN="$(abspath $(PGO)/hx)" $(PYTHON) -B tests/cli.py
	GOOSELIX_TEST_BIN="$(abspath $(PGO)/hx)" $(PYTHON) -B tests/terminal.py
	GOOSELIX_TEST_BIN="$(abspath $(PGO)/hx)" $(PYTHON) -B tests/services/editor.py

install-native: native
install-pgo: pgo
install-native install-pgo:
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 $(BUILD)/$</gooselix $(BUILD)/$</gooselix.elf "$(DESTDIR)$(PREFIX)/bin/"

clean:
	$(RM) -r build
