# <img src="docs/rhun.webp" alt="Rhun" width="480">

[![Latest release][release-badge]][release] [![GitHub Actions][ci-badge]][ci] [![Zig unit coverage][coverage-badge]][coverage] [![Zig 0.16.0][zig-badge]][zig] [![Cosmopolitan 5.1.0][cosmo-badge]][cosmo]

**Ship one installer for your CLI or desktop app.** Rhun replaces the platform-specific logic behind `curl … | bash`.

Rhun turns package URLs and checksums into one branded `installer.exe` for **macOS and Linux (x86-64 and ARM64)** and **Windows (x86-64)**. Your packages stay on GitHub Releases or your CDN. Users fetch only the matching build and selected components.

- **CLIs** — Install ZIP or [tar archives](docs/tar.md) compressed with gzip, XZ or Zstandard. [Managed upgrades](docs/upgrade.md) remove obsolete files and preserve user files.
- **Desktop apps** — With `--allow-native`, signed installers [verify the publisher](docs/guide.md#native-installers) before opening a Windows MSI or EXE, a macOS PKG or an installer inside a DMG.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/terminal/terminal-still.svg">
  <img src="docs/terminal/terminal.svg" alt="Simulated signed Elide installer on macOS, from download through verification, extraction and completion">
</picture>

[Rebuild the previews](docs/guide.md#rebuild-the-animations) · [Offline replay](docs/guide.html) · [Build your first installer](docs/guide.md#build-your-first-installer) · [CLI reference](docs/guide.md#reference)

## Try it

Preview one installer for [Elide’s 23 archives](examples/elide.rhun). Put the [verified builder](docs/releases.md#verify-a-download) in the [0.10 checkout](https://github.com/elide-dev/rhun/tree/0.10) root.

```sh
chmod +x rhun.exe
sh ./rhun.exe examples/elide.rhun ./installer.exe
sh ./installer.exe --plan --json
sh ./installer.exe --preview --skin aurora
```

The unsigned preview runs offline. On Windows, skip `chmod` and omit `sh`. On Intel Macs, use `--list` only. Elide’s Mac build requires Apple silicon.

## Publish your own

1. [List your packages](docs/guide.md#read-a-descriptor) in a text file. Rhun selects a build and format based on OS, CPU, libc and bandwidth.
2. [Sign with OpenPGP](docs/guide.md#sign-a-release). Rhun checks SHA-256 or BLAKE3 as bytes arrive. You can require [build provenance](docs/guide.md#verify-upstream-provenance) and [GitHub release attestations](docs/guide.md#verify-an-immutable-github-release) offline.
3. Publish the executable or [generate shell and PowerShell launchers](docs/guide.md#generate-launch-scripts) with `--bootstrap`. They download, verify, run and remove the temporary executable.

The [portable installer](docs/guide.md#running-the-portable-executable) bundles TLS, CA roots and archive decoders. Users install no tooling.

**Authenticate the first download.** A compromised launcher can supply its own digest.

## Performance

Concurrent downloads cut median install time for Elide + Python by **14.4%** at the same peak RSS.

| Install | Workers | Median | p95 | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Elide | 1 | 11.21 s | 11.54 s | 623 MiB |
| Elide | 2 | 9.84 s | 10.33 s | 627 MiB |
| Elide + Python, serial downloads | 2 | 19.88 s | 21.46 s | 627 MiB |
| Elide + Python, concurrent downloads | 2 | **17.02 s** | **17.44 s** | 627 MiB |

[Seven runs per case](docs/quality.md#measure-component-downloads) on GitHub Actions with two Linux x86-64 CPUs. Signed ZIPs served over local TLS at 128 MiB/s per archive.

On a [152 MB offline ZIP](docs/quality.md#measure-streaming-verification), streaming SHA-256 cut median read and verification time from **613 to 160 ms** on x86-64 and **617 to 229 ms** on ARM64. BLAKE3 took 128 and 213 ms respectively.

Rhun decodes independent [ZIP entries](docs/zip.md), [XZ blocks and Zstandard frames](docs/tar.md) in parallel. Run `--trace` to see the selected hash, Deflate and CRC-32 backends.

## Terminal and CI

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/terminal/skins-still.svg">
  <img src="docs/terminal/skins.svg" alt="Aurora, Ember and Tide terminal animations side by side">
</picture>

- [Brand the terminal](docs/guide.md#style-the-installer) with skins, colors and guided prompts. Replace the [animation or layout in Zig](docs/guide.md#custom-terminal-renderers).
- Stream [JSON Lines events](docs/events.md) with `--events=jsonl-v2` for archive choices, transfer details and timings. Use `--events=jsonl` for version 1 or `--github-actions` for [Actions groups and a job summary](docs/actions.md).
- [Verify and run signed installers](docs/stages.md) from a file or stdin. Pin trusted stages, the release identity and [each component digest](docs/guide.md#pin-the-base-and-components).
- [Prefer GitHub release assets](docs/distribution.md#github-release-assets) with `--github`. Reverify cached downloads with `--tool-cache`.

[Cargo](cargo-rhun/README.md) · [GitHub Actions](.github/ACTION.md) · [Bazel](bazel/README.md) · [Docker](docs/docker.md) · [TUF](integrations/tuf/README.md) · [Mac signing and notarization](docs/macos.md) · [Build and test Rhun](docs/quality.md)

[release-badge]: https://img.shields.io/github/v/release/elide-dev/rhun?display_name=release&label=Release&style=flat&labelColor=202C40&logo=github&logoColor=white&color=6951cb
[release]: https://github.com/elide-dev/rhun/releases/latest
[ci-badge]: https://img.shields.io/github/actions/workflow/status/elide-dev/rhun/on.push.yml?branch=main&label=CI&style=flat&labelColor=202C40&logo=githubactions&logoColor=white
[ci]: https://github.com/elide-dev/rhun/actions/workflows/on.push.yml
[coverage-badge]: https://img.shields.io/codecov/c/github/elide-dev/rhun/main?flag=zig-unit&label=Zig%20unit%20coverage&style=flat&labelColor=202C40&logo=codecov&logoColor=white&color=087F72
[coverage]: https://app.codecov.io/gh/elide-dev/rhun
[zig-badge]: https://img.shields.io/badge/Zig-0.16.0-8F4F02?style=flat&labelColor=202C40&logo=zig&logoColor=F7A41D
[zig]: docs/quality.md
[cosmo-badge]: https://img.shields.io/badge/Cosmopolitan-5.1.0-7357D9?style=flat&labelColor=202C40&logo=c&logoColor=white
[cosmo]: https://github.com/jart/cosmopolitan/releases/tag/5.1.0
