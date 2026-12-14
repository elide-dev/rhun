# C checks and performance

The builder, portable installers and Apple template compile with warnings treated as errors. [The Makefile](../Makefile) enables extra checks for format strings, shadowed names, prototypes, variable-length arrays, qualifiers and undefined preprocessor symbols. Cosmopolitan 5.0.0’s mutex initializer leaves trailing fields implicit, so its builds exempt partial struct initializers. The Apple build keeps that check.

From a trusted checkout, [install the build tools](guide.md#try-it-locally). The following checks run on Linux or macOS. They create temporary fixtures and keep their build outputs under `build/` or Cargo’s target directory.

| Command | What it checks |
| --- | --- |
| `mise run sanitize` | OpenPGP round trips, upstream proof, terminal rendering and concurrent extraction |
| `mise run fuzz` | A reproducible stream of generated descriptors and ZIP inventories |
| `mise run zig-check` | A Zig 0.16.0 policy function compiled through C, linked and compared with C in a portable executable |
| `mise run bench` | Correctness with nextest followed by latency and peak resident memory measurements |
| `mise run container` | Full [Elide installation in Docker](guide.md#test-elide-in-docker) and the ordinary installer tests |

## Sanitizers and generated cases

Install Clang with compiler-rt, zlib headers, GnuPG and the standard build prerequisites. The [native harness](../tests/host/check.c) links the shared C verifier, ZIP reader, extraction workers and renderer against instrumented Mbed TLS, system zlib and a small host compatibility header. The Linux job enables [AddressSanitizer and LeakSanitizer](https://clang.llvm.org/docs/AddressSanitizer.html) plus [UndefinedBehaviorSanitizer](https://clang.llvm.org/docs/UndefinedBehaviorSanitizer.html). macOS runs the address and undefined behavior checks. A sanitizer report fails the check even when the test expects a rejected input.

This harness runs native code with Clang’s runtime. It does not instrument the shipped APE, operating system libraries, AppKit or the network stack. The [five-host matrix](../.github/workflows/job.verify.yml) separately exercises the actual packaged binaries.

The [generator](../tests/host/fuzz.py) produces 4,096 paired fixtures by default. It varies the host, CPU, skin, line endings, filenames, inventory, compression and contents. Each expected inventory comes from a separate Python ZIP writer. A valid pair must pass, a changed expanded size must fail, and the original must pass again in the same process. A duplicate distribution must also fail. This is bounded, generation-based fuzzing with explicit expectations. Use a different seed range to expand coverage or replay a failure.

```sh
FUZZ_SEED=12001 FUZZ_RUNS=10000 mise run fuzz
FUZZ_SEED=12001 FUZZ_RUNS=1 mise run fuzz
```

## Zig feasibility

The [experiment](../experiments/zig/path.zig) translates Rhun’s archive path policy into slices and checked indexing. Zig emits C in [ReleaseSafe mode](https://ziglang.org/documentation/0.16.0/#ReleaseSafe). Cosmocc then compiles that output and the original policy into one test executable. Both implementations must independently agree with 100,022 expectations. No generated source ships in the builder.

This works for a small function with a byte pointer, length and Boolean result. Zig’s checks cover the Zig portion. The caller still owes it a valid buffer and length. Before moving a production component, test the generated code on all supported targets and measure binary size, performance and failure behavior. This trial leaves the existing platform integrations, signing code and release toolchain in C.

## Reading benchmark results

Use Rust 1.89 or later and Cargo. Mise supplies nextest on demand. The [Rust harness](../benchmarks/src/main.rs) launches the real builder and installer through `/bin/sh` in private workspaces. It exercises building and inspecting Elide, an offline JSON plan, ZIP verification and installs with one and four workers. The local ZIP expands to 128 files totaling 8 MiB. There is no network download or modification to the user’s profile.

Each case gets a warm-up and seven measured runs. The table reports median process latency and the maximum per-run resident high-water mark from `wait4`. It includes process startup and the ephemeral loader. It excludes Cargo, fixture generation and cleanup. Peak RSS records the largest individual process footprint. Concurrent processes can consume more in total. See `build/benchmarks.json` for every sample.

CI records the table in the job summary and retains the JSON as a workflow artifact for 30 days. The [CodSpeed configuration](../benchmarks/codspeed.yml) runs the same workloads under the [wall-time](https://codspeed.io/docs/instruments/walltime) and [memory](https://codspeed.io/docs/instruments/memory) instruments. Its measurements include the Rust command wrapper and workspace cleanup. Use the JSON for direct process RSS, since allocator tracing can miss allocations made by Cosmopolitan. Compare repeated runs on the same hardware. Shared runners introduce timing noise, so an individual time delta does not fail a release.

The public repository reports benchmark runs from its own branches without private credentials. Forks still run the tests and produce the local report. Benchmark reporting belongs to CI and is independent of [optional installation telemetry](reporting.md).
