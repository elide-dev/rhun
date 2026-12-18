#!/bin/sh
# Native (zng_*) API so Cosmopolitan can still use its own zlib internally.
set -eu
. ./scripts/sources.sh
mkdir -p build
cd build
fetch zlib-ng-2.3.3.tar.gz https://codeload.github.com/zlib-ng/zlib-ng/tar.gz/refs/tags/2.3.3 f9c65aa9c852eb8255b636fd9f07ce1c406f061ec19a2e7d508b318ca0c907d1
rm -rf zlib-ng
mkdir zlib-ng
tar -xf zlib-ng-2.3.3.tar.gz -C zlib-ng --strip-components=1
cd zlib-ng
cp zconf-ng.h.in zconf-ng.h
sed 's/@ZLIB_SYMBOL_PREFIX@//g' zlib-ng.h.in > zlib-ng.h
cp zlib_name_mangling.h.empty zlib_name_mangling-ng.h
touch .ready
