# Rhun work list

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

- `mise run container` verifies upstream releases, runs the installer suites and compares a signed Linux installation against the ZIP in Docker.
- `mise run integrations` exercises Cargo, the GitHub Action, Bazel and the publisher's TUF checks.
- `python3 tests/launch.py` exercises the signed shell bootstrap and checks every installed path. See the [distribution guide](docs/distribution.md#check-a-complete-launch-locally) for prerequisites.
