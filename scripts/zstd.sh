#!/bin/sh
# Build only the portable decompressor, with no host libzstd or zstd command.
set -eu
. ./scripts/sources.sh
mkdir -p build
cd build
fetch zstd-1.6.0.tar.gz https://github.com/meta/zstd/releases/download/v1.6.0/zstd-1.6.0.tar.gz 2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8
rm -rf zstd
mkdir zstd
tar -xf zstd-1.6.0.tar.gz -C zstd --strip-components=1
(
  cd zstd/build/single_file_libs
  python3 combine.py -r ../../lib -x legacy/zstd_legacy.h -o ../../lib/zstddeclib.c zstddeclib-in.c
)
touch zstd/.ready
