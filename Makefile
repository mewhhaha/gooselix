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
# Sparse regions reserve virtual address space. Pages are committed on use. With at
# most 256M for each array, goosew gives all of them only 16 GiB together, unless
# MAX_PAGES allows the 512 GiB that wtime-aot has room for.
STACK_RESERVE ?= $(if $(filter aarch64,$(ARCH)),257M,1G)
# goosew would otherwise compile what its new compiler refuses with the old one, into slower code.
GOOSE_FLAGS = --compiler gosling-only --target wasm-direct --wasm-memory64 --wasm-sparse-stacks --wasm-stack-reserve $(STACK_RESERVE) $(MAX_PAGES:%=--wasm-max-pages %) $(OPT)
HOST_FLAGS = --library --target wasm-direct --wasm-memory64 --wasm-max-pages 128 --wasm-fixed-regions --wasm-outline -O2
# The linker would otherwise choose the instructions of this machine, and the
# program would refuse to start on an older one. make native does choose them.
TARGET_CPU ?= $(if $(filter x86_64,$(ARCH)),generic)
LINK_FLAGS = --backend $(BACKEND) --host $(BUILD)/host.wasm $(if $(TARGET_CPU),--target-cpu $(TARGET_CPU))
# wtime-aot --whole-program makes edits with many cursors 10 to 18 % faster. Add
# it with the next release: up to v0.18.64 some functions with several results
# then return a wrong one (https://github.com/mewhhaha/wtime/pull/184).
EDITOR_FLAGS = $(LINK_FLAGS)
SRC := $(BUILD)/host-src/entry.goose $(shell find src -name '*.goose' ! -name 'test_*.goose') \
       $(wildcard src/tree_sitter/cc/*.txt) src/view/chardetng.bin src/term/usage.txt Makefile
# Files that the program reads from its own executable. See src/stdx/bundle.goose.
BUNDLE := theme.toml base16_theme.toml languages.toml runtime/tutor src/view/whatwg.bin src/tui/goose_highlights.scm \
          $(wildcard runtime/themes/*.toml runtime/queries/*/*.scm)
PARTS := $(BUILD)/host.wasm scripts/bundle.sh $(BUNDLE)
# Links the first prerequisite with the flags in $(1).
define link
	$(WTIME_AOT) $< $(1) -o "$@.tmp"
	@scripts/bundle.sh "$@.tmp" $(BUNDLE)
	mv "$@.tmp" "$@"
endef
UNITS := platform encoding transaction live_text history snapshot languages core core_lines core_command_line core_fuzzy core_search core_loader core_syntax \
         editor tui tui_color tui_preview tui_cursor grammar tree_sitter
TESTS := $(addprefix $(BUILD)/test_,$(UNITS) keys codecs detector paths core_walk core_parity core_workspace cases config language_config parser_core scanner query worker services words writer lsp_types dap_types store git)
RUN_FLAGS := --allow-files / --allow-env '*' --
PGO := $(BUILD)/pgo
VARIANTS := $(BUILD)/native $(PGO)/instrumented $(PGO)

.PHONY: FORCE all xtask docgen bootstrap clean check run test test-buffers bench-words bench-completions bench-cursor bench-latency test-large test-limits test-grammars test-grammars-extended test-grammars-all install
.DELETE_ON_ERROR:
# Keep the modules so a second test run has nothing to compile.
.PRECIOUS: $(BUILD)/test_%.wasm
all: $(BUILD)/gooselix $(BUILD)/hx

bootstrap:
	scripts/bootstrap.sh

$(BUILD):
	mkdir -p $@

# Keep the editor's size check in sync with --wasm-stack-reserve. The
# generator updates the timestamp only if the generated program changed.
$(BUILD)/host-src/entry.goose: host/$(HOST).goose scripts/host.sh Makefile FORCE
	@scripts/host.sh $< "$(STACK_RESERVE)" $@

$(BUILD)/host.wasm: $(BUILD)/host-src/entry.goose host/$(HOST)/sys.goose host/linux.goose host/process.goose Makefile
	cp -R host/$(HOST) host/linux.goose host/process.goose $(BUILD)/host-src/
	$(GOOSEW) $< $(HOST_FLAGS) -o $@

$(BUILD)/gooselix.wasm: src/main.goose $(SRC) | $(BUILD)
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@

$(BUILD)/gooselix: $(BUILD)/gooselix.wasm $(PARTS)
	$(call link,$(EDITOR_FLAGS))

$(BUILD)/hx: $(BUILD)/gooselix
	ln -sf gooselix $@

