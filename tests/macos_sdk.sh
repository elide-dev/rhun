#!/bin/sh
# Recompile the Apple stage against an older SDK after saving the release
# artifact. This replaces the local template, never the uploaded one.
set -eu
: "${SDKROOT:?Set SDKROOT to the older macOS SDK directory}"
test -f "$SDKROOT/SDKSettings.json"
sdk=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["Version"])' "$SDKROOT/SDKSettings.json")
echo "Checking macOS SDK $sdk"
# All Apple stage objects depend on the Makefile. Reuse the third-party
# universal archives, but force a fresh compile and link of the stage.
make -W Makefile build/macos-stage.z
for arch in arm64 x86_64; do
    commands=$(/usr/bin/otool -arch "$arch" -l build/macos/Installer)
    echo "$commands" | grep -F "minos 12.0"
    echo "$commands" | grep -F "sdk $sdk"
done
