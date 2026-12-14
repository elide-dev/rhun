# Rhun work list

## Zig and verification · 0.4

- [x] Build the publisher tool, portable installers and Mac stage from Zig 0.16.0 in ReleaseSafe mode. Keep the SDK and library bindings at the platform boundary.
- [x] Run fast native tests with `zig build test` and report [Zig line coverage](docs/quality.md#read-the-coverage-report).
- [x] Check the Zig and C layouts in the sanitizer harness. Reject malformed ZIP, descriptor and OpenPGP fixtures.
- [x] Validate signed Elide installs and compare the installed trees on Linux and macOS.

## Compiler checks and performance

- [x] Run native checks with mise and publish [Zig unit coverage](https://app.codecov.io/gh/elide-dev/rhun) to Codecov.
- [x] Treat compiler warnings as errors on both the portable and Apple builds.
- [x] Exercise shared code under address, leak and undefined behavior sanitizers. Add reproducible randomized tests.
- [x] Compare a Zig ReleaseSafe implementation of a real policy function with C using Cosmopolitan.
- [x] [Measure end-to-end latency and peak RSS](docs/quality.md). Check the workloads with nextest and report CI benchmarks to CodSpeed.

## Signable macOS installers · 0.3

- [x] Build a Universal 2 installer from a verified portable release. Run the shared verifier and installation code natively on Intel and Apple silicon.
- [x] Offer a branded Finder app with plan review, consent, installation and cancellation.
- [x] Package a CLI, app or disk image with Developer ID, hardened runtime, notarization and stapling where supported.
- [x] Test signing, tampering, extraction and handoff on both Mac architectures. Document [the publisher workflow](docs/macos.md) and gate the release on CI. Apple service responses are simulated in CI.

## Native installers · 0.2

- [x] Add a final install step that downloads and launches a native second-stage installer. Support Windows MSI and EXE installers and macOS PKG and DMG distributions with graphical handoff.
- [x] Bind the second stage to the signed descriptor, verify the download and its native publisher identity before handoff, and show the proposed action in the offline plan without launching it.
- [x] [Test native handoff](https://github.com/elide-dev/rhun/actions/runs/49177863376) on Windows and both Mac architectures. Cover cancellation, exit codes, simulated elevation and GUI responses, temporary files, and mounted image cleanup. Require explicit approval for unattended launches.
- [x] Gate `0.2` on a passing, merged [implementation PR](https://github.com/elide-dev/rhun/pull/2).

## Initial release · 0.1

- [x] Record the existing Cosmopolitan builder, signed installer and Elide integration as a baseline.
- [x] Package Rust binaries with a Cargo subcommand and exercise a real installation.
- [x] Provide a reusable GitHub Action for installer builds and validate its inputs.
- [x] Provide Bazel rules for installer builds and verify their outputs.
- [x] Restrict dry-run plans with a kernel sandbox where supported and make strict enforcement selectable.
- [x] Accept streamed installer bytes in a temporary workspace, verify before launch and clean up on exit.
- [x] Let users try an installation inside a disposable Docker container.
- [x] Add build-configured OTLP reporting with explicit privacy controls, bounded data and failure consent.
- [x] Exercise the features together, document trust boundaries and update the adoption guide.
- [x] Generate Bash-compatible POSIX sh and PowerShell launchers for curl-to-install with a verified ephemeral executable.
- [x] Document a versioned S3 and CDN layout and prefix for bootstraps, installer and ZIPs.
- [x] Integrate tough for initial release target verification without implementing updates.
- [x] Keep the installer product-branded and the APE loader ephemeral, including direct invocations.
- [x] Check cleanup after an interrupted download, a stalled local archive and a complete piped installation.

## Reproduce the checks

- Run `python3 tests/macos_stage.py` with a template-enabled builder. On a Mac, also run `python3 tests/macos_sign.py` and `python3 tests/macos_gui.py`.

- On macOS or Windows, run `python3 tests/native_stage.py` after building. It needs GnuPG. Run `python3 tests/native_macos.py` or `python tests/native_windows.py build/rhun.exe` on the corresponding OS. The [native guide](docs/guide.md#native-installers) covers product-specific desktop tests.

- `mise run container` verifies upstream releases, runs the installer suites and compares a signed Linux installation against the ZIP in Docker.
- `mise run integrations` exercises Cargo, the GitHub Action, Bazel and the publisher's TUF checks.
- `python3 tests/launch.py` exercises the signed shell bootstrap and checks every installed path. See the [distribution guide](docs/distribution.md#check-a-complete-launch-locally) for prerequisites.
