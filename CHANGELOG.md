# Changelog

## 0.12 (2026-12-18)

**Rhun now sizes ZIP extraction buffers automatically on small runners.** The installer uses one thirty-second of physical memory, capped at 384 MiB across workers. On Linux it also respects visible cgroup memory limits. A 512 MiB container gets 16 MiB of ZIP output buffers without any changes to your workflow.

* **[ZIP extraction](https://github.com/elide-dev/rhun/blob/0.12/docs/zip.md)** reuses archive paths and skips redundant directory creation. Use `--trace` to see the budget and selected decoders. Set `RHUN_ZIP_BUFFER_MIB=0` to stream every DEFLATE entry.
* **[Compressed tar archives](https://github.com/elide-dev/rhun/blob/0.12/docs/tar.md)** use libdeflate for small gzip members, batch small Zstandard frames and check XZ CRC-64 eight bytes at a time. The portable installer uses zlib-ng for streaming gzip and ZIP. XZ batches now respect host memory limits.
* **[Platform requirements](https://github.com/elide-dev/rhun/blob/0.12/docs/guide.md)** let publishers declare `macos>=12.3` or `windows>=10.0.19045` on a release row. Linux now enforces the declared glibc minimum even with `--libc=glibc`. If no compatible build is available, Rhun reports the requirement before downloading.

[Download and verify the builder](https://github.com/elide-dev/rhun/blob/0.12/docs/releases.md#verify-a-download), then rebuild your installer. Prepare and sign a fresh descriptor for signed releases.

[Changes](https://github.com/elide-dev/rhun/pull/48) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.11...0.12)

## 0.11 (2026-12-15)

**Rhun can start extracting a signed Zstandard archive while it downloads.** Publishers can add [ordered SHA-256 chunk digests](https://github.com/elide-dev/rhun/blob/0.11/docs/tar.md#overlap-authenticated-transfer-and-extraction) to the signed descriptor. Rhun checks each 4 MiB chunk before decoding it into a private tree. The whole archive must still pass verification before publication. Existing descriptors keep their current behavior.

* **[Large ZIP members](https://github.com/elide-dev/rhun/blob/0.11/docs/zip.md)** start first. Two workers can each use up to 192 MiB of block output space. Larger members stream in 64 KiB buffers. Both paths check the CRC and exact input and output lengths.
* **[Parallel Zstandard frames](https://github.com/elide-dev/rhun/blob/0.11/docs/tar.md#a-two-worker-zstandard-profile)** give publishers another option for full bundles and overlays. The example producer emits independent 32 MiB frames so two fit a decode batch. On the Elide Linux AMD64 1.7.0-rc.1 tar, this increased compressed size by 2.7%.
* **[JSONL timing](https://github.com/elide-dev/rhun/blob/0.11/docs/events.md)** can now show transfer, verification and extraction overlapping on the same archive. Use the union of those intervals to measure elapsed time.
* **[Trusted stages](https://github.com/elide-dev/rhun/blob/0.11/docs/stages.md)** include the published 0.10 template when explicitly allowed. The default requires the current template.

[Download and verify the builder](https://github.com/elide-dev/rhun/blob/0.11/docs/releases.md#verify-a-download), then rebuild your installer. Prepare and sign a fresh descriptor for signed releases.

[Changes](https://github.com/elide-dev/rhun/pull/45) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.10...0.11)

## 0.10 (2026-12-15)

**Rhun now gives XZ preference in close calls only with eight or more workers.** With fewer workers, it favors Zstandard, gzip and ZIP when their estimated total time is within 15% of the fastest option. XZ can still win on slow connections. When expanded sizes are missing, competing formats share a size estimate. Use `--installer-format=txz` to select XZ explicitly.

* **[Managed upgrades](https://github.com/elide-dev/rhun/blob/0.10/docs/upgrade.md)** remember installed components and fetch them for the new version. If a saved component is unavailable, the upgrade stops. Use `--only-base` to drop all saved components.
* **[Component requirements](https://github.com/elide-dev/rhun/blob/0.10/docs/guide.md#stable-destinations-and-components)** let publishers declare prerequisites such as `requires jvm jdk` and groups without archives. Plans list each archive once in installation order. Check `requested` and `keeping` in `--plan --json`, and include every selected archive when pinning digests or installing offline.
* **GitHub proofs** can identify a version-matched publishing tag. Plans report the publishing ref and commit. Release tags can carry build metadata such as `+20261213`. Exact pins still require the whole tag. Embedded proofs have an extra 128 KiB of space, bringing the combined limit to 262,055 bytes.
* **[Trusted stages](https://github.com/elide-dev/rhun/blob/0.10/docs/stages.md)** now include the published 0.9 template when explicitly allowed. The default requires the current template.

**Upgrading from 0.9 or earlier** requires repeating your `--with-NAME` flags once because older manifests contain only file paths. Older installers cannot read the new component records. Files added by other tools remain outside Rhun’s ownership.

[Download and verify the builder](https://github.com/elide-dev/rhun/blob/0.10/docs/releases.md#verify-a-download), then rebuild your installer. Prepare and sign a fresh descriptor for signed releases.

[Changes](https://github.com/elide-dev/rhun/pull/40) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.9...0.10)

## 0.9 (2026-12-15)

**Rhun verifies archives as their bytes arrive.** Existing SHA-256 descriptors work unchanged. On a generated 152 MB ZIP, median read and verification time fell from **707 to 299 ms** on x86-64 and **614 to 209 ms** on ARM64. BLAKE3 took 272 ms with AVX-512 and 211 ms with NEON. These are three-run medians on GitHub-hosted Linux. See the [release candidate](https://github.com/elide-dev/rhun/actions/runs/49440096431), [previous run](https://github.com/elide-dev/rhun/actions/runs/49437726504) and [fixture details with AVX2 measurements](https://github.com/elide-dev/rhun/blob/0.9/docs/quality.md#measure-streaming-verification).

* **[Streaming digests](https://github.com/elide-dev/rhun/blob/0.9/docs/guide.md#choose-an-archive-digest)** use SHA-NI or ARM SHA2 where available. Portable archives can opt into BLAKE3-256 with `blake3:HEX`. Use `--trace` to see the selected backend. Native installers and GitHub proofs require SHA-256.
* **Archive selection** favors Zstandard, then XZ, gzip and ZIP among formats within 15% of the fastest estimated download plus unpack time. Use `--installer-format` to request a particular format.
* **Offline components** can stage and verify while the base installs. Rhun checks length, EOF and digest before extraction, applies overlays in order and publishes only after all components succeed. Use `--jobs 1` for serial staging.
* **[GitHub immutable releases](https://github.com/elide-dev/rhun/blob/0.9/docs/guide.md#verify-an-immutable-github-release)** can be verified offline from an embedded bundle or `--release-bundle FILE`. Require the proof with `--require-release-attestation`. Plans report the verified repository, tag and asset subjects separately from build provenance.
* **[Larger releases](https://github.com/elide-dev/rhun/blob/0.9/docs/guide.md#read-a-descriptor)** can include 128 distribution rows and 130,983 input bytes, including proofs. The builder identifies the distribution row for a failed build signature or unmatched subject.
* **[One-call CI installs](https://github.com/elide-dev/rhun/blob/0.9/docs/guide.md#pin-a-release-and-install-in-one-ci-invocation)** can require an exact `--expect-release=OWNER/REPO@TAG` even for CDN-only installers. Use `--strict-ci` to disable prompts, PATH changes, registry integration and reporting. `--allow-origin` restricts requests and redirects to explicit HTTPS origins.
* **[Trusted installer stages](https://github.com/elide-dev/rhun/blob/0.9/docs/stages.md)** let one pinned builder authenticate the published 0.7 and 0.8 stages when explicitly allowed. The default still requires the builder’s own stage. Use `--run` or `--run-stdin` with `--current-policy` and `--strict-ci` to apply current checks to an older signed descriptor.
* **[Component pins](https://github.com/elide-dev/rhun/blob/0.9/docs/guide.md#pin-the-base-and-components)** bind the approved name, algorithm and digest before any download or cache access. If you combine `--install-digest` with `--with-NAME`, use a signed installer and add `--component-digest=NAME:sha256:HEX` or the BLAKE3 equivalent for each selection.
* **[JSONL events](https://github.com/elide-dev/rhun/blob/0.9/docs/events.md)** report active hash time and separate staging, publication and cleanup. Opt into `--events=jsonl-v2` to also report selected formats, actual archive sources, transfer attempts and separate release and build verification status. Reads and verification overlap. Use the result record for total elapsed time.

[Download and verify the builder](https://github.com/elide-dev/rhun/blob/0.9/docs/releases.md#verify-a-download), then rebuild your installer. Signed releases need a freshly prepared and signed descriptor.

[Streaming verification](https://github.com/elide-dev/rhun/pull/26) · [CI verification](https://github.com/elide-dev/rhun/pull/32) · [Large descriptors](https://github.com/elide-dev/rhun/pull/36) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.8...0.9)

## 0.8 (2026-12-14)

**Rhun now overlaps downloads and verification with installation.** For example, `--with-python` can fetch Python while the base runtime downloads and unpacks. Rhun checks each archive before extraction, applies overlays in order and publishes the tree only when every required component succeeds. Use `--jobs 1` for lower memory and temporary disk use.

In a [seven-round GitHub-hosted benchmark](https://github.com/elide-dev/rhun/actions/runs/49410515605), overlapping transfers cut the median Elide plus Python ZIP installation from **19.88 s to 17.02 s** on two CPUs. The p95 fell from 21.46 s to 17.44 s. Both runs peaked at 627 MiB RSS. The local TLS server allowed 128 MiB/s per archive. Results depend on network and CPU.

* **Archive selection.** Add Zstandard tar with `tzst`. Rhun estimates download and decode time from the compatible rows, using file sizes, bandwidth, CPU capabilities and worker count. Override the estimate with `--mbps` or select a format with `--installer-format`. Short and long extensions such as `.txz` and `.tar.xz` both work.
* **Parallel extraction.** [ZIP entries](https://github.com/elide-dev/rhun/blob/0.8/docs/zip.md), [indexed XZ blocks and independent Zstandard frames](https://github.com/elide-dev/rhun/blob/0.8/docs/tar.md) can decode in parallel. A single stream still runs sequentially. The embedded libdeflate decoder selects BMI2 and SSSE3 or ARM NEON where available. CRC-32 can use AVX-512, AVX2 or ARM acceleration. Run with `--trace` to see the selected ZIP paths.
* **GitHub downloads.** Keep a custom CDN as the default and use [`--github`](https://github.com/elide-dev/rhun/blob/0.8/docs/distribution.md#github-release-assets) for GitHub release assets. Token use is restricted to GitHub's asset API. Use `--tool-cache` to reuse archive bytes in the runner cache with fresh size and digest checks.
* **CI output.** Follow overlapping operations with [`--events=jsonl`](https://github.com/elide-dev/rhun/blob/0.8/docs/events.md) or use [`--github-actions`](https://github.com/elide-dev/rhun/blob/0.8/docs/actions.md) for workflow groups, annotations and an optional job summary.
* **Startup.** The Unix launcher uses `sh`, `uname`, `mktemp`, `dd`, `chmod` and `rm` when no system APE loader is installed. The download script saves the executable in a temporary directory, checks its digest and runs it from disk. Windows runs the executable directly.

[Download and verify the 0.8 builder](https://github.com/elide-dev/rhun/blob/0.8/docs/releases.md#verify-a-download), then rebuild your installer. Prepare and sign a fresh descriptor for signed releases. Keep the matching builder to verify older installers.

[Implementation and tests](https://github.com/elide-dev/rhun/pull/21) · [Benchmark](https://github.com/elide-dev/rhun/blob/0.8/docs/quality.md#measure-component-downloads) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.7...0.8)

## 0.7 (2026-12-14)

**Rhun and the installers it builds now run on Apple silicon without Xcode Command Line Tools.** The builder, signed installers and unsigned installers carry a precompiled Cosmopolitan loader. It fits in the space previously used for the C source.

The portable installer includes HTTPS, CA roots, signature verification and archive extraction. Unix startup still needs [basic shell utilities and executable temporary storage](https://github.com/elide-dev/rhun/blob/0.7/docs/guide.md#running-the-portable-executable) when no system APE loader is installed. Windows runs the executable directly.

CI checks static linkage for both CPU architectures in all three executables. The [five-host test matrix](https://github.com/elide-dev/rhun/blob/0.7/docs/quality.md#test-the-shipping-code) packages and installs an unsigned ZIP and a signed TXZ with a minimal PATH that excludes compilers, system APE loaders, curl, OpenSSL, tar, unzip and xz.

[Download and verify the 0.7 builder](https://github.com/elide-dev/rhun/blob/0.7/docs/releases.md#verify-a-download), then rebuild your installer to include the loader. For signed releases, prepare and sign a fresh descriptor. Keep the matching builder to verify previously published installers.

[Implementation and tests](https://github.com/elide-dev/rhun/pull/16) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.6...0.7)

## 0.6 (2026-12-14)

Rhun 0.6 adds in-place upgrades, optional components and a simpler terminal display. The [Elide example](https://github.com/elide-dev/rhun/blob/0.6/examples/elide.rhun) covers five platform builds and 23 verified archives in one installer.

### For publishers

- Set a stable XDG destination, an environment override and a Unix launcher in the descriptor. A [manifest](https://github.com/elide-dev/rhun/blob/0.6/docs/upgrade.md) lets upgrades replace and prune owned files while keeping user files. In-place updates require hard links and publish one file at a time. Descriptors without a manifest still require a new directory.
- Offer [TXZ or TGZ alongside ZIP](https://github.com/elide-dev/rhun/blob/0.6/docs/tar.md). The installer selects the smallest compatible compressed archive and can choose a static musl build when the host lacks a suitable glibc.
- Ship [named components](https://github.com/elide-dev/rhun/blob/0.6/docs/guide.md#stable-destinations-and-components) such as `--with-python`. Rhun checks independent build signatures in parallel. The installer checks each archive against its own digest and combines them in private staging before publishing the installation.
- Keep the built-in artwork or [supply a Zig renderer](https://github.com/elide-dev/rhun/blob/0.6/docs/guide.md#custom-terminal-renderers) for the animation, layout or both. The default view uses one progress bar and shows **Attestation verified** when the signed installer verifies upstream proof.

### For users

Use `--install-dir` to choose a destination and `--no-path` to skip launcher and profile changes. CI scripts can pass `-y`, `--yes` or `--noninteractive`. The shell bootstrap now supports stock macOS curl with a TLS 1.2 minimum and three retries. Archive downloads still require TLS 1.3.

### Upgrading the builder

[Download and verify Rhun 0.6](https://github.com/elide-dev/rhun/blob/0.6/docs/releases.md#verify-a-download). Prepare and sign a fresh descriptor when rebuilding a signed installer. Keep the matching builder for verifying earlier installers. Check variant names against the [new flags](https://github.com/elide-dev/rhun/blob/0.6/docs/guide.md#reference), including the reserved `with-` prefix.

Source builds now pin the replacement [Cosmocc 5.1.0 archive](https://github.com/jart/cosmopolitan/releases/tag/5.1.0). If a previous 5.1.0 install is cached, use a fresh mise install of that tool to match CI.

[Installer changes and tests](https://github.com/elide-dev/rhun/pull/13) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.5...0.6)

## 0.5 (2026-12-14)

Rhun 0.5 builds the portable builder and both installer stages with [Cosmopolitan 5.1.0](https://github.com/jart/cosmopolitan/releases/tag/5.1.0). The same installer runs on Linux, macOS and Windows.

### For publishers

[Download and verify the builder](https://github.com/elide-dev/rhun/blob/0.5/docs/releases.md#verify-a-download). Existing descriptors and commands still work. When moving a signed installer to 0.5, prepare and sign a new descriptor because the signature covers the installer executable. Keep the matching builder for verifying earlier installers.

### For contributors

- Run `mise install` even if you already have Cosmocc 5.1.0. On Linux and macOS it restores missing execute permissions and linker aliases inside the pinned toolchain. Changes to the mise pins now rebuild the portable libraries and objects.
- Run `mise exec zig -- zig build test` for the fast Zig suite. [Codecov](https://app.codecov.io/gh/elide-dev/rhun) reports instrumented lines from that suite.
- Pull requests can now compare builder and installer latency against the base commit on the same runner. See [testing and performance](https://github.com/elide-dev/rhun/blob/0.5/docs/quality.md).

[Adoption guide](https://github.com/elide-dev/rhun/blob/0.5/README.md) · [Toolchain upgrade and benchmark results](https://github.com/elide-dev/rhun/pull/10) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.4...0.5)

## 0.4 (2026-12-14)

Rhun now builds the portable builder, both installer stages and the Universal 2 Mac installer from Zig 0.16.0 in ReleaseSafe mode. Cosmopolitan still supplies a single executable for Linux, macOS and Windows.

### For publishers

[Verify the builder](https://github.com/elide-dev/rhun/blob/0.4/docs/releases.md#verify-a-download) and use the same descriptor and commands as before. Zig is only needed when building Rhun from source. Keep the matching builder for each signed installer. When moving a release to 0.4, prepare and sign a fresh descriptor because its signature covers the installer stage.

- The descriptor parser checks numeric bounds and reserves the installer’s flag names. It rejects ambiguous distribution rows and duplicate policy settings.
- A parallel download must match the requested byte ranges. Conflicting range headers cause a retry with one connection.
- The ZIP reader checks local and central headers, bounded sizes, paths and link targets before extraction.

### For contributors

Run `zig build test` for fast native checks. `mise run coverage` produces an LCOV report for source lines compiled into those tests, with HTML when lcov is installed. CI also exercises the generated C with sanitizers, tests 4,096 generated archive and descriptor pairs, and measures process latency and memory with nextest and CodSpeed. [Read the testing guide](https://github.com/elide-dev/rhun/blob/0.4/docs/quality.md).

[Implementation and CI checks](https://github.com/elide-dev/rhun/pull/7) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.3...0.4)

## 0.3 (2026-12-14)

Rhun can now turn a signed portable installer into a native Mac command, a Finder app or a read-only disk image. [Verify the builder](https://github.com/elide-dev/rhun/blob/0.3/docs/releases.md#verify-a-download), then follow the [Mac packaging guide](https://github.com/elide-dev/rhun/blob/0.3/docs/macos.md).

### For publishers

- Use `--macos` with your public key and a portable installer sealed by this builder. Each Universal 2 slice verifies the embedded release, signature and any upstream proof before installation.
- Package on a Mac with your Developer ID Application identity and a notarytool Keychain profile. Rhun signs with hardened runtime, submits to Apple and staples tickets to apps and disk images. The standalone CLI uses online ticket verification.
- Use `--ad-hoc` for local tests. CI covers both Mac architectures using ad hoc signatures and simulated notarization responses. The release contains the signed Rhun builder. Publishers sign and notarize their own Mac deliverables.

### For users

The [Mac window](https://github.com/elide-dev/rhun/blob/0.3/docs/elide-macos.png) shows the source, digest and proposed changes before approval. PATH changes and optional reporting start unchecked. Use `--gui` from the native command to open the same window.

The native installer supports Intel and Apple silicon on macOS 12 or later without developer tools or Rosetta. Your release needs a matching product download for each supported architecture. The portable installer and existing shell and PowerShell launchers remain available. The variant name `gui` is now reserved.

[Implementation and CI checks](https://github.com/elide-dev/rhun/pull/4) · [Full comparison](https://github.com/elide-dev/rhun/compare/0.2...0.3)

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
