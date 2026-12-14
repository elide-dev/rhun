#!/bin/sh
set -eu

# Use the Apple SDK and tools, even when the parent make exports Cosmo or
# Homebrew search paths.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset CPPFLAGS CFLAGS LDFLAGS LIBRARY_PATH CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH \
      PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR ARCHFLAGS CC AR RANLIB SDKROOT
SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export SDKROOT MACOSX_DEPLOYMENT_TARGET=12.0
export CC=clang AR=ar RANLIB=ranlib CFLAGS="-Os -w -arch arm64 -arch x86_64"

. ./scripts/sources.sh
mkdir -p build/macos/deps
cd build/macos/deps
rm -f .ready
prepare_sources
make -s -C tls/library -j8 CC="$CC" AR="$AR" CFLAGS="$CFLAGS"
(
  cd "$CURL_SOURCE"
  sh ../../../../scripts/configure.sh macos
)

rm -rf include lib
mkdir -p include/curl lib
cp -R tls/include/mbedtls tls/include/psa include/
cp "$CURL_SOURCE"/include/curl/*.h include/curl/
cp tls/library/libmbed*.a "$CURL_SOURCE/lib/.libs/libcurl.a" lib/
cp tls/LICENSE mbedtls.LICENSE
cp "$CURL_SOURCE/COPYING" curl.COPYING
for archive in lib/libcurl.a lib/libmbedtls.a lib/libmbedx509.a lib/libmbedcrypto.a; do
  lipo "$archive" -verify_arch arm64
  lipo "$archive" -verify_arch x86_64
done
touch .ready
