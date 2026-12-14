#!/bin/sh
# libdeflate v1.27. The decoder and CRC are compiled from this same source
# for the portable installer, Universal 2 template and sanitizer harness.
set -eu
. ./scripts/sources.sh
mkdir -p build
cd build
fetch libdeflate-1.27.tar.gz https://codeload.github.com/ebiggers/libdeflate/tar.gz/d168ceba9e89e6db03f463dfb0b05e1cf5dd2cf3 5d52e373bf241e36d3bdbd729ac449d0d8a594d52237ad5247462a895780cc29
rm -rf deflate
mkdir deflate
tar -xf libdeflate-1.27.tar.gz -C deflate --strip-components=1
touch deflate/.ready
