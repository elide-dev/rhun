# Changelog

## [0.2.0](https://github.com/elide-dev/rhun/compare/release-please-0.1.0...release-please-0.2.0) (2026-12-13)


### Features

* hand off to verified Windows and macOS installers ([#2](https://github.com/elide-dev/rhun/issues/2)) ([727db7e](https://github.com/elide-dev/rhun/commit/727db7e9ada27e8f788f0bed097c80b325950145))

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
