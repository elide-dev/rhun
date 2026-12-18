#!/bin/sh
set -eu
. ./scripts/host.sh
if [ ! build/xz/.ready -nt scripts/xz.sh ]; then sh scripts/xz.sh; fi
if [ ! build/zstd/.ready -nt scripts/zstd.sh ]; then sh scripts/zstd.sh; fi
if [ ! build/deflate/.ready -nt scripts/deflate.sh ]; then sh scripts/deflate.sh; fi
if [ ! build/zlib-ng/.ready -nt scripts/zlib-ng.sh ]; then sh scripts/zlib-ng.sh; fi

# Instrument the same ReleaseSafe Zig code as the signed stage, including
# the C backend's bounds and overflow checks. Keep zig.h and platform headers
# in separate translation units, just like the portable build.
sh scripts/emit.sh host build/host/check.c
lib=$(zig env | sed -n 's/.*\.lib_dir = "\([^"]*\)".*/\1/p')
test -f "$lib/zig.h"
# shellcheck disable=SC2086
"$CC" $SANITIZERS -std=gnu11 -fno-builtin -fno-strict-aliasing \
  -Wno-incompatible-pointer-types -isystem "$lib" -c build/host/check.c -o build/host/check.o
# shellcheck disable=SC2086
"$CC" $HOST_FLAGS $SANITIZERS -isystem build/xz/linux/lib/xz -isystem build/zstd/lib \
  -fno-strict-aliasing -isystem build/deflate -isystem build/zlib-ng -DREQUIRE_SIGNATURE -o build/host/check \
  tests/host/check.c build/host/check.o src/runtime_abi.c src/ui_abi.c \
  src/os_abi.c src/crypto_abi.c src/archive_abi.c src/fast_zip.c src/inflate_ng.c $HOST_LIBS -lm
case "${1:-unit}" in
  unit)
    python3 tests/host/check.py
    RHUN_ZIP_HOST=1 python3 tests/fast_zip.py
    RHUN_TAR_HOST=1 python3 tests/tar.py
    ;;
  fuzz) python3 tests/host/fuzz.py ;;
  *) echo 'usage: sh scripts/sanitize.sh [unit|fuzz]' >&2; exit 2 ;;
esac
