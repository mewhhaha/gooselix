#!/bin/sh
# Appends files to an executable, then a list with the name, start and size of
# each, sorted by name, then the position of that list. src/stdx/bundle.goose
# reads them.
# usage: scripts/bundle.sh EXECUTABLE FILE...
set -eu
out=$1
shift
start=$(wc -c < "$out")
cat -- "$@" >> "$out"
list=$(wc -c < "$out")
{
    wc -c -- "$@" | awk -v at="$start" '$2 != "total" { print $2, at, $1; at += $1 }' | LC_ALL=C sort
    printf '%16d' "$list"
} >> "$out"
