#!/bin/sh
# Only the userspace decoder from XZ Embedded v2024-12-30. Shared by the
# freestanding APE, Apple and sanitizer builds, with no host liblzma linkage.
set -eu
. ./scripts/sources.sh
mkdir -p build
cd build
fetch xz-embedded.tar.gz https://codeload.github.com/tukaani-project/xz-embedded/tar.gz/ae63ae3a36ed01724674e8f3d750dc47bf125410 2dd3ad60d2a1c3fe39948bf977ddb977bc84bb92cc5f3b20b0dcae8faa619703
rm -rf xz
mkdir xz
tar -xf xz-embedded.tar.gz -C xz --strip-components=1
cp xz/linux/include/linux/xz.h xz/userspace/xz_config.h xz/linux/lib/xz/
touch xz/.ready
