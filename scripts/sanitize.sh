#!/bin/sh
set -eu
. ./scripts/host.sh

# Build the same release verifier, crypto, ZIP parser and worker functions
# used by the signed stage. Run no downloaded programs or live network calls.
# shellcheck disable=SC2086
"$CC" $HOST_FLAGS $SANITIZERS -DREQUIRE_SIGNATURE -o build/host/check \
  tests/host/check.c src/seal.c src/pgp.c src/provenance.c src/unpack.c \
  src/ui.c src/terminal.c src/skin.c src/tern.c $HOST_LIBS -lm
python3 tests/host/check.py
