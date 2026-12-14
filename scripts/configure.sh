#!/bin/sh
set -eu
if [ "${1:-}" = macos ]; then
  # Apple Clang cannot emit Makefile dependencies for multiple -arch targets.
  set -- --disable-dependency-tracking
else
  export CC=cosmocc AR=cosmoar RANLIB=cosmoranlib CFLAGS="-Os -w"
  set -- --host=x86_64-linux-gnu
fi
./configure "$@" --disable-shared --enable-static --with-mbedtls="$(cd ../tls && pwd)" \
  --without-ca-bundle --without-ca-path --without-libpsl --without-zlib --without-zstd \
  --without-brotli --without-libidn2 --without-nghttp2 --without-libssh2 --disable-ldap \
  --disable-ldaps --disable-manual --disable-docs --disable-ftp --disable-file --disable-gopher \
  --disable-imap --disable-smtp --disable-pop3 --disable-telnet --disable-tftp --disable-rtsp \
  --disable-dict --disable-mqtt --disable-threaded-resolver --disable-unix-sockets \
  --enable-proxy
make -C lib -j8
