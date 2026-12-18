# Testing and performance

## Fast Zig tests

From a trusted checkout, [mise](../mise.toml) can fetch just Zig 0.16.0 and run the tests on your machine. The native suite needs no installer build, OS SDK, C libraries or product downloads.

```sh
mise exec zig -- zig build test --summary all
mise exec zig -- zig test src/tests.zig --test-filter "range"
mise run --skip-tools ci-zig
```

Use `zig build test --watch` to rerun after edits. The `ci-zig` task checks formatting and runs the suite in both Debug and ReleaseSafe. Once Zig is installed, `--skip-tools` keeps mise from fetching the rest of the build toolchain.

The [native suite](../src/tests.zig) exercises the descriptor grammar, flag names, CPU, libc and bandwidth selection, HTTP ranges, ZIP and path rules, OpenPGP packet parsing, provenance statements, display capabilities, palettes and Tern replies.

## Host compatibility before release

Run `python3 tests/linux_compat.py` with Docker or add `--engine container`
on macOS. The test runs the builder and installer against pinned CentOS 7
(glibc 2.17), Debian 10 (glibc 2.28) and Alpine 3.18 (musl) images. It checks
exact version matches, rejection one minor version below the requirement,
static fallback, offline ZIP extraction and an untouched destination on failure.
These tests exercise older userlands on the container host's kernel.

On Windows, `tests/ci.py` checks ZIP selection at the host build and rejection
one build above it, including the Server edition label. `tests/native_stage.py`
checks signed MSI and EXE plans and rejection before publisher verification.

On a Mac, run `python3 tests/macos_stage.py` with the release builder in
`build/rhun.exe`. This checks both Mach-O deployment targets and exercises
signed portable and Universal 2 installers on the running OS. Run this test
on a macOS 12 machine to verify the oldest supported runtime. Hosted CI runs
on macOS 15 for both Intel and Apple silicon.

For a separate SDK check, set `SDKROOT` to an older installed macOS SDK and
run `sh tests/macos_sdk.sh` in a disposable build tree after building the
Apple template. This recompiles Rhun, reuses the third-party libraries and
checks the SDK and deployment target recorded in both slices. It replaces
the local template. CI runs this check after uploading the release template.

## Read the coverage report

After the fast tests, run `mise run --skip-tools coverage` on macOS or Linux with Clang, compiler-rt and llvm-cov. Install lcov for the HTML report. On macOS the script can use Xcode’s llvm-cov. On Ubuntu, install `clang libclang-rt-dev llvm lcov`.

* Open `build/coverage/html/index.html` for the annotated sources.
* Use `build/coverage/lcov.info` in a coverage viewer.
* On a pull request, open the verification run for the per-file summary and the downloadable coverage artifact.

