# Rhun

[![Latest release](https://img.shields.io/github/v/release/elide-dev/rhun?display_name=release&label=Release&style=flat&labelColor=202C40&logo=github&logoColor=white&color=6951cb)](https://github.com/elide-dev/rhun/releases/latest)
[![Zig 0.16.0](https://img.shields.io/badge/Zig-0.16.0-8F4F02?style=flat&labelColor=202C40&logo=zig&logoColor=F7A41D)](docs/quality.md)
[![Cosmopolitan 5.0.0](https://img.shields.io/badge/Cosmopolitan-5.0.0-7357D9?style=flat&labelColor=202C40&logo=c&logoColor=white)](https://github.com/jart/cosmopolitan/releases/tag/5.0.0)
[![GitHub Actions](https://img.shields.io/github/actions/workflow/status/elide-dev/rhun/on.push.yml?branch=main&label=CI&style=flat&labelColor=202C40&logo=githubactions&logoColor=white)](https://github.com/elide-dev/rhun/actions/workflows/on.push.yml)
[![HTTPS with TLS 1.3](https://img.shields.io/badge/HTTPS-TLS_1.3-087BB5?style=flat&labelColor=202C40&logo=curl&logoColor=white)](docs/guide.md#https-and-proxies)
[![OpenPGP signing](https://img.shields.io/badge/Signing-OpenPGP-087F72?style=flat&labelColor=202C40&logo=gnuprivacyguard&logoColor=white)](docs/guide.md#sign-a-release)

**Rhun turns your release files into one branded installer for Linux, macOS and Windows.** Run the builder in CI, publish the installer and discard the builder. Users see your product name and version. They never install Rhun.

Rhun builds the installer and builder from Zig in ReleaseSafe mode. [Cosmopolitan](https://github.com/jart/cosmopolitan) makes each a single portable executable. The installer selects the right build for the host, downloads it in parallel and verifies it. It can extract a ZIP into a new directory or open your signed graphical installer.

![The signed Elide installer on macOS arm64 showing signature verification, download speed and progress through four installation steps](docs/elide-install.png)

*Elide 1.7.0-rc.1 on macOS arm64, captured during an install signed with a disposable test key.*

[Quick start](#quick-start) · [Verify a download](docs/releases.md) · [Adoption guide](docs/guide.md) · [Signing](docs/guide.md#sign-a-release) · [Mac packaging](docs/macos.md) · [CDN layout](docs/distribution.md) · [CLI reference](docs/guide.md#reference)

## Quick start

**Use a release.** Download `rhun.exe` from the [latest release](https://github.com/elide-dev/rhun/releases/latest) and [verify it](docs/releases.md#verify-a-download). On macOS or Linux, run `chmod +x rhun.exe` followed by `sh ./rhun.exe --help`. On Windows, run `.\rhun.exe --help` directly.

**Build from source.** From a checkout on macOS or Linux, review [mise.toml](mise.toml) and [mise.lock](mise.lock), then build the included [Elide example](examples/elide.rhun). The [build guide](docs/guide.md#try-it-locally) lists prerequisites and includes a tiny offline example.

```sh
mise trust
mise install
mise run build

sh build/elide-install.exe --plan
sh build/elide-install.exe --preview --skin aurora
```

The build produces `build/rhun.exe` and an **unsigned development installer**. The plan shows the selected archive, digest, destination and proposed changes. The preview simulates a download and installation. Neither command downloads or installs Elide.

## What the installer does

- **Selects a build.** Match the OS, architecture and CPU capabilities. Offer variants such as `--musl` or an AVX2 build. When both stored and compressed ZIPs are available, the installer estimates which will finish sooner.
- **Moves large archives efficiently.** Parallel HTTPS byte ranges, TLS 1.3, [proxy support](docs/guide.md#https-and-proxies) and concurrent extraction of independent ZIP entries are built in. The installer checks SHA-256 before extraction and refuses to overwrite an existing destination.
- **Ships a [native Mac app or CLI](docs/macos.md).** Turn the same signed release into a Universal 2 executable, Finder app or disk image. Sign with Developer ID and notarize on your publishing Mac. [Preview the Elide window](docs/elide-macos.png).
- **Opens [native installers](docs/guide.md#native-installers).** Offer Windows MSI or EXE and macOS PKG or DMG. A signed descriptor pins the publisher. Users can check the file with `--verify-only` and open it with `--allow-native`.
- **Previews changes.** Use `--plan --json` for automation or `--list-files` for a verified inventory. On Linux, [`--plan --require-sandbox`](docs/sandbox.md) requires both Landlock and seccomp.
- **Adapts to the terminal.** Choose a [skin and RGB palette](docs/guide.md#style-the-installer). Capable terminals get 24-bit animation or [native Tern surfaces](docs/tern-help.png). CI, agents and redirected output get plain text.
- **Offers guided setup.** Define [guided questions](docs/guide.md#guided-installation) at build time. Users can request `--interactive` in a supported terminal, review [PATH and Windows registration options](docs/guide.md#user-path-and-windows-registration) and cancel before installation.

[Installation reports](docs/reporting.md) are disabled unless you configure an OTLP endpoint at build time. The Elide example sends none. Rhun installs no updater, background service or persistent loader.

## Ship your own release

### 1. Describe the release

Write one [descriptor](docs/guide.md#read-a-descriptor) with a product header and one row per distribution. Each row pins the exact size, SHA-256 and HTTPS URL. This excerpt selects the Linux arm64 build of Elide.

```text
Elide 1.7.0-rc.1 39 aurora #A58AFF #28BBFF #4EEBCD
linux arm64 base default zip 627381691 6914f1433bad00fea5b4b36c78f63d831bbe3a740f891ccea320fc99acfda696 https://github.com/elide-dev/elide/releases/download/v1.7.0-rc.1/elide.linux-arm64.zip
```

Try packaging the full five-distribution example with the same builder.

```sh
out=$(mktemp -d)
sh build/rhun.exe examples/elide.rhun "$out/setup.exe"
sh "$out/setup.exe" --list
```

### 2. Sign and verify

[Sign the release with GnuPG](docs/guide.md#sign-a-release). The installer embeds `elide.run` and `elide.run.sig` as readable ZIP members. At startup it verifies the signature and the executable digest, even for `--plan`.

The [Elide release pipeline](docs/guide.md#verify-upstream-provenance) verifies Sigstore build bundles and GitHub SLSA provenance before signing. Use `--require-attestation` to require a signed installer and verified upstream proof at launch.

### 3. Publish the installer

Distribute the executable directly or generate [shell and PowerShell launchers](docs/distribution.md#end-user-commands) for a versioned CDN prefix. After signing `setup.exe`, replace the example domain with your CDN and choose a new output directory.

```sh
sh build/rhun.exe --bootstrap https://downloads.example.org products/elide/1.7.0-rc.1 setup.exe dist
```

Publish `dist/installer.exe`, `dist/install.sh` and `dist/install.ps1` together. Each launcher checks the executable's SHA-256 before running it and removes its temporary copy on exit. A directly downloaded copy stays where the user saved it.

> **Authenticate the first download.** Someone who can replace a launch script can also replace its pinned digest. For independent verification, use a trusted copy of the matching builder and the publisher's public key before running the installer.

## Integrations

| Workflow | Start here |
| --- | --- |
| Package Rust binaries for multiple targets | [Cargo subcommand](cargo-rhun/README.md) |
| Build, prepare, seal or verify in CI | [GitHub Action](.github/ACTION.md) · [Bazel rules](bazel/README.md) |
| Check staged files against signed TUF metadata | [Publisher verification with `tough`](integrations/tuf/README.md) |
| Try software in a disposable container | [Docker trial](docs/docker.md) |
| Configure privacy controls and failure consent | [OTLP and PostHog](docs/reporting.md) |

## Test Rhun

Run `zig build test` or `mise run test-zig` to test the core policies directly, without a portable build. Use `mise run coverage` for a line-by-line report of the Zig modules exercised by those tests. The [testing guide](docs/quality.md) covers sanitizers, generated archives, the platform matrix and CodSpeed benchmarks for latency and memory.

## Verify the example

[`mise run container`](docs/guide.md#test-elide-in-docker) verifies all five Elide ZIPs, creates a disposable signing key and installs the matching Linux build in a network-disabled container. It compares the installed tree with the archive and runs the installed executable.

```text
Matched 1882 paths including 1630 regular files and 8 links
Installed Elide 1.7.0-rc.1+6468be8
```

This run used Linux arm64. The [piped launch test](docs/distribution.md#check-a-complete-launch-locally) also verified all 1,726 paths on macOS arm64. The [native CI matrix](.github/workflows/job.verify.yml) tests the same Linux-built executables on Linux and macOS (x86-64 and arm64) and Windows (x86-64). Each host builds a sample installer, installs a local ZIP and rejects tampered inputs.
