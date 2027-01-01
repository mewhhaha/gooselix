#!/bin/sh
# Generate a host entry point with goosew's sparse Wasm64 stack size.
# Usage: host.sh SOURCE STACK_RESERVE TARGET
set -eu
source=$1 reserve=$2 target=$3
size=${reserve%[KMGTkmgt]}
case $size in ''|*[!0-9]*) echo "Invalid STACK_RESERVE '$reserve'" >&2; exit 1;; esac
case ${reserve#"$size"} in
    '') shift=0;; [Kk]) shift=10;; [Mm]) shift=20;; [Gg]) shift=30;; [Tt]) shift=40;;
esac
# goose-to-wasm docs/TARGET.md, Sparse Wasm64 data stacks.
page=65536
limit=$(((( size << shift) + page - 1) / page * page))
[ "$limit" -lt $((page * 2)) ] || limit=$((limit - page))
[ "$limit" -le 4294967295 ] || { echo "STACK_RESERVE can be at most 4G" >&2; exit 1; }
# Some tests run make too, at the same time.
tmp=$target.$$
mkdir -p "$(dirname -- "$target")"
{ cat "$source"; printf '\nexport fn hx_stack_limit() -> i64 { return %s; }\n' "$limit"; } > "$tmp"
# Keep the timestamp when nothing changed so that make has nothing to rebuild.
if cmp -s "$tmp" "$target"; then rm "$tmp"; else mv "$tmp" "$target"; fi
