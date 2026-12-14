#!/bin/sh
# Emit one checked translation unit. Both 64-bit little-endian slices use
# the same data model. Target-specific structs and intrinsics live in *_abi.c.
set -eu
kind=$1
out=$2
mkdir -p "$(dirname "$out")"
case "$kind" in
  builder|builder-mac|stage|signed|macos|host|gui|registry|landlock|crash) ;;
  *) echo "unknown Zig build target $kind" >&2; exit 2 ;;
esac
flag() {
  name=$1
  shift
  value=false
  for k do
    if [ "$kind" = "$k" ]; then value=true; fi
  done
  printf 'pub const %s = %s;\n' "$name" "$value"
}
{
  flag builder builder builder-mac
  flag with_macos builder-mac
  flag signed_stage signed macos host
  flag macos macos gui
  flag host host
  for mode in gui registry landlock crash; do flag "$mode" "$mode"; done
} >"$out.zig"
zig build-obj -O ReleaseSafe -ofmt=c -target x86_64-freestanding-none \
    --dep options -Mroot=src/root.zig -Moptions="$out.zig" -femit-bin="$out"
