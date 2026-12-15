#!/bin/sh
# Capture ANSI frames for the README with Zig 0.16 and the host C library.
# Each skin starts with its name and a newline. Form feeds separate frames,
# and NUL separates skins. A custom renderer gets the default palette only.
set -eu
if [ "$#" -gt 1 ]; then
  echo "usage: sh scripts/terminal.sh [custom.zig]" >&2
  exit 2
fi
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
cat >"$work/options.zig" <<'EOF'
pub const gui = true;
pub const host = false;
pub const builder = false;
EOF
# The GUI subset of root.zig exports the release parser and painter alone.
build_painter() {
  zig build-obj -O ReleaseSafe -lc --dep options -Mroot=src/root.zig "$@" \
    -femit-bin="$work/painter.o"
}
if [ "$#" -eq 1 ]; then
  echo 'pub const tui = @import("custom");' >>"$work/options.zig"
  build_painter --dep custom -Moptions="$work/options.zig" -Mcustom="$1"
  set --
else
  echo 'pub const tui = struct {};' >>"$work/options.zig"
  build_painter -Moptions="$work/options.zig"
  set -- aurora ember tide
fi
zig cc -Isrc -Itests/host/include scripts/terminal.c "$work/painter.o" -lm \
  -o "$work/capture"
"$work/capture" "$@" <examples/elide.rhun