$(BUILD)/xtask.wasm: src/xtask.goose $(SRC) | $(BUILD)
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@

$(BUILD)/xtask: $(BUILD)/xtask.wasm $(PARTS)
	$(call link,$(LINK_FLAGS))

xtask: $(BUILD)/xtask
	$< $(RUN_FLAGS) $(ARGS)

docgen: $(BUILD)/xtask
	$< $(RUN_FLAGS) docgen

$(BUILD)/test_%.wasm: src/test_%.goose $(SRC) | $(BUILD)
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@

$(BUILD)/test_%: $(BUILD)/test_%.wasm $(PARTS)
	$(call link,$(LINK_FLAGS))

check:
	$(GOOSEW) src/main.goose --check

run: $(BUILD)/gooselix
	$< $(ARGS)

# Each suite is a target of its own, so `make -j4 test` runs several at once and
# `make tests/cli.py` runs one. SUITE_ARGS holds the arguments each needs.
SUITES := tests/xtask.py tests/pgo.py tests/history_changes.py tests/core_walk.py tests/editorconfig.py \
          tests/workspace_trust.py tests/core_parity.py tests/core_branch_search.py tests/search_commands.py \
          tests/core_prompt.py tests/core_workspace.py tests/windows.py tests/unicode_editing.py \
          tests/configuration.py tests/config_errors.py tests/language_config.py tests/grammar_config.py \
          tests/lsp_roots.py tests/language_detection.py tests/query_inheritance.py \
          tests/tree_sitter_core.py tests/tree_sitter_scanner.py tests/tree_sitter_query.py \
          tests/tree_sitter_worker.py tests/pending_colors.py tests/keys.py tests/debug_text.py tests/codecs.py \
          tests/detect_encoding.py tests/paths.py tests/tui_cursor.py tests/tui_color.py \
          tests/tui_cursor_frames.py tests/tui_themes.py tests/tui_aliases.py tests/tui_formatter.py \
          tests/tui_markdown.py tests/tui_entities.py tests/helix.py tests/cli.py tests/health.py \
          tests/grammars.py tests/grammar_commands.py tests/startup.py tests/exit_status.py tests/shell.py tests/workspace_sessions.py \
          tests/picker_paths.py tests/path_completion.py tests/buffers.py tests/permissions.py \
          tests/repeat.py tests/language_editing.py tests/writes.py tests/terminal.py tests/tui_protocol.py \
          tests/frames.py tests/prompt_paths.py tests/lsp_types.py tests/dap_types.py tests/lsp_arguments.py \
          tests/lsp_files.py tests/lsp_progress.py tests/lsp_client_requests.py tests/dap_commands.py \
          tests/dap_templates.py tests/dap_progress.py tests/dap_threads.py tests/dap_breakpoints.py \
          tests/dap_positions.py tests/dap_variables.py tests/dap_packets.py tests/services/words.py \
          tests/services/hunks.py tests/services/diagnostic_sources.py tests/services/git_filters.py \
          tests/services/git_store.py tests/services/git_damage.py tests/services/git_library.py \
          tests/services/git_clean.py tests/services/rename_similarity.py tests/services/snippets.py tests/services/integration.py \
          tests/services/debug_sessions.py tests/services/workspace_edits.py \
          tests/services/git_commands.py tests/services/language_commands.py tests/services/completion_menu.py \
          tests/services/initialize_roots.py tests/services/save_kinds.py tests/services/file_watchers.py \
          tests/services/diagnostic_positions.py tests/services/yank_diagnostic.py \
          tests/services/workspace_commands.py tests/services/editor.py tests/services/history_steps.py \
          tests/services/transactions.py tests/services/bursts.py tests/services/resource_sequences.py \
          tests/services/review.py tests/services/status.py tests/services/transport.py \
          tests/services/background.py tests/services/multiple.py tests/services/documents.py \
          tests/services/workspaces.py tests/services/sessions.py tests/services/diagnostics.py \
          tests/services/save.py tests/services/async_save.py
