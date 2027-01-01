#!/bin/sh
# Install the pinned Linux build tools under .tools without changing the user's PATH.
set -eu
goose=v2026.6-35
wtime=v0.18.64
tools=$(dirname -- "$(readlink -f -- "$0")")/../.tools

# install REPO TAG ASSET SHA256 BINARY
install() {
    if [ ! -f "$tools/$3/$5" ]; then
        temp=$(mktemp -d "$tools/download.XXXXXX")
        trap 'rm -rf -- "$temp"' EXIT
        url=https://github.com/mewhhaha/$1/releases/download/$2/$3.tar.gz
        echo "Downloading $url"
        curl --fail --silent --show-error --location --proto =https --retry 3 -o "$temp/archive" "$url"
        echo "$4  $temp/archive" | sha256sum --check --status || {
            echo "SHA256 mismatch for $3" >&2
            sha256sum "$temp/archive" >&2
            exit 1
        }
        mkdir "$temp/extract"
        tar -xzf "$temp/archive" -C "$temp/extract"
        [ -f "$temp/extract/$5" ] || { echo "Missing $5 in $3" >&2; exit 1; }
        # A directory without the binary is left over from an incomplete install.
        rm -rf -- "$tools/$3"
        mv "$temp/extract" "$tools/$3"
        rm -rf -- "$temp"
    fi
    ln -sfn "../$3/$5" "$tools/bin/${5##*/}"
    echo ".tools/bin/${5##*/} $2"
}

if [ "$(uname -sm)" != "Linux x86_64" ]; then
    echo "The pinned goosew release is for Linux x86_64. Use make with a compatible local goosew and" \
         "wtime-aot, or cross-compile from x86_64 with make ARCH=aarch64." >&2
    exit 1
fi
mkdir -p "$tools/bin"
asset=goose-to-wasm-$goose-linux-x64
install goose-to-wasm "$goose" "$asset" \
    3031d5fd6b13976c18bf4c27ea1fca973a9f5c173fd15617305a548939081695 "$asset/bin/goosew"
install wtime "$wtime" "wtime-aot-$wtime-x86_64-unknown-linux-gnu" \
    f6e4558d54bc3c5685dcefefd57b246b3f464a2d158b866e3129b80c4e23aa08 wtime-aot
