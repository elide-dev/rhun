# ![Rhun](docs/rhun.webp)

[![Latest release][release-badge]][release] [![GitHub Actions][ci-badge]][ci] [![Zig unit coverage][coverage-badge]][coverage] [![Zig 0.16.0][zig-badge]][zig] [![Cosmopolitan 5.1.0][cosmo-badge]][cosmo]

**Rhun builds one installer for Linux, macOS and Windows.** It takes the place of the `install.sh` and `install.ps1` scripts you’d otherwise maintain for each release.

Give the **builder** a text file describing your packages. It produces a single executable with your product’s name and branding. The **installer** checks the host, downloads and verifies the matching archives, and installs or updates your software. Nobody needs to install Rhun.

The portable builder and installers run without a compiler, including on Apple silicon. The executable includes HTTPS, certificate roots and signature verification. It extracts ZIP files and tar archives compressed with gzip, XZ or Zstandard. On Unix, the [APE launcher](docs/guide.md#running-the-portable-executable) uses `sh` and five utilities — `uname`, `mktemp`, `dd`, `chmod` and `rm`. Windows runs the executable directly.

[Try it](#try-it) · [Terminal design](#customize-the-terminal) · [Adoption guide](docs/guide.md) · [Signing](docs/guide.md#sign-a-release) · [Mac packaging](docs/macos.md) · [CLI reference](docs/guide.md#reference) · [Development](#working-on-rhun)

![Elide’s terminal installer on Apple silicon showing the verified attestation and download progress](docs/elide-install.png)

*A real Elide installation on macOS, signed with a disposable test key. Open the [offline replay](docs/guide.html) locally to watch it run.*

## One installer, five builds

The [Elide 1.7.0-rc.1 example](examples/elide.rhun) covers five platform builds, three archive formats and optional Python support. The installer embeds the checksums, URLs and provenance for all 23 archives. The files stay on GitHub Releases or your CDN.

On Linux x64, the installer selects the static musl build when glibc is missing or older than 2.17. Rhun uses archive sizes, estimated bandwidth and CPU capabilities to choose a format. For example, on Apple silicon it can choose between a 431 MB TXZ and a 614 MB ZIP. With `--with-python`, it can fetch and verify Python while installing the base. It publishes the tree once both succeed.

Elide installs in `$XDG_DATA_HOME/elide` (usually `~/.local/share/elide`) unless you set `ELIDE_HOME` or pass `--install-dir`. The [ownership manifest](docs/upgrade.md) lets repeat installations prune obsolete files while preserving user files. On Unix the installer links `~/.local/bin/elide` unless you pass `--no-path`.

## Try it

From a checkout of [Rhun 0.8](https://github.com/elide-dev/rhun/tree/0.8) on Linux or macOS, put a [verified copy of `rhun.exe`](docs/releases.md#verify-a-download) in the repository root. You can package and preview Elide without a compiler.

<details>
<summary>Download and verify the 0.8 builder with the GitHub CLI</summary>

Use an authenticated `gh` with attestation support. Continue only if verification succeeds.

```sh
(
  set -eu
  repo=elide-dev/rhun
  version=0.8
  gh release download "$version" -R "$repo" -p rhun.exe
  commit=$(gh api "repos/$repo/git/ref/tags/$version" --jq .object.sha)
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

## Customize the terminal

Pick Aurora, Ember or Tide and three brand colors in the [descriptor](docs/guide.md#style-the-installer). The default layout shows one progress bar, the current step and transfer details. **Attestation verified** appears when a signed installer verifies the upstream proof. Signed installers without a proof show **OpenPGP verified**.

For a custom design, start with [pulse.zig](examples/pulse.zig). Implement `animation` to draw the artwork on the right, `layout` to arrange the whole view, or both. From a [source checkout](docs/guide.md#try-it-locally), build and preview your renderer with these commands.

```sh
make TUI=examples/pulse.zig
sh build/elide-install.exe --preview
```

Run `make` again to restore the default. The [renderer API](docs/guide.md#custom-terminal-renderers) keeps plain output for CI and redirected streams.

## Publish your own release

1. **Describe your packages.** Write a [release descriptor](docs/guide.md#read-a-descriptor) like `elide.rhun`. Start with your product name, version and colors. Add one row per package with the OS, architecture, CPU requirements, variant, format, size, SHA-256 and HTTPS URL. Optionally declare a libc requirement or a named component.
2. **Sign the installer.** The [signing workflow](docs/guide.md#sign-a-release) uses `--prepare` to bind the descriptor to the executable. Sign it with GnuPG, then use `--seal` to embed `elide.run` and `elide.run.sig` as readable ZIP entries. The installer checks both the signature and executable digest at startup, even for `--plan`.
3. **Publish one download.** Host the installer alongside your packages. For a one-line install command, use `--bootstrap` to generate [shell and PowerShell launchers](docs/distribution.md) for your CDN. Each launcher checks the installer’s digest and removes its temporary copy on exit. You can discard the builder.

> **Authenticate the first download.** A self-check runs after the executable starts. Before running an installer, verify it with `--verify` using an independently trusted copy of the matching builder and the publisher’s public key, or authenticate it through your distribution channel.

For [Elide’s upstream provenance](docs/guide.md#verify-upstream-provenance), the release job verifies Sigstore bundles and GitHub build attestations before signing. Users can pass `--require-attestation` to require a signed installer and valid embedded proof.

## On the user’s machine

| Goal | How it works |
| --- | --- |
| Review the install | [`--plan --json`](docs/guide.md#inspect-an-install) works offline. Linux users can [require a sandbox](docs/sandbox.md). `--list-files` fetches and verifies the archive for a full inventory. |
| Install or upgrade | The installer downloads ZIP or [compressed tar](docs/tar.md) over [TLS 1.3](docs/guide.md#https-and-proxies) and verifies it before extraction. Existing destinations require a descriptor with a manifest. |
| Choose settings | Publishers can define [guided questions](docs/guide.md#guided-installation) for `--interactive`. A descriptor can enable [Unix PATH integration](docs/guide.md#user-path-and-windows-registration) by default. Windows registry changes require opt-in. |
| Use a graphical installer | Ship a [Developer ID signed and notarized Mac app](docs/macos.md) or hand off to a verified [MSI, EXE, PKG or DMG](docs/guide.md#native-installers) with user approval. |
| Use a terminal or CI | [Skins](docs/guide.md#style-the-installer) adapt to 24-bit color and [Tern surfaces](docs/tern-help.png). Developers can [replace the animation or layout](docs/guide.md#custom-terminal-renderers). CI gets plain text by default, [JSON Lines events](docs/events.md) with `--events=jsonl` or [workflow groups and a summary](docs/actions.md) with `--github-actions`. |

Use [`--github`](docs/distribution.md#github-release-assets) to prefer GitHub assets over a publisher's CDN. On Actions runners, `--tool-cache` can reuse verified archive downloads. Both flags are optional.

[`--jobs`](docs/guide.md#reference) shares a worker budget across downloads, verification and unpacking. Independent [ZIP entries](docs/zip.md), [XZ blocks and Zstandard frames](docs/tar.md) can decode in parallel. Use `--trace` to see the ZIP decoder and CRC instructions selected on your machine.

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
