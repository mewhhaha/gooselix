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
SRC := $(shell find src -name '*.goose' ! -name 'test_*.goose') \
       theme.toml base16_theme.toml $(wildcard runtime/themes/*.toml) languages.toml \
       $(wildcard runtime/queries/*/*.scm src/core/syntax/*.c) \
       runtime/tutor src/view/whatwg.bin src/view/chardetng.bin src/tui/goose_highlights.scm src/term/usage.txt Makefile
UNITS := platform encoding transaction history languages core core_lines core_command_line core_fuzzy core_loader core_syntax \
         editor tui tui_color tui_preview tui_cursor grammar tree_sitter
TESTS := $(addprefix $(BUILD)/test_,$(UNITS) keys codecs detector paths core_walk core_parity core_workspace cases services)
RUN_FLAGS := --allow-files / --allow-env '*' --

.PHONY: all bootstrap clean check run test test-grammars test-grammars-extended install
.DELETE_ON_ERROR:
all: $(BUILD)/gooselix $(BUILD)/hx

bootstrap:
	$(PYTHON) -B scripts/bootstrap.py

$(BUILD):
	mkdir -p $@

$(BUILD)/host.wasm: host/$(HOST).goose host/$(HOST)/sys.goose host/linux.goose host/process.goose Makefile | $(BUILD)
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

$(BUILD)/test_%.wasm: src/test_%.goose $(SRC) | $(BUILD)
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@

$(BUILD)/test_%: $(BUILD)/test_%.wasm $(BUILD)/host.wasm
	$(WTIME_AOT) $< $(LINK_FLAGS) -o $@

check:
	$(GOOSEW) src/main.goose --check

run: $(BUILD)/gooselix
	$< $(ARGS)

test: check all $(TESTS)
	@set -e; for t in $(UNITS); do $(BUILD)/test_$$t $(RUN_FLAGS); done
	$(PYTHON) -B tests/core_walk.py
	$(PYTHON) -B tests/core_parity.py
	$(PYTHON) -B tests/core_prompt.py
	$(PYTHON) -B tests/core_workspace.py
	$(PYTHON) -B tests/windows.py
	$(PYTHON) -B tests/keys.py
	$(PYTHON) -B tests/codecs.py
	$(PYTHON) -B tests/detect_encoding.py
	$(PYTHON) -B tests/paths.py
	$(PYTHON) -B tests/tui_cursor.py
	$(PYTHON) -B tests/tui_themes.py
	$(PYTHON) -B tests/tui_entities.py
	$(PYTHON) -B tests/helix.py
	$(PYTHON) -B tests/cli.py
	$(PYTHON) -B tests/terminal.py
	$(PYTHON) -B tests/tui_protocol.py
	$(PYTHON) -B tests/services/hunks.py
	$(PYTHON) -B tests/services/integration.py
	$(PYTHON) -B tests/services/editor.py
	$(PYTHON) -B tests/services/review.py --editor $(BUILD)/hx

# Networked, optional tests with pinned native grammars.
test-grammars test-grammars-extended: all $(BUILD)/test_cases $(BUILD)/test_core_indent
	tests/tui_tree_sitter.sh $(if $(filter test-grammars-extended,$@),extended)
	GOOSELIX_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(BUILD)/test_core_indent $(RUN_FLAGS)
	GOOSELIX_RUNTIME="$(CURDIR)/build/ts_check/runtime" $(PYTHON) -B tests/helix.py
	+if [ "$@" = test-grammars-extended ]; then $(PYTHON) -B tests/core_syntax.py && $(PYTHON) -B tests/core_newlines.py && $(PYTHON) -B tests/core_editor.py && $(PYTHON) -B tests/core_inspect.py; fi

install: $(BUILD)/gooselix
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 $(BUILD)/gooselix $(BUILD)/gooselix.elf "$(DESTDIR)$(PREFIX)/bin/"

clean:
	$(RM) -r build
