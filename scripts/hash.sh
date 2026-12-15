#!/bin/sh
# Pinned compression functions for SHA-256 and the official BLAKE3 C library.
set -eu
. ./scripts/sources.sh
mkdir -p build
cd build
fetch sha-intrinsics-d037954.tar.gz https://codeload.github.com/noloader/SHA-Intrinsics/tar.gz/d03795497f3e4576083fc2cd8fe0b924f24d0bb2 6e3293fe21d1fbf62f5b9662250f072306de28efdcb8c90c5a575d357e048a3b
fetch blake3-1.8.9.tar.gz https://codeload.github.com/BLAKE3-team/BLAKE3/tar.gz/3d2992d47ca48a023da9f20dd458d1dadc3ab895 969b47fbfc84810c94626107b503327f2cb7a8c287cc8155947f47185a18a1f6
if [ -d hash ]; then rm -r hash; fi
mkdir -p hash/sha hash/blake3
tar -xf sha-intrinsics-d037954.tar.gz -C hash/sha --strip-components=1
tar -xf blake3-1.8.9.tar.gz -C hash/blake3 --strip-components=1
cd hash
{
  head -n 4 sha/sha256-x86.c
  head -n 4 sha/sha256-arm.c
  echo "BLAKE3 1.8.9"
  cat blake3/LICENSE_CC0
} >LICENSE

# A read or a curl callback can start at any byte alignment. Use NEON byte
# loads for the four message vectors, leaving the aligned state loads alone.
sed -E 's/vld1q_u32\(\(const uint32_t \*\)\(data \+ ([ 0-9]+)\)\)/vreinterpretq_u32_u8(vld1q_u8(data + \1))/' \
  sha/sha256-arm.c >sha256-arm.c
test "$(grep -c 'vld1q_u8(data' sha256-arm.c)" = 4

# Cosmocc builds both architectures in one invocation. Compile each upstream
# x86 kernel separately and constrain its instructions to that object alone.
kernel() {
  cat >"$1.c" <<EOF
#ifdef __x86_64__
#ifdef __clang__
#pragma clang attribute push(__attribute__((target("$2"))), apply_to = function)
#else
#pragma GCC target("$2")
#endif
#include <blake3_$1.c>
#ifdef __clang__
#pragma clang attribute pop
#endif
#endif
EOF
}
kernel sse2 sse2
kernel sse41 sse4.1
kernel avx2 avx2
kernel avx512 avx512f,avx512vl
touch .ready
