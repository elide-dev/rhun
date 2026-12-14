#!/bin/sh
# Shared by portable, macOS and sanitizer builds in separate working directories.
unset CDPATH
CURL_SOURCE=curl-8.24.0

fetch() {
  if ! test -f "$1"; then
    curl -q --proto '=https' -fsSL --retry 3 -o "$1.tmp" "$2"
    mv "$1.tmp" "$1"
  fi
  printf '%s  %s\n' "$3" "$1" | shasum -a 256 -c -
}

prepare_tls() {
  fetch m.tar.bz2 https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-3.6.8/mbedtls-3.6.8.tar.bz2 bc54b818e87f49c0b3281dd85d24adaede0e63b4e822e3fbd49c005a38b9595b
  rm -rf tls
  mkdir tls
  tar -xf m.tar.bz2 -C tls --strip-components=1
  ln -s library tls/lib
  sed -e 's|^//#define MBEDTLS_THREADING_C$|#define MBEDTLS_THREADING_C|' \
      -e 's|^//#define MBEDTLS_THREADING_PTHREAD$|#define MBEDTLS_THREADING_PTHREAD|' \
      tls/include/mbedtls/mbedtls_config.h > tls/config
  mv tls/config tls/include/mbedtls/mbedtls_config.h
}

prepare_sources() {
  prepare_tls
  fetch curl.tar.xz "https://curl.se/download/$CURL_SOURCE.tar.xz" fc2186817a3966cc99567da5d7284bcd5ed0538d654a634f666ebeeeebe4b174
  fetch ca.pem https://curl.se/ca/cacert-2026-12-03.pem e356a5219f234da64b8589947e3a6f1ed9fc0906358c8d354d804bf3c0ff2f12
  rm -rf "$CURL_SOURCE"
  tar -xf curl.tar.xz
}
