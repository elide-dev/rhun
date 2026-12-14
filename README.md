# ![Rhun](docs/rhun.webp)

[![Latest release][release-badge]][release] [![GitHub Actions][ci-badge]][ci] [![Zig unit coverage][coverage-badge]][coverage] [![Zig 0.16.0][zig-badge]][zig] [![Cosmopolitan 5.1.0][cosmo-badge]][cosmo]

**Rhun builds one installer for Linux, macOS and Windows.** It takes the place of the `install.sh` and `install.ps1` scripts you’d otherwise maintain for each release.

You give the **builder** a text file describing your packages. It produces a single executable with your product’s name and branding. Your users run the **installer**, which checks their OS and CPU, downloads the matching package and verifies it before installation. Nobody needs to install Rhun.

[Try it](#try-it) · [Adoption guide](docs/guide.md) · [Signing](docs/guide.md#sign-a-release) · [Mac packaging](docs/macos.md) · [CLI reference](docs/guide.md#reference) · [Development](#working-on-rhun)

## One installer, five builds

The [Elide example](examples/elide.rhun) for version 1.7.0-rc.1 lists five ZIPs totaling 2.74 GB. The **4.2 MiB** installer built with Rhun 0.5 contains the download URLs, file sizes and checksums for all five. The ZIPs stay on GitHub Releases or your CDN.

```text
rhun.exe + elide.rhun   ← your CI
     │
     ▼
elide-install.exe       ← your users
     │
     └─ downloads one ZIP
        ├─ elide.macos-arm64.zip
        ├─ elide.windows-amd64.zip
        ├─ elide.linux-arm64.zip
        ├─ elide.linux-amd64.zip
        └─ elide.linux-amd64-musl.zip
```

On a Linux x64 machine, `--musl` selects just `elide.linux-amd64-musl.zip`, a 286 MB download. On an Apple silicon Mac, the same installer selects `elide.macos-arm64.zip`. [Cosmopolitan](https://github.com/jart/cosmopolitan) makes the installer portable. You supply a build of your software for each target you support.

## Try it

From a checkout of this repository on Linux or macOS, put a [verified release of `rhun.exe`](docs/releases.md#verify-a-download) in the repository root. You can build the Elide example without a compiler.

<details>
<summary>Download and verify the 0.5 builder with the GitHub CLI</summary>

Use an authenticated `gh` with attestation support. Continue only if verification succeeds.

```sh
(
  set -eu
  repo=elide-dev/rhun
  gh release download 0.5 -R "$repo" -p rhun.exe
  commit=$(gh api "repos/$repo/git/ref/tags/0.5" --jq .object.sha)
  gh attestation verify rhun.exe -R "$repo" \
    --source-digest "$commit" --deny-self-hosted-runners
  chmod +x rhun.exe
)
```

</details>

```sh
app=$(mktemp -d)/elide-install.exe
sh ./rhun.exe examples/elide.rhun "$app"
sh "$app" --list
sh "$app" --plan
sh "$app" --preview --skin aurora
```

This builds an **unsigned development installer**. `--list` shows every package. `--plan` shows the selected file, SHA-256, destination and proposed changes. `--preview` simulates an install. All three work offline without installing Elide.

On Intel Macs, stop at `--list` because this Elide release has no Intel Mac ZIP. On Windows, run the executables directly in [PowerShell](docs/guide.md#give-users-an-install-command). To try a real install offline, follow the [tiny ZIP walkthrough](docs/guide.md#build-your-first-installer).

![Elide’s terminal installer on Apple silicon showing a verified signature, transfer speed and progress through four steps](docs/elide-install.png)

*An actual Elide installation on macOS, signed with a disposable test key.*

## Publish your own release

1. **Describe your packages.** Write a [release descriptor](docs/guide.md#read-a-descriptor) like `elide.rhun`. Start with your product name, version and colors. Add one row per package with the OS, architecture, CPU requirements, variant, format, size, SHA-256 and HTTPS URL. A variant named `musl` gives users the `--musl` flag. A [`libc` line](docs/guide.md#select-by-host-c-library) lets the installer pick it on musl or old glibc hosts.
2. **Sign the installer.** The [signing workflow](docs/guide.md#sign-a-release) uses `--prepare` to bind the descriptor to the executable. Sign it with GnuPG, then use `--seal` to embed `elide.run` and `elide.run.sig` as readable ZIP entries. The installer checks both the signature and executable digest at startup, even for `--plan`.
3. **Publish one download.** Host the installer alongside your packages. For a one-line install command, use `--bootstrap` to generate [shell and PowerShell launchers](docs/distribution.md) for your CDN. Each launcher checks the installer’s digest and removes its temporary copy on exit. You can discard the builder.

> **Authenticate the first download.** A self-check runs after the executable starts. Before running an installer, verify it with `--verify` using an independently trusted copy of the matching builder and the publisher’s public key, or authenticate it through your distribution channel.

For [Elide’s upstream provenance](docs/guide.md#verify-upstream-provenance), the release job verifies Sigstore bundles and GitHub build attestations before signing. Users can pass `--require-attestation` to require a signed installer and valid embedded proof.

## On the user’s machine

| Goal | How it works |
| --- | --- |
| Review the install | [`--plan --json`](docs/guide.md#inspect-an-install) works offline. Linux users can [require a sandbox](docs/sandbox.md). `--list-files` fetches and verifies the archive for a full inventory. |
| Install a large ZIP | The installer downloads parallel byte ranges over [TLS 1.3 with proxy support](docs/guide.md#https-and-proxies), verifies the file and extracts entries concurrently into a new directory. It refuses to overwrite an existing installation unless the release [opts in to upgrades](docs/guide.md#upgrade-in-place), which replace only the files a previous installation recorded. |
| Choose settings | Publishers can define [guided questions](docs/guide.md#guided-installation) for `--interactive`. [PATH and Windows registry changes](docs/guide.md#user-path-and-windows-registration) are opt-in unless a release [enables PATH by default](docs/guide.md#path-by-default). |
| Use a graphical installer | Ship a [Developer ID signed and notarized Mac app](docs/macos.md) or hand off to a verified [MSI, EXE, PKG or DMG](docs/guide.md#native-installers) with user approval. |
| Use a terminal or CI | [Skins](docs/guide.md#style-the-installer) adapt to 24-bit color and [Tern surfaces](docs/tern-help.png). Agents, CI and redirected output get plain text. |

A default ZIP install leaves only your software tree. Rhun installs no service or updater. [Installation reporting](docs/reporting.md) requires a publisher-configured endpoint. The Elide example sends no reports.

## Integrations

[Cargo](cargo-rhun/README.md) · [GitHub Actions](.github/ACTION.md) · [Bazel](bazel/README.md) · [Docker trials](docs/docker.md) · [TUF verification](integrations/tuf/README.md) · [S3 and CDN layout](docs/distribution.md#object-layout)

## Working on Rhun

Review [mise.toml](mise.toml) and [mise.lock](mise.lock) before trusting the checkout. For the fastest test loop, mise can fetch just Zig 0.16.0.

```sh
mise trust
mise exec zig -- zig build test
mise run --skip-tools ci-zig
mise run --skip-tools coverage
```

`ci-zig` checks formatting and runs Debug and ReleaseSafe tests. The [coverage task](docs/quality.md#read-the-coverage-report) needs Clang and LLVM. [Codecov](https://app.codecov.io/gh/elide-dev/rhun) measures the Zig lines compiled into the native unit tests. The [platform matrix](.github/workflows/job.verify.yml) tests the packaged executables separately.

For the [full build](docs/guide.md#try-it-locally), run `mise install` and `mise run build`. Zig emits C in ReleaseSafe mode and Cosmocc builds the portable executables. See the [testing guide](docs/quality.md) for sanitizers, fuzzing, CodSpeed benchmarks and [installing Elide in Docker](docs/guide.md#test-elide-in-docker).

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
