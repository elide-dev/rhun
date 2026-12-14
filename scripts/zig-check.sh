#!/bin/sh
# Compare an isolated ReleaseSafe prototype with the shipped C policy.
set -eu
COSMO=${COSMO:-$(mise where github:jart/cosmopolitan)}
export PATH="$COSMO/bin:$PATH"
test "$(zig version)" = 0.16.0 || { echo 'Use Zig 0.16.0' >&2; exit 1; }
lib=$(zig env | sed -n 's/.*\.lib_dir = "\([^"]*\)".*/\1/p')
test -f "$lib/zig.h"
mkdir -p build/zig
zig fmt --check experiments/zig/path.zig
# This trial uses only fixed bytes, bool and a 64-bit length. Both Cosmo
# targets use the same layout. No OS bindings or target intrinsics cross over.
zig build-obj experiments/zig/path.zig -target x86_64-freestanding-none \
  -ofmt=c -O ReleaseSafe -femit-bin=build/zig/path.c
cosmocc -std=gnu11 -Os -Isrc -isystem "$lib" experiments/zig/check.c \
  build/zig/path.c -o build/zig/check.exe
python3 scripts/ephemeral.py build/zig/check.exe
sh build/zig/check.exe
