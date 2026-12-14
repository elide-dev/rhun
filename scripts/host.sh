#!/bin/sh
# Shared by sanitizer and fuzz builds. Keep native compiler-rt objects
# separate from the portable and Universal 2 release builds.
set -eu
. ./scripts/sources.sh

CC=${CC:-clang}
mkdir -p build/host
export HOST_FLAGS="-std=gnu11 -D_GNU_SOURCE -DRHUN_HOST -Isrc -Itests/host/include -Ibuild/host/tls/include"
SANITIZERS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all"
export HOST_LIBS="build/host/tls/library/libmbedcrypto.a -lz -lpthread"
if [ "$(uname)" = Linux ]; then
  # The C backend calls compiler-rt integer/float conversion helpers. Clang
  # otherwise defaults to libgcc on Linux, which may omit these symbols.
  HOST_LIBS="$HOST_LIBS --rtlib=compiler-rt"
  export ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}detect_leaks=1"
fi
export UBSAN_OPTIONS="${UBSAN_OPTIONS:+$UBSAN_OPTIONS:}print_stacktrace=1:halt_on_error=1"

# The compiler, instrumentation and pinned dependency recipe must match
# between the tests and instrumented mbedTLS. Never link the Cosmo archive.
(
  cd build/host
  "$CC" --version >compiler
  printf '%s\n' "$CC $SANITIZERS" >>compiler
  cksum compiler ../../scripts/sources.sh >config
  if ! cmp -s config .ready || [ ! -f tls/library/libmbedcrypto.a ]; then
    rm -f .ready
    if [ -f ../m.tar.bz2 ]; then
      cp ../m.tar.bz2 .
    fi
    prepare_tls
    make -s -j4 -C tls/library CC="$CC" CFLAGS="$SANITIZERS" libmbedcrypto.a
    mv config .ready
  fi
)
