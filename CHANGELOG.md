# Changelog

## [0.3.0](https://github.com/elide-dev/rhun/compare/release-please-0.2.0...release-please-0.3.0) (2026-12-14)


### Features

* build signable Universal 2 macOS installers ([#4](https://github.com/elide-dev/rhun/issues/4)) ([ddf5888](https://github.com/elide-dev/rhun/commit/ddf588818972cc075102316c1f10c9cb18b5bc45))

## 0.2 (2026-12-13)

Rhun can now download a signed Windows or macOS installer, verify its publisher and open the graphical setup program. [Verify the builder](https://github.com/elide-dev/rhun/blob/0.2/docs/releases.md) and follow the [native installer guide](https://github.com/elide-dev/rhun/blob/0.2/docs/guide.md#native-installers) to add a desktop variant to your release.

### Native installers

- Windows MSI and EXE builds require a valid Authenticode signature and the pinned SHA-256 of the signing certificate.
- macOS PKG and DMG builds require a notarized Developer ID and the pinned Apple Team ID. Rhun mounts an image read-only, verifies the named app or package and ejects the image when the installer closes.
- Every native release requires an OpenPGP-signed descriptor. ZIP-only releases keep their existing behavior.
- On macOS these checks cover the downloaded package or image. The portable stage itself is a command-line executable and has no Apple notarization. On Apple silicon its default loader needs a C compiler.

### Review before launch

Use `--plan` or `--plan --json` to see the proposed action offline. Use `--verify-only` to check the file and publisher. Only `--allow-native` authorizes a graphical handoff. The native installer handles administrator approval and system changes. On macOS, a successful handoff cannot establish whether the user completed setup.

[Implementation and native CI checks](https://github.com/elide-dev/rhun/pull/2) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.1...0.2)

## 0.1 (2026-12-13)

Rhun builds a single branded installer from your release ZIPs. Download `rhun.exe`, [verify the builder](https://github.com/elide-dev/rhun/blob/0.1/docs/releases.md), run it in your release job and discard it. Users only need the installer it produces.

### What's included

- Host and CPU selection, parallel HTTPS range downloads over TLS 1.3, SHA-256 checks and concurrent ZIP extraction.
- OpenPGP release sealing, a signed Elide example workflow, and offline verification of embedded GitHub provenance.
- Offline install plans, optional Linux sandbox enforcement, guided setup and branded terminal themes with plain-text fallbacks.
- Temporary shell and PowerShell launchers, Cargo packaging, a GitHub Action, Bazel rules and disposable Docker trials.

The Linux-built executables passed native tests on Linux and macOS for both x86-64 and arm64, and on Windows x64. See the [adoption guide](https://github.com/elide-dev/rhun/blob/0.1/docs/guide.md) for an offline example.

### Build and release

* Build Rhun once on Linux and verify the same bytes across five native targets ([a606a4b](https://github.com/elide-dev/rhun/commit/a606a4b0f3c5fa1fd7aac0dbb474a525a3276ef4))
* Publish the tested builder with signed two-part release metadata and GitHub attestations ([da8eac6](https://github.com/elide-dev/rhun/commit/da8eac65b57883a7c75dceada8b273fbef207715))

### Fixes

* Cancel stalled archive reads reliably on Linux ([8a8576e](https://github.com/elide-dev/rhun/commit/8a8576e0e0bd2a51c66d35dfd43463b01eee43fe))
