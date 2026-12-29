GOOSEW ?= goosew
WTIME_AOT ?= wtime-aot
ARCH ?= $(shell uname -m)
ifeq ($(ARCH),x86_64)
BACKEND := x64
HOST := x64
else ifeq ($(ARCH),aarch64)
BACKEND := aarch64
HOST := arm64
else
$(error Unsupported Linux architecture $(ARCH))
endif
OPT ?= -O2
GOOSE_FLAGS = --target wasm-direct --wasm-memory64 --wasm-max-pages 16384 --wasm-sparse-stacks $(OPT)
HOST_FLAGS = --library --target wasm-direct --wasm-memory64 --wasm-max-pages 128 --wasm-fixed-regions --wasm-outline -O2
LINK_FLAGS = --backend $(BACKEND) --host build/host.wasm
SRC = $(shell find src -name '*.goose' ! -name 'test_*.goose') theme.toml $(wildcard base16_theme.toml runtime/themes/*.toml) src/tui/goose_highlights.scm $(wildcard runtime/queries/*/*.scm src/core/syntax/*.c) runtime/tutor languages.toml src/term/usage.txt
.PHONY: all clean check run
all: build/gooselix
build:
	mkdir -p build
build/host.wasm: host/$(HOST).goose host/$(HOST)/sys.goose host/linux.goose host/process.goose | build
	$(GOOSEW) $< $(HOST_FLAGS) -o $@
build/gooselix.wasm: src/main.goose $(SRC) | build
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@
build/gooselix.elf: build/gooselix.wasm build/host.wasm
	$(WTIME_AOT) $< $(LINK_FLAGS) -o $@.tmp
	mv $@.tmp $@
build/gooselix: scripts/gooselix build/gooselix.elf
	install -m 755 $< $@
	ln -sf gooselix build/hx
build/test_%.wasm: src/test_%.goose $(SRC) | build
	$(GOOSEW) $< $(GOOSE_FLAGS) -o $@
build/test_%: build/test_%.wasm build/host.wasm
	$(WTIME_AOT) $< $(LINK_FLAGS) -o $@
check:
	$(GOOSEW) src/main.goose --check
run: build/gooselix
	$< $(ARGS)
clean:
	rm -rf build