UNIT_RUNS := $(addprefix run-,$(UNITS))
.PHONY: $(SUITES) $(UNIT_RUNS) test-registry
tests/history_changes.py: SUITE_ARGS = --binary $(BUILD)/test_snapshot
tests/editorconfig.py tests/workspace_trust.py: SUITE_ARGS = --binary $(BUILD)/test_core_walk
tests/configuration.py: SUITE_ARGS = --binary $(BUILD)/test_config
tests/language_config.py tests/lsp_roots.py: SUITE_ARGS = --binary $(BUILD)/test_language_config
tests/grammar_config.py: SUITE_ARGS = --binary $(BUILD)/test_grammar
tests/language_detection.py: SUITE_ARGS = --binary $(BUILD)/test_languages
tests/query_inheritance.py: SUITE_ARGS = --binary $(BUILD)/test_tree_sitter
tests/tree_sitter_core.py: SUITE_ARGS = --binary $(BUILD)/test_parser_core
tests/tree_sitter_scanner.py: SUITE_ARGS = --binary $(BUILD)/test_scanner
tests/tree_sitter_query.py: SUITE_ARGS = --binary $(BUILD)/test_query
tests/tree_sitter_worker.py: SUITE_ARGS = --binary $(BUILD)/test_worker
tests/health.py: SUITE_ARGS = --quick --binary $(BUILD)/hx
tests/buffers.py: SUITE_ARGS = --quick
tests/dap_types.py: SUITE_ARGS = --binary $(BUILD)/test_dap_types
tests/lsp_arguments.py tests/lsp_files.py tests/lsp_progress.py tests/lsp_client_requests.py: SUITE_ARGS = --binary $(BUILD)/test_services
tests/services/git_filters.py tests/services/git_store.py tests/services/git_damage.py: SUITE_ARGS = --binary $(BUILD)/test_store
tests/services/git_library.py tests/services/git_clean.py tests/services/rename_similarity.py: SUITE_ARGS = --binary $(BUILD)/test_git
tests/services/review.py: SUITE_ARGS = --editor $(BUILD)/hx
SUITE_ENV := GOOSELIX_XTASK="$(abspath $(BUILD)/xtask)" GOOSELIX_TEST_SERVICES="$(abspath $(BUILD)/test_services)" \
             GOOSELIX_WRITER_BIN="$(abspath $(BUILD)/test_writer)"

$(SUITES): all $(TESTS) $(BUILD)/xtask
	$(SUITE_ENV) $(PYTHON) -B $@ $(SUITE_ARGS)

$(UNIT_RUNS): run-%: $(BUILD)/test_%
	$< $(RUN_FLAGS)

test-registry: $(BUILD)/xtask
	$< $(RUN_FLAGS) docgen --check
	$< $(RUN_FLAGS) theme-check

# A build with small stacks must at least start. test-limits covers the rest.
.PHONY: test-small
test-small:
	+$(MAKE) BUILD="$(BUILD)/small" STACK_RESERVE=16M MAX_PAGES=8388608 all
	$(BUILD)/small/hx --version

test: check test-registry test-small $(UNIT_RUNS) $(SUITES)

LARGE_MIB ?= 96
test-limits:
	$(MAKE) BUILD="$(BUILD)/small" STACK_RESERVE=16M MAX_PAGES=8388608 all "$(BUILD)/small/test_services" "$(BUILD)/small/test_core_walk"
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
	install -m 755 $(BUILD)/gooselix "$(DESTDIR)$(PREFIX)/bin/"

# Native and profile-guided builds have their own directories.
# The WTPGO2 header binds the collected counters to this exact Wasm module.
.PHONY: native pgo-build pgo-train pgo-merge pgo test-pgo install-native install-pgo
native: $(BUILD)/native/hx
pgo-build: $(PGO)/instrumented/hx
pgo-train: $(PGO)/merged.wtpgo
pgo-merge: pgo-build
	$(PYTHON) -B contrib/pgo.py merge "$(PGO)"
pgo: $(PGO)/hx

$(addsuffix /gooselix,$(VARIANTS)): private TARGET_CPU = native

$(BUILD)/native/gooselix: $(BUILD)/gooselix.wasm $(PARTS)
	mkdir -p "$(@D)"
	$(call link,$(EDITOR_FLAGS))

$(PGO)/instrumented/gooselix: $(BUILD)/gooselix.wasm $(PARTS)
	mkdir -p "$(@D)"
	$(call link,$(EDITOR_FLAGS) --pgo-gen "$(abspath $(PGO)/session.wtpgo)")

$(PGO)/merged.wtpgo: $(PGO)/instrumented/hx contrib/pgo.py
	$(PYTHON) -B contrib/pgo.py train "$(PGO)"

$(PGO)/gooselix: $(BUILD)/gooselix.wasm $(PARTS) $(PGO)/merged.wtpgo
	$(call link,$(EDITOR_FLAGS) --pgo-use "$(PGO)/merged.wtpgo")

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
	install -m 755 $(BUILD)/$</gooselix "$(DESTDIR)$(PREFIX)/bin/"

clean:
	$(RM) -r build
