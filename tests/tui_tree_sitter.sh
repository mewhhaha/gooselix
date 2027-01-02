#!/bin/sh
# Optional real-grammar integration tests. Keep all downloads and binaries
# in the build tree. "make test" never needs a network connection.
set -eu
cd "$(dirname "$0")/.."
export GOOSE_HELIX_RUNTIME="$PWD/build/ts_check/runtime"
export XDG_CONFIG_HOME="$PWD/build/ts_check/config"
make build/test_grammar build/test_tree_sitter build/test_tui build/test_tui_preview
run_test() {
    executable=$1
    shift
    "build/test_$executable" --allow-files / --allow-env '*' -- "$@"
}
run_test grammar fetch
run_test grammar build
if [ "${1-}" = extended ]; then
    extra=typescript,tsx,markdown,markdown_inline,css,json,go,bash,toml,yaml,lua,regex
    run_test grammar fetch "$extra"
    run_test grammar build "$extra"
    run_test tree_sitter integration extended
    make BUILD=build/small STACK_RESERVE=16M build/small/test_tree_sitter
    build/small/test_tree_sitter --allow-files / --allow-env '*' -- limits
else
    run_test tree_sitter integration
fi
run_test tui
run_test tui_preview
