#!/bin/sh
set -eu
. ./scripts/sources.sh
mkdir -p build
cd build
prepare_sources
make -C tls/library -j8 CC=cosmocc AR=cosmoar CFLAGS="-Os -w"
cd "$CURL_SOURCE"
sh ../../scripts/configure.sh