On pushes to `main` and pull requests from branches in this repository, a [separate CI job](../.github/workflows/job.verify.yml) uploads the LCOV file to [Codecov](https://app.codecov.io/gh/elide-dev/rhun) under the `zig-unit` flag. Only the uploader requests a [GitHub OIDC token](https://github.com/codecov/codecov-action/tree/303a32d7a59b442fa8d48b6a1cc6825c09c847a5#using-oidc) in the verification workflow. Forks still get the summary and artifact. Maintainers can set the repository variable `CODECOV_ENABLED` to `false` to pause uploads. Upload errors fail the job. [Coverage percentages](../codecov.yml) are informational.

The [coverage script](../scripts/coverage.sh) preserves Zig source locations in LLVM bitcode, adds GCOV counters and runs the native tests. The denominator includes only instrumented lines from project modules compiled into that binary. Test blocks are excluded. Zig can omit unused functions. Even a fully green report leaves the native crypto operations, platform calls, network and end-to-end installer paths to the other checks.

## Test the shipping code

The [release build](../Makefile) compiles the builder, both portable stages and the native macOS stage from Zig in ReleaseSafe mode. Zig emits C as an intermediate format. Cosmocc builds both portable architectures, and Apple Clang builds the two native Mac slices. The build keeps OS-specific layouts, compiler intrinsics, embedded resources and library bindings in C adapters. AppKit uses Objective-C. The publisher and end user need none of these compilers when using a released builder.

Zig's C compiler cross-compiles the Apple silicon loader from the pinned Cosmopolitan source. Before signing, the build verifies the compressed source and Linux loaders embedded by Cosmocc. It reuses that space for uncompressed loaders, sharing the x86-64 code between Linux and Intel Macs. A stored ZIP entry holds the Apple silicon loader. The launcher copies each loader exactly, including the Apple code signature. The standalone tests run with only `sh`, `uname`, `mktemp`, `dd`, `chmod` and `rm` on the Unix PATH.

The hand-written adapters compile with warnings treated as errors. Cosmopolitan’s mutex initializer needs an exception for implicit trailing fields. Generated C compiles separately with Zig’s matching headers. The [host harness](../tests/host/check.c) checks shared structure sizes and offsets before passing data across this boundary.

[Install the build tools](guide.md#try-it-locally) and choose the checks that match your change.

| Command | What it checks |
| --- | --- |
| `mise run test` | Native units, installer behavior, component overlays, upgrade rollback, signatures, local TLS proxies, terminal renderers and OS integration |
| `python3 tests/static_link.py` | Both ELF slices in the finished builder and each portable installer stage have no interpreter or dynamic segment |
| `python3 tests/ci.py build/rhun.exe build/elide-install.exe` | Packaging, unsigned ZIP and signed TXZ installs with a minimal PATH. Only the test harness needs GnuPG to sign the fixture. |
| `mise run sanitize` | OpenPGP round trips, upstream proofs, terminal rendering, concurrent ZIP extraction and compressed tar streams |
| `mise run fuzz` | Reproducible valid and malformed descriptor and ZIP pairs under sanitizers |
| `mise run bench` | Correctness with nextest followed by latency and peak resident memory |
| `mise run container` | [Full Elide installation and upgrade in Docker](guide.md#test-elide-in-docker), sandbox denials and crash consent |

After `mise run verify` has cached the release, run `python3 tests/archives.py` to extract each Elide archive on the current host. This checks the codecs and inventories without executing the extracted programs. The [upgrade tests](../tests/upgrade.py) use small local fixtures and run on each platform in CI.

## Sanitizers and generated cases

Install Clang with compiler-rt, zlib headers, GnuPG and the standard build prerequisites. The [native harness](../tests/host/check.c) links the generated ReleaseSafe verifier, ZIP and tar readers, extraction workers and renderer against instrumented Mbed TLS, XZ Embedded, Zstandard, libdeflate, zlib-ng, system zlib and a small host compatibility header. The Linux job enables [AddressSanitizer and LeakSanitizer](https://clang.llvm.org/docs/AddressSanitizer.html) plus [UndefinedBehaviorSanitizer](https://clang.llvm.org/docs/UndefinedBehaviorSanitizer.html). macOS runs the address and undefined behavior checks. A sanitizer report fails the check even when the test expects a rejected input.

This harness runs native code with Clang’s runtime. It does not instrument the shipped APE, operating system libraries, AppKit or the network stack. The [five-host matrix](../.github/workflows/job.verify.yml) separately exercises the actual packaged binaries.

The [generator](../tests/host/fuzz.py) produces 4,096 paired fixtures by default. It varies the host, CPU, skin, line endings, filenames, inventory, compression and contents. Each expected inventory comes from a separate Python ZIP writer. A valid pair must pass, a changed expanded size must fail, and the original must pass again in the same process. The harness also rejects duplicate distributions, mismatched ZIP headers and invalid descriptor fields. This is bounded, generation-based fuzzing with explicit expectations. Use a different seed range to expand coverage or replay a failure.

```sh
FUZZ_SEED=12001 FUZZ_RUNS=10000 mise run fuzz
FUZZ_SEED=12001 FUZZ_RUNS=1 mise run fuzz
```

## Reading benchmark results

Use Rust 1.89 or later and Cargo. Mise supplies nextest on demand. The [Rust harness](../benchmarks/src/main.rs) launches the real builder and installer through `/bin/sh` in private workspaces. It exercises building and inspecting Elide, an offline JSON plan, ZIP verification and installs with one and four workers. The local ZIP expands to 128 files totaling 8 MiB. There is no network download or modification to the user’s profile.

The Elide cases measure two releases of the installer for the same Elide version. Compare results within each row so the number of provenance signatures stays constant.

| Cases | Input |
| --- | --- |
| `build`, `help` | The [five-archive descriptor](../benchmarks/elide-0.5.rhun) from [Rhun 0.5](https://github.com/elide-dev/rhun/blob/a0d1ceb1bea4a5d6c8ac427e366d9834be01a315/examples/elide.rhun). Setup checks the descriptor’s SHA-256 and builds a matching installer with each builder before timing help. |
| `build-23`, `help-23` | The [23-archive example](../examples/elide.rhun) with compressed tar options and the Python component. Setup reads the descriptor from the tested installer. The help case launches that installer directly. |

The correctness tests check each installer’s distribution count, help output and byte-for-byte reproducibility. The Rhun 0.5 baseline supports the six original cases. For that exact descriptor the summary shows `N/A` for the two new comparisons. CodSpeed requires all eight workloads from the current build.

Each case gets a warm-up and seven measured runs. The table reports median process latency and the maximum per-run resident high-water mark from `wait4`. It includes process startup and the ephemeral loader. It excludes Cargo, fixture generation and cleanup. Peak RSS records the largest individual process footprint. Concurrent processes can consume more in total. See `build/benchmarks.json` for every sample.

CI records the table in the job summary and retains the JSON as a workflow artifact for 30 days. The [CodSpeed configuration](../benchmarks/codspeed.yml) runs the same workloads under the [wall-time](https://codspeed.io/docs/instruments/walltime) and [memory](https://codspeed.io/docs/instruments/memory) instruments. Its measurements include the Rust command wrapper and workspace cleanup. Use the JSON for direct process RSS, since allocator tracing can miss allocations made by Cosmopolitan. Compare repeated runs on the same hardware. Shared runners introduce timing noise, so an individual time delta does not fail a release.

On same-repository pull requests targeting `main`, CI also measures the exact base commit’s tested executables on the same runner when the build artifact is still available. The summary shows the change in median latency. Positive values mean slower runs. The JSON keeps the base samples under `base`. To compare locally, set `BASE_BINARIES` to the directory holding the verified baseline `rhun.exe` and `elide-install.exe` when running `mise run bench`.

The public repository reports benchmark runs from its own branches without private credentials. Forks still run the tests and produce the local report. Benchmark reporting belongs to CI and is independent of [optional installation telemetry](reporting.md).

## Measure component downloads

The [component benchmark](../.github/workflows/benchmark.components.yml) runs
`python3 tests/component_bench.py` on GitHub-hosted Ubuntu. It checks pinned
Elide ZIP sizes and SHA-256 digests before timing. Both test installers use a
disposable signing key, verify the upstream attestation and install into a
fresh directory. Neither launches Elide. A local TLS server limits each
archive to 128 MiB/s across its ranges. Two archives can use twice that rate.

Each of seven rounds rotates the order of the five cases. The installer is
restricted to two Linux CPUs. The two-job comparison disables component
lookahead only in the serial build. Both use the same ZIP decoder and range
policy. The controller records wall time, peak RSS from `wait4` and peak
allocated disk space in the temporary installation directory sampled at
25 ms intervals. The disk figure includes the destination tree. The source
archives and operating system caches can be warm. Download times on public
networks will differ.

The workflow summary reports median and nearest-rank p95. With seven samples
p95 is the slowest run. The `component-benchmark` artifact includes raw
events, selected CPU paths and timings. Run the workflow manually to repeat it.

### Elide 1.7.0-rc.1 on Linux x86-64

The [0.8 benchmark run](https://github.com/elide-dev/rhun/actions/runs/49410515605)
used two logical CPUs on a GitHub-hosted AMD EPYC 7763 runner. Each case
installed the base. The Python cases also installed the Python component.
The installer selected BMI2 and SSSE3 for eligible Deflate entries and AVX2
with VPCLMULQDQ for CRC-32.

| Case | Median | p95 | Peak RSS | Peak disk |
| --- | ---: | ---: | ---: | ---: |
| Base, 1 job | 11.21 s | 11.54 s | 623 MiB | 2,283 MiB |
| Base, 2 jobs | 9.84 s | 10.33 s | 627 MiB | 2,283 MiB |
| Base + Python, serial, 1 job | 22.73 s | 23.13 s | 623 MiB | 3,664 MiB |
| Base + Python, serial, 2 jobs | 19.88 s | 21.46 s | 627 MiB | 3,664 MiB |
| Base + Python, concurrent, 2 jobs | 17.02 s | 17.44 s | 627 MiB | 3,664 MiB |

At two jobs, overlapping the downloads saved 2.86 seconds at the median
(14.4%). This measures the full install at the per-archive rate above.
With a shared network bottleneck, the gain can be smaller. Several
compressed files can coexist while downloads overlap. Budget for those
files even though the expanded tree dominated peak disk use here.

### Measure streaming verification

[Run the offline benchmark](../.github/workflows/benchmark.hash.yml) or use
[the local harness](../tests/hash_bench.py) with a digest-checked 0.8 reference.
Each Linux runner alternates the two builds on the same signed ZIP and tar.zst
fixtures. Every invocation gets a new destination and a request to evict its
archive from the page cache. Linux treats eviction as advisory.

The [hosted comparison](https://github.com/elide-dev/rhun/actions/runs/49429363800)
used three repetitions per case on each CPU. The ZIP was 152 MB and tar.zst
was 151 MB, each expanding to the same 192 MiB. These are generated inputs.
All times are medians in milliseconds with one job. Input is the union of
read and verify intervals. Wall and CPU cover the whole installation.

| CPU | Format | Digest backend | Input | Wall | CPU |
| --- | --- | --- | ---: | ---: | ---: |
| x86-64 | ZIP | 0.8 SHA-256 | 613 | 1,156 | 1,127 |
| x86-64 | ZIP | SHA-NI | 160 | 713 | 696 |
| x86-64 | ZIP | BLAKE3 AVX2 | 128 | 673 | 661 |
| x86-64 | tar.zst | 0.8 SHA-256 | 605 | 805 | 778 |
| x86-64 | tar.zst | SHA-NI | 162 | 362 | 350 |
| x86-64 | tar.zst | BLAKE3 AVX2 | 129 | 331 | 315 |
| ARM64 | ZIP | 0.8 SHA-256 | 617 | 1,006 | 838 |
| ARM64 | ZIP | ARM SHA2 | 229 | 618 | 525 |
| ARM64 | ZIP | BLAKE3 NEON | 213 | 600 | 536 |
| ARM64 | tar.zst | 0.8 SHA-256 | 821 | 955 | 581 |
| ARM64 | tar.zst | ARM SHA2 | 229 | 367 | 269 |
| ARM64 | tar.zst | BLAKE3 NEON | 226 | 361 | 282 |

With a 101 MB Python component and two jobs, offline SHA-256 installs on
x86-64 went from 1,532 ms in 0.8 to 1,028 ms (CPU 1,898 to 1,198 ms).
On ARM64 they went from 1,377 to 783 ms (CPU 1,398 to 893 ms). The
component can be read and verified while the base is still being staged.
The harness checks every installed file, including the overlay replacement.
