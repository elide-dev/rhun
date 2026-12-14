#!/bin/sh
set -eu
kind=$1
out=$2
sh scripts/emit.sh "$kind" "$out.c"
lib=$(zig env | sed -n 's/.*\.lib_dir = "\([^"]*\)".*/\1/p')
test -f "$lib/zig.h"
# zig.h declares freestanding libc calls itself. Never mix its definitions
# with the native SDK or Cosmopolitan headers in this translation unit.
set -- -std=gnu11 -Os -fno-builtin -fno-strict-aliasing -isystem "$lib" -c "$out.c" -o "$out"
if [ "$kind" = gui ]; then
  exec /usr/bin/clang -ffreestanding -Wno-incompatible-pointer-types -mmacosx-version-min=12.0 "$@"
fi
if [ "$kind" = macos ]; then
  exec /usr/bin/clang -ffreestanding -Wno-incompatible-pointer-types -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 "$@"
fi
COSMO=${COSMO:-$(mise where github:jart/cosmopolitan)}
exec "$COSMO/bin/cosmocc" -Isrc/zig-include "$@"
