#!/bin/sh
# Native unit-test coverage. Only code Zig instantiates in src/tests.zig
# is measurable here. The cross-platform C backend has separate sanitizers.
set -eu
root=$(pwd -P)
out=$root/build/coverage
mkdir -p "$out"
tmp=$(mktemp -d "$out/run.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
case $(uname -s) in
  Darwin) runtime=libclang_rt.profile_osx.a ;;
  Linux)  runtime=libclang_rt.profile-$(uname -m).a ;;
  *) echo 'Native coverage requires Linux or macOS' >&2; exit 1 ;;
esac
runtime=$("${CC:-clang}" --print-file-name="$runtime")
test -f "$runtime" || { echo "Install Clang compiler-rt for $runtime" >&2; exit 1; }
cov=${LLVM_COV:-llvm-cov}
if ! command -v "$cov" >/dev/null && [ "$(uname -s)" = Darwin ]; then
  cov=$(xcrun -f llvm-cov)
fi

# Preserve Zig's original debug locations. Zig's bundled Clang reads the
# matching LLVM bitcode and adds GCOV counters. The host supplies only the
# profiling runtime and reader, so LLVM versions need not match.
(
  cd "$tmp"
  zig test "$root/src/tests.zig" -lc -fllvm -fno-emit-bin -femit-llvm-bc=tests.bc
  # The profile object embeds its output directory, and GCNO is a side
  # effect of compilation. Never reuse this step from an earlier run.
  ZIG_GLOBAL_CACHE_DIR="$tmp/cache" ZIG_LOCAL_CACHE_DIR="$tmp/local" \
    zig cc -c -g -Wno-override-module --coverage tests.bc -o instrumented.o
  zig cc instrumented.o "$runtime" -o tests
  ./tests
  test -s test.gcda
  "$cov" gcov -i test.gcno >/dev/null
)

# Extract line counts for this repository from LLVM's intermediate format.
# Relative SF paths keep the LCOV file portable across checkout locations.
awk -v src="$root/src/" -v report="$tmp/summary.md" '
  BEGIN {
    print "### Zig unit-test line coverage\n" > report
    print "Only code compiled into the native test binary is measured. Test blocks are excluded.\n" > report
    print "| Source | Lines hit | Coverage |\n|---|---:|---:|" > report
  }
  function finish() {
    if (!emit || !lines) return
    print "LF:" lines
    print "LH:" hits
    print "end_of_record"
    total += lines
    covered += hits
    printf "| `%s` | %d / %d | %.1f%% |\n", path, hits, lines, 100 * hits / lines > report
  }
  /^file:/ {
    finish()
    file = substr($0, 6)
    emit = index(file, src) == 1 && file ~ /[.]zig$/ && file != src "tests.zig"
    if (emit) {
      path = "src/" substr(file, length(src) + 1)
      lines = hits = limit = in_test = 0
      # Zig fmt puts top-level tests and their closing braces at column 0.
      while ((getline source_line < file) > 0) {
        limit++
        if (source_line ~ /^test[[:space:]]/) in_test = 1
        if (in_test) skip[file, limit] = 1
        if (source_line ~ /^}/) in_test = 0
      }
      close(file)
      if (!limit) exit 1
    }
  }
  emit && /^lcount:/ {
    split(substr($0, 8), pair, ",")
    # LLVM can attribute an inlined stdlib location to the caller file.
    # Discard those when the referenced source line does not exist.
    if (pair[1] < 1 || pair[1] > limit || skip[file, pair[1]]) next
    if (!lines) print "TN:zig_test\nSF:" path
    print "DA:" pair[1] "," pair[2]
    lines++
    if (pair[2] + 0 > 0) hits++
  }
  END {
    finish()
    if (!covered) exit 1
    printf "| **Total** | **%d / %d** | **%.1f%%** |\n", covered, total, 100 * covered / total > report
    printf "Zig unit tests covered %d of %d instrumented source lines (%.1f%%)\n", covered, total, 100 * covered / total > "/dev/stderr"
  }
' "$tmp/test.gcno.gcov" >"$tmp/lcov.info"
mv "$tmp/lcov.info" "$out/lcov.info"
echo "Wrote build/coverage/lcov.info"
if command -v genhtml >/dev/null; then
  genhtml --quiet --title "Rhun Zig unit tests" --output-directory "$out/html" "$out/lcov.info"
  echo "Wrote build/coverage/html/index.html"
fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "$tmp/summary.md" >>"$GITHUB_STEP_SUMMARY"
fi
