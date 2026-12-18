# Rhun adoption guide

[Project overview](../README.md) · [Release layout](distribution.md) · [Offline replay](guide.html)

This guide takes you from an offline test with a tiny ZIP to a signed, multi-platform release. Run the commands from the repository root unless a step specifies another directory.

**Rhun is a release tool.** Run it in a temporary workspace, publish your product installer and discard the builder. Your users see your product name and version. They never install Rhun. The same portable executable runs on Linux, macOS and Windows, either directly or through [generated curl and PowerShell launchers](distribution.md).

HTTPS, ZIP and compressed tar extraction and signature checks are built in. A ZIP install leaves only the software tree by default. Signed releases can also open a [native graphical installer](#native-installers). PATH integration, Windows registration, guided setup and [installation reports](reporting.md) are optional. No background service, post-install script or updater runs.

The launchers clean up their temporary executable on exit. A copy you download yourself stays where you saved it. Neither route creates a Rhun directory, a loader cache or a settings file in your home directory.

## Running the portable executable

On Windows, run the `.exe` directly. On Linux and macOS, give the file execute permission and run it with `sh`. If the system has no `ape` loader, the shell extracts the bundled loader into a private directory under `$TMPDIR` (default `/tmp`) and removes it on exit. That directory must allow execution. The shell uses only `uname`, `mktemp`, `dd`, `chmod` and `rm`. The loaders are precompiled for both Intel and Apple silicon. No compiler or external decompression tool is needed. The optional [download script](distribution.md) also uses `curl` and one of `sha256sum`, `shasum` or `openssl`.

The portable installer embeds its CA bundle and links curl and Mbed TLS statically. It handles archives internally using Cosmopolitan's zlib, libdeflate, XZ Embedded and Zstandard. For offline installation, supply the matching local archive with `--archive`. The optional shell bootstrap still uses host tools to download the executable, and native package handoff uses the platform installer.

![Signed Elide installer with a violet, blue and mint progress bar on macOS arm64](elide-install.png)

*Captured from a real Elide install on macOS arm64 using a disposable test key.* [Replay the three skins and compare color modes](skins.html) by opening the gallery locally.

[Try it locally](#try-it-locally) · [Adopt Rhun](#adopt-rhun) · [Inspect an install](#inspect-an-install) · [Guided installation](#guided-installation) · [Style the installer](#style-the-installer) · [Sign a release](#sign-a-release) · [Test Elide](#test-elide-in-docker) · [Reference](#reference)

## Try it locally

Start with a tiny ZIP and an **unsigned development installer**. The example uses a local archive, so you can test the whole install without publishing anything.

If you already have a [verified builder](releases.md#verify-a-download), put it in `build/`, run `chmod +x build/rhun.exe` on Unix and skip the source build. Otherwise, from the repository root on macOS or Linux, review [mise.toml](../mise.toml) and [mise.lock](../mise.lock), then run the following commands.

```sh
mise trust
mise install
mise run build
```

The source build needs Python 3.11+, mise, make, curl, tar with xz and bzip2 support, and shasum. Mise installs Zig 0.16.0 and Cosmocc 5.1.0. It also installs the pinned Elide development CLI where available. You can build Rhun on Intel Macs without the Elide CLI. The [bootstrap script](../scripts/deps.sh) verifies the Mbed TLS, curl and CA bundle downloads before building. Once you have `build/rhun.exe`, you can package new releases without recompiling Rhun.

On Linux and macOS, `mise install` restores missing execute bits and `ld.bfd` links inside the pinned Cosmocc 5.1.0 toolchain. Run it even if you already have that version installed.

On macOS the source build also uses the Apple SDK to compile a Universal 2 template. Release builders include it. See [Mac packaging](macos.md#build-from-source) for portable-only builds.

### Build your first installer

Run this from the repository root with Python 3.11 or newer. The command creates a fresh working directory and prints its location.

```sh
demo=$(mktemp -d)
echo "$demo"
python3 - "$demo" <<'PY'
import hashlib, pathlib, platform, sys, zipfile

root = pathlib.Path(sys.argv[1])
os = {"Darwin": "macos", "Linux": "linux"}[platform.system()]
arch = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "amd64"}[platform.machine()]
with zipfile.ZipFile(root / "hello.zip", "w", zipfile.ZIP_DEFLATED) as archive:
    archive.writestr("share/hello.txt", "Hello from Rhun!\n")
data = (root / "hello.zip").read_bytes()
(root / "hello.rhun").write_text(
    "Hello 1.0.0 39\n"
    f"{os} {arch} base default zip {len(data)} "
    f"{hashlib.sha256(data).hexdigest()} https://example.invalid/hello.zip\n"
)
PY

sh build/rhun.exe "$demo/hello.rhun" "$demo/install.exe"
sh "$demo/install.exe" --plan --prefix "$demo/app"
sh "$demo/install.exe" --archive "$demo/hello.zip" --prefix "$demo/app"
cat "$demo/app/share/hello.txt"
```

You should see **Hello from Rhun!** Try the install command again. Rhun refuses to overwrite the existing directory. Change a byte in the ZIP and choose a new destination to see integrity verification fail.

## Adopt Rhun

The **builder** belongs in your release pipeline. The **installer** is the only executable you hand to users. A descriptor connects them.

1. **Package the installed tree.** Put `bin/mytool` at the archive root if you want `$prefix/bin/mytool`. Rhun keeps every directory level. Preserve Unix executable bits and keep the Windows ZIP free of symlinks.
2. **Verify your release artifacts.** Enforce your signing and provenance policy before generating the descriptor. Compute the byte count and [digest](#choose-an-archive-digest) from each verified archive. Publish those exact bytes at stable HTTPS URLs with byte-range support.
3. **Write one row per distribution.** Start from [the Elide descriptor](../examples/elide.rhun). Use `default` for the usual download and name optional variants after the flags you want users to type.
4. **Package and test.** Use the unsigned builder command below while iterating. For a release, follow [Sign a release](#sign-a-release) using the same reviewed input.

```sh
sh build/rhun.exe examples/elide.rhun ./try-elide.exe
sh ./try-elide.exe --help
sh ./try-elide.exe --plan
```

### Choose a build integration

The developer can discard the builder and its checkout once the release has been signed, verified and staged. Keep the reviewed build inputs or an authenticated builder digest in your release records so you can reproduce verification.

| Build environment | How it fits |
| --- | --- |
| [Cargo](../cargo-rhun/README.md) | Run `cargo rhun` from a temporary checkout. Package a binary target or combine prebuilt binaries from several Rust target triples. |
| [GitHub Actions](../.github/ACTION.md) | Supply a trusted builder and descriptor to the composite action. It returns a file path and SHA-256. Signing stays in a separate step. |
| [Bazel](../bazel/README.md) | Load `rhun_installer`, `rhun_prepare`, `rhun_seal` and `rhun_verify` in a Bzlmod workspace. |
| [TUF](../integrations/tuf/README.md) | Use `tough` to verify a frozen staging directory against signed targets and an independent root before publishing. |
| [Docker](docker.md) | Try a signed installation in disposable containers. Run the installed command offline with a read-only installation. |

### Generate launch scripts

The [distribution guide](distribution.md) walks through building and signing for S3 and a CDN. Here is a local example using the verified Elide archive names and an **unsigned development build**. Both commands accept the same CDN base and prefix. Replace the sample domain before publishing.

```sh
base=https://downloads.example.org
prefix=products/elide/1.7.0-rc.1
stage=$(mktemp -d)
sh build/rhun.exe --cdn "$base" "$prefix" examples/elide.rhun "$stage/release.rhun"
sh build/rhun.exe "$stage/release.rhun" "$stage/elide-install.exe"
sh build/rhun.exe --bootstrap "$base" "$prefix" "$stage/elide-install.exe" "$stage/dist"
```

Under the versioned prefix, serve `install.sh`, `install.ps1`, `installer.exe` and `assets/<each original archive name>`. Omit the `--cdn` step and build from the original descriptor to keep downloading archives from GitHub. The public launch scripts point to the final installer and check its digest before running it. Generate them **after** signing the production installer.

A user who trusts the script source can request an offline plan from Bash or Zsh with curl supporting TLS 1.2 or newer. The launcher downloads the installer. The plan itself fetches no software archive.

```sh
(set -o pipefail && curl -qfsSL --proto '=https' --tlsv1.2 --retry 3 https://downloads.example.org/products/elide/1.7.0-rc.1/install.sh | sh -s -- --plan)
```

Remove `--plan` to install. For Windows, distribute the native executable directly or use the [PowerShell launcher](distribution.md#end-user-commands). The temporary scripts need no copy of the builder. An attacker who replaces the first script can replace its expected hash too. Authenticate your distribution channel, and provide an independent digest or authenticated executable to users with stronger trust requirements.

### Read a descriptor

The first line sets the product name, release version and ANSI color index, with an optional skin and palette. Each distribution row describes one file. This is the Linux arm64 row from the working Elide example.

```text
Elide 1.7.0-rc.1 39 aurora #A58AFF #28BBFF #4EEBCD
linux arm64 base default zip 627381691 6914f1433bad00fea5b4b36c78f63d831bbe3a740f891ccea320fc99acfda696 https://github.com/elide-dev/elide/releases/download/v1.7.0-rc.1/elide.linux-arm64.zip
```

| Field, in order | What to put there |
| --- | --- |
| OS | `linux`, `macos` or `windows` |
| Architecture | `amd64` or `arm64` |
| CPU | `base` for compatibility or `avx2` for an optimized amd64 build |
| Variant | `default` needs no flag. A row named `musl` becomes `--musl` |
| Host requirement (optional) | `glibc>=2.17` or `musl` on Linux, `macos>=12.3` on macOS, `windows>=10.0.19045` on Windows |
| Format | [Compressed tar](tar.md) accepts `tgz` (gzip), `txz` (XZ) or `tzst` (Zstandard). [ZIP](zip.md) accepts `zip` for Deflate or stored entries and `store` for stored entries only. Signed [native installers](#native-installers) accept `msi`, `exe`, `pkg` or `dmg` |
| Bytes | Exact file length in decimal |
| Digest | 64 lowercase hexadecimal digits for SHA-256, or an explicit `sha256:HEX` or `blake3:HEX` |
| URL | Direct HTTPS URL without credentials or spaces |

Fields are whitespace-delimited. Use letters, digits, dots, underscores and hyphens in the name, version and variant. Variant names cannot collide with installer options. Each combination of component, OS, architecture, CPU, variant, host requirement and format must be unique. The `with-` flag prefix is reserved for components.

Rhun 0.10 accepts up to 128 distribution rows. The descriptor can contain 130,983 bytes outside the embedded proof lines and 262,055 bytes in total. Each platform, component and format combination takes one row. One install can select a base and up to 64 components.

When a build signature or publication subject fails, Rhun reports the distribution row starting at 1. Count only distribution rows. Mirrors, contents and proof lines do not increment the row number.

An optional `contents` line directly after a ZIP records the number of central directory entries, total expanded bytes and comma-separated top-level names. For the Linux arm64 row above, the line is `contents 1882 1713889874 LICENSE.txt,README.txt,bin,conf,doc,include,lib,release`. Rhun compares all three fields with the verified ZIP before extracting it.

### Choose an archive digest

Use **SHA-256** for compatibility with existing distributions, native packages and GitHub attestations. The installer uses SHA-NI on supported x86-64 CPUs or SHA2 instructions on ARM64, with a portable fallback. Both bare hex and `sha256:HEX` select SHA-256.

For portable archives where you control the checksum, **BLAKE3-256** can use SIMD across independent chunks. Prefix the 64 lowercase hex digits from `b3sum` with `blake3:`. The [BLAKE3 implementation](https://github.com/BLAKE3-team/BLAKE3) selects AVX-512, AVX2, SSE4.1, SSE2, NEON or portable code at runtime.

Rhun hashes the bytes it stages for extraction. The signed row selects one algorithm, even on a cache hit. Use `--trace` to see each backend. The JSON plan reports `sha256` or `blake3` for the base and each component. Installer signatures, stage checksums and native publisher checks retain their existing algorithms.

### Pin the base and components

For a signed installer, pass the approved base digest and one digest per requested component. The values can come from an independently checked plan.

```sh
sh ./installer.exe --with-python \
  --install-digest="sha256:$BASE_SHA256" \
  --component-digest="python:sha256:$PYTHON_SHA256" \
  --no-path --no-telemetry --prefix "$HOME/tools/product"
```

Use `NAME:sha256:HEX` or `NAME:blake3:HEX` for each component. Repeat `--component-digest` for multiple names. A pinned install with components requires a signed installer and a complete set of pins. If you previously used only `--install-digest` with `--with-NAME`, add the component pins. Base-only and unpinned installs keep their existing behavior.

A pin can only narrow the signed choices. The base and components can use different formats. Changing bandwidth, workers, mirrors or CPUs must still yield the approved digests. Rhun rejects missing, duplicate, extra and incompatible pins before probing a server or reading the cache. It checks the actual bytes even for local files and cache hits.

### Stable destinations and components

Place these independent directives before the first distribution row to enable Elide's defaults.

```text
destination xdg elide ELIDE_HOME
manifest .elide-manifest
launcher elide
```

The destination order is `--prefix` or `--install-dir`, then the optional absolute `ELIDE_HOME`, then `$XDG_DATA_HOME/elide`, falling back to `$HOME/.local/share/elide`. Substitute your own directory name and optional uppercase variable ending in `_HOME`. Omit the directive to keep the versioned default. The [manifest](upgrade.md) enables upgrades and [launcher](#user-path-and-windows-registration) sets the Unix PATH default.

Place an optional host requirement between the variant and archive format. Use the same requirement for every format, CPU level and component of a platform and variant. Omit it to keep the existing unrestricted behavior.

On Linux, use `glibc>=2.17` to require glibc 2.17 or newer. Rhun reads a system libc without running host tools. You can also publish a static `musl` row for the same variant. Rhun selects it automatically when glibc is too old or cannot be detected. Use `--libc=musl` or `--libc=glibc` to restrict selection. An explicit choice still enforces the minimum.

On macOS, use `macos>=12.3` to require macOS 12.3 or newer. Rhun reads the product version from `SystemVersion.plist` and compares the major and minor numbers. The same check applies to archives, PKGs and DMGs. The Universal 2 installer itself requires macOS 12 or later.

On Windows, use `windows>=10.0.19045` to require a minimum OS build. Rhun compares major, minor and build numbers in order. Windows 10 and 11 both use version 10.0, so include the build number. The same minimum applies to Windows clients and Windows Server. Rhun identifies Server editions in diagnostics. It checks the running OS directly before extracting an archive or launching an MSI or EXE.

If no compatible build is available, Rhun exits before download or installation and reports the required and detected versions. Use `--trace` for detection details. A JSON plan reports the Linux requirement in `libc` and any declared OS minimum in `macos_minimum` or `windows_minimum` as a version string.

Prefix an additional archive row with `component NAME ` to expose `--with-NAME`. Components match the base platform, variant and host requirement. Each has an independent length, digest, optional inventory and, when present, build proof. A component may replace regular files such as the base executable. The installer applies each prerequisite once before its dependents in private staging. A missing or incompatible component fails the request. The static Elide build has no Python component.

Before the first distribution, add one `requires NAME DEPENDENCY ...` line per component with prerequisites. For example, `requires jvm jdk` and `requires tools jvm` make `--with-tools` install jdk before jvm. Without its own row, tools acts as a group. Rhun accepts 64 rules of up to 511 bytes each after the directive. The builder rejects cycles, unknown dependencies and missing platform rows.

Managed upgrades reselect components saved by Rhun 0.10. Use `--only-base` to remove them. In `--plan --json`, each component reports `requested` for an explicit flag and `keeping` for an existing selection. Pin every archive in the resulting list, including prerequisites. With `--archive`, supply `--with-NAME=FILE` for every selected archive.

```sh
sh build/elide-install.exe --plan --with-python --installer-format=txz
sh build/elide-install.exe --archive ./elide.macos-arm64.zip --with-python=./elide.python.macos-arm64.zip --no-path
```

Use either all local files or all downloads. For local archives, a matching filename suffix selects the format unless explicitly overridden. Rhun recognizes case-insensitive aliases such as `.txz`, `.tar.xz`, `.tgz`, `.tar.gz`, `.tzst`, `.tar.zst` and `.tar.zstd` in filenames, descriptors and `--installer-format`. Online, Rhun estimates total download and extraction time for compatible formats. Among formats within 15% of the fastest estimate, Rhun prefers Zstandard, gzip, ZIP and then XZ. With eight or more workers, XZ moves ahead of gzip. On slower links XZ can still win outright. When expanded sizes are missing, the estimate uses the largest known size among compatible archives. Stored and compressed ZIPs share the same priority. `--install-digest` additionally pins the base archive to an algorithm and digest already in the descriptor. Bare hex pins SHA-256. It cannot disable signature or digest checks. To offer other versions, channels or classic builds, serve the launcher for the requested release from a versioned URL. Each signed executable covers one release.

## Mac packaging

To distribute the installer itself through Finder, [sign your release](#sign-a-release) and build a [native Mac installer](macos.md). Choose a command-line executable, an app or a disk image. For a local test on macOS, use the following command.

```sh
sh build/rhun.exe --macos release.gpg install.exe "Install Elide.app" \
  --id dev.elide.installer --ad-hoc
```

[Preview the review window](elide-macos.png). Use Developer ID and [notarize before distributing](macos.md#sign-and-notarize). The Mac app can install a ZIP directly or open a verified second installer.

## Native installers

Use a native distribution when your product already has a graphical setup program. A release can offer a ZIP by default and a separate `--desktop` variant. The native installer owns the destination, prompts and system changes. Rhun verifies one payload and hands control to it. There is no configurable command line or post-install hook.

### Describe the installer

Give each native row a `publisher` line immediately below it. These example lengths, digests, certificate pins and Team IDs are placeholders. Replace them with values from your authenticated release artifacts. Keep the files below 4 GiB.

```text
Example 2.0 39 aurora
windows amd64 base desktop msi 1048576 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa https://downloads.example.org/2/Example.msi
publisher sha256 bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
macos arm64 base desktop dmg 2097152 cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc https://downloads.example.org/2/Example.dmg
publisher team AB12CD34EF Example Setup.app
macos amd64 base desktop pkg 3145728 dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd https://downloads.example.org/2/Example.pkg
publisher team AB12CD34EF
windows amd64 base wizard exe 4194304 eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee https://downloads.example.org/2/Setup.exe
publisher sha256 bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
```

Select one native format per OS, architecture and variant. Use different variants for alternative formats on the same host. A native row cannot have a ZIP `contents` line. [Sign the release](#sign-a-release) with `--prepare`, GnuPG and `--seal`. Even one native row makes signing mandatory for the entire installer. The signature covers the URL, byte count, digest, publisher, image member and the stage containing the platform helpers.

**Windows** requires a valid [Authenticode signature](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.security/get-authenticodesignature?view=powershell-5.1) and a SHA-256 pin of the signing certificate's DER bytes. In Windows PowerShell, print the byte count, file digest and certificate pin in order. Compare the pin with your release signing records before using it.

```powershell
$file = Get-Item -LiteralPath .\Example.msi
$sig = Get-AuthenticodeSignature -LiteralPath $file.FullName
if ($sig.Status -ne 'Valid') { throw 'Invalid signature' }
$file.Length
(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
$sha = [Security.Cryptography.SHA256]::Create()
try {
  [BitConverter]::ToString($sha.ComputeHash($sig.SignerCertificate.RawData)).Replace('-', '').ToLowerInvariant()
} finally { $sha.Dispose() }
```

The [Windows helper](../scripts/native/windows.ps1) runs in system Windows PowerShell with profiles disabled. It locks the local copy against writes and deletion through verification and process exit. MSI uses Windows Installer with `/i` and `/norestart`. EXE starts without arguments. An EXE gets a UAC request only if Windows reports that elevation is required. Windows Installer manages its own authorization.

**macOS** requires a ten-character Apple Team ID and [notarized Developer ID software](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution). Use `pkgutil --check-signature Example.pkg` to inspect the first Developer ID Installer certificate. For an image, check `codesign -dv --verbose=4 Example.dmg` and the code signature of the enclosed installer against your Apple developer account.

The [macOS helper](../scripts/native/macos.sh) uses system tools available on macOS 12 and later. It checks Gatekeeper policy, the Developer ID signature and the team. For a DMG, it verifies the image before mounting it read-only, then independently checks the named app or package against the same team. Use a single-volume image with one installer at its root. The member name starts with a letter or digit and accepts ASCII letters, digits, spaces, periods, underscores and hyphens. It must end in `.app` or `.pkg`. Paths and symbolic links are rejected. An app should be a setup wizard that can run from a read-only image. Rhun does not copy drag-and-drop apps into Applications.

### Review and launch

```sh
sh ./setup.exe --desktop --plan --json
sh ./setup.exe --desktop --verify-only
sh ./setup.exe --desktop --allow-native
```

On Windows, use `.\setup.exe` directly with the same flags. Only the last command can launch the GUI.

- **Plan offline.** The `native` object describes the expected publisher, action, optional image member and possible elevation. The destination, inventory and integration fields are null. No file is fetched, mounted or opened for installation.
- **Check before opening.** `--verify-only` downloads and checks the payload, including any image member. Use `--archive FILE` to supply the exact bytes locally. The OS may still contact its trust services. An unavailable trust check fails closed. `--require-attestation` separately requires signed upstream provenance.
- **Approve explicitly.** Without `--allow-native` a native installation stops before downloading. Reserve this flag for a desktop session. Adding `--interactive` requests a final confirmation if the release and terminal support it. ZIP-specific options such as `--prefix`, `--list-files`, `--add-path` and `--register` are rejected. Use a ZIP variant for unattended installation.

Rhun waits for the launched process. On Windows it prints the native exit code, treats [MSI reboot statuses](https://learn.microsoft.com/en-us/windows/win32/msi/error-codes) 1641 and 3010 as success with a restart notice, and reports recognized cancellations with exit 130. Other failures exit 1. The generated PowerShell launcher returns these conventional codes. When calling the executable directly on Windows, [Cosmopolitan 5 encodes the exit value](https://github.com/jart/cosmopolitan/blob/5.1.0/libc/intrin/exit.c) as a POSIX wait status. Success is 0, failure is 256 and cancellation is 33280. On macOS, exit 0 confirms the GUI handoff. Closing Installer can also mean the user cancelled. Only the native installer knows the final result. Optional [reports](reporting.md) describe the handoff separately from a ZIP install.

Once the GUI opens, cancel in that window. Rhun waits before removing staged files and ejecting an image. If the image stays busy, close anything using it and eject the reported mount manually. A forced kill or power loss can leave staging files. Validate the actual GUI, privilege prompts, receipts and installed files for your product in clean Windows and macOS virtual machines before publishing.

## Inspect an install

```sh
sh build/elide-install.exe --help
sh build/elide-install.exe --list
sh build/elide-install.exe --plan --add-path --shell zsh
sh build/elide-install.exe --plan --json
```

**No download is needed for these commands.** The plan includes the selected build, digest, transfer policy, signature status, source commit, destination and any requested launcher, profile or registry changes. It shows the inventory when the publisher supplied one. A JSON plan goes to stdout and diagnostics go to stderr. Check `add_path` and `integration` for the effective PATH settings.

On Linux, `--plan` and `--dry-run` apply Landlock and a seccomp filter through Cosmo pledge where available. Check the `sandbox` field for the active protection, or use `--plan --require-sandbox` to fail unless both are enforced. The [sandbox guide](sandbox.md) covers fallback behavior and limitations. Inspection and preview commands never send reports.

For a file-by-file review, use a cached ZIP or omit `--archive` to fetch the selected distribution. Both commands use temporary storage and leave the install destination untouched.

```sh
zip=build/assets/1.7.0-rc.1/elide.macos-arm64.zip
sh build/elide-install.exe --verify-only --archive "$zip"
sh build/elide-install.exe --list-files --archive "$zip" > inventory.tsv
```

`--verify-only` checks the archive length, digest and inventory. `--list-files` does the same checks, then emits one tab-separated row per entry with type, expanded bytes and relative path. ZIP inspection skips decompression. Installation additionally checks the extracted data and CRCs. Tar inspection decodes the stream to read its inventory. With components, the listing shows each archive’s entries in order, including any replacements.

## Guided installation

Enable prompts **when building the installer** by placing `interactive on` and the desired questions between the product header and the first distribution. Rebuild and sign the descriptor to change them. The checked-in Elide example uses these settings.

```text
interactive on
question method How would you like to install Elide?
question path Add Elide to your user PATH?
question cleanup Archive a previous Elide installation?
question confirm Install Elide with these settings?
```

![Signed Elide installer showing the proposed PATH edit, ZIP inventory and final confirmation](guided.png)

*Captured on macOS with a disposable signing key and temporary home shown as `~`. Declining at the final prompt left the destination and shell profile untouched.*

The user starts it with `sh ./elide-install.exe --interactive`. Omitting the flag skips installation questions. A separately configured failure report can still ask for consent in a supported terminal. Omitting `interactive on` disables the feature even if the questions are present. A guided build must include a final `confirm` question. Each question has a fixed purpose and a printable ASCII label of at most 127 characters. Descriptors cannot supply executable commands.

Guided setup requires a shared, foreground terminal with line input, color support and at least 40 columns by 8 rows. Redirects, recognized agents and CI, plain mode and unsupported terminals make an explicit interactive request fail before any payload transfer or changes. The installer shows its plan and requires a final **yes**. Press Enter at confirmation, type `q` or send EOF to leave without installing.

| Question | Behavior |
| --- | --- |
| `method` | Offer the selected archive. For Elide's default destination, detected mise or apt-get can also show instructions and exit. Rhun never launches those programs. Their version and trust policy may differ. A local archive, optional components or `--require-attestation` suppress these alternatives. |
| `path` | Offer user PATH integration using the descriptor's default. An explicit `--add-path` or `--no-path` skips this question. |
| `cleanup` | Report Elide launchers on PATH. At the default destination, offer to move one earlier guided installation with a matching `.install-receipt` receipt to a private `$HOME/.Elide-backup-*` directory. The move happens only after the new installation and requested integration succeed. Keep all by default. |
| `confirm` | Review the chosen settings and approve the installation. This question is required. |
| `report` | Ask separately before sending a failure or crash report to a configured endpoint. The default answer is no. |

Only a guided install with cleanup enabled at the default location writes the receipt. Rhun leaves unmanaged directories, package-manager installs and shell entries for earlier versions alone. To restore an archived install, move the original directory from its printed backup path back to its old location.

Elide installers with a `launcher` directive also report other launchers on PATH, common system package locations, legacy `~/.elide/bin` and classic `~/elide/elide` or `/opt/elide/elide` layouts. These checks run at install time and never execute, migrate or remove the discovered programs.

## Style the installer

Run a four-second simulation in your own terminal. It exercises the renderer without downloading, reading or installing a payload. Use `--plan` for the actual distribution choice.

```sh
sh build/elide-install.exe --preview --skin aurora
sh build/elide-install.exe --preview --skin ember
sh build/elide-install.exe --preview --skin tide
sh build/elide-install.exe --preview --plain
```

**Aurora** draws drifting ribbons of light. **Ember** builds a fire from shaded cells and sparks. **Tide** draws a wave in eighth-cell steps. The [offline gallery](skins.html) replays recorded terminal output from all three at four levels of detail.

To ship your own colors, add a skin and three RGB stops to the first line of the descriptor before signing. These colors control the artwork, the progress bar and the native Tern theme. Keep the header on one line.

```text
MyTool 2.0.0 39 tide #557DFF #26D7DF #B4F57F
```

The original three-field header still works. Without a palette the ANSI index supplies the middle stop. Without a skin the artwork defaults to Aurora. Users can override both with a built-in preset via `--skin` or `RHUN_SKIN`. The command line wins. The descriptor cannot inject terminal commands or run custom code.

### Rebuild the animations

On macOS or Linux with Zig 0.16 and Python 3.11+, run from the repository root.

```sh
mise run animations
```

This refreshes the README, the skin comparison and the Pulse example below.
Commit the updated files in [`docs/terminal/`](terminal/). CI runs
`python3 scripts/animations.py --check` to catch stale previews.

The [capture program](../scripts/terminal.c) passes the [Elide descriptor](../examples/elide.rhun)
and a fixed clock to the [terminal renderer](../src/skin.zig) at 16 frames per second.
It simulates a signed install, including verification status and transfer rates.
It downloads no packages and uses no signing keys. The [SVG generator](../scripts/animations.py)
converts the terminal output into script-free animations and stills for reduced motion.

### Custom terminal renderers

Compile a trusted Zig module into your builder and its installer stages. For example,

```sh
make TUI=examples/pulse.zig
sh build/elide-install.exe --preview
```

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="terminal/pulse-still.svg">
  <img src="terminal/pulse.svg" alt="Pulse moves three diamonds across the header and puts the current step above the progress bar">
</picture>

The [example](../examples/pulse.zig) defines two independent callbacks. Remove either to keep the corresponding default. Build again with plain `make` to restore both defaults. Rebuild the macOS template on a Mac with the same option if you also distribute a native Mac app.

* `pub fn animation(canvas: anytype, frame: anytype, y: usize, width: usize) void` draws one row on the right of the header. Emit exactly `width` cells for each `y` from 0 through 2.
* `pub fn layout(canvas: anytype, frame: anytype) void` draws the entire wide terminal frame. Call `canvas.header(frame)` to reuse the title, trust status and animation. The default header says **Attestation verified** only when a signed stage authenticates the upstream proof. A signed release without a proof shows **OpenPGP verified**.

Read [Frame](../src/abi.zig) for elapsed seconds, phase, counters, terminal capabilities and palette. Use [Canvas](../src/skin.zig) methods `text` for printable ASCII, `glyph` for a one-cell Unicode symbol and ASCII fallback, `spaces`, `ink`, `reset` and `row`. The helpers `phase`, `progress` and `details` accept the frame. Stay within `canvas.width` columns and the terminal height, and keep drawing quick. Rhun handles cursor movement and flushing. Compact, plain and native Tern output keep their built-in behavior. Renderers run as part of the installer, so review the source before building and signing.

### How Rhun adapts

Rhun detects colors and glyphs independently. A terminal can keep smooth gradients even if it needs ASCII. The full panel collapses to a single line below 54 columns or nine rows. Below 24 columns Rhun uses plain text.

| Preference | Setting |
| --- | --- |
| Use a built-in preset | `RHUN_SKIN=aurora`, `ember` or `tide` |
| Choose color depth | `RHUN_COLOR=auto`, `truecolor`, `256`, `16` or `never` |
| Choose glyphs | `RHUN_GLYPHS=auto`, `emoji`, `unicode` or `ascii` |
| Keep Unicode but suppress emoji | Set `NO_EMOJI=1`. Font coverage is inferred from the terminal and locale |
| Use plain logs | `--plain`, `NO_COLOR=1`, `RHUN_MOTION=off` or `RHUN_AGENT=1` |

Plain output takes priority over styling. Redirecting stdout or stderr, running under a recognized [agent or CI environment](../src/terminal.zig), or using a dumb terminal suppresses animation, emoji, ANSI escapes and terminal queries. A plain preview finishes immediately. Set `RHUN_AGENT=1` in an automated runner that allocates a PTY without identifying itself.

### Tern surfaces

![Elide preview rendered by Tern with a native spinner and gradient progress bar](tern.png)

When Tern identifies itself, Rhun attempts a short [Tern Surface Protocol v1 handshake](https://docs.stencil.so/tern/protocol/handshake.html) on a shared interactive terminal. A compatible host draws the progress bar, spinner and [grouped help page](tern-help.png) natively. Help uses the same theme in 24-bit, 256-color and 16-color terminals, then falls back to plain text. Guided questions use ordinary terminal line input. If the handshake fails, the ordinary terminal renderer takes over. Rhun skips the probe inside known multiplexers. Set `TERN_TSP=0` to opt out or `TERN_TSP=1` to request a probe when a compatible host does not identify itself. Plain mode always skips it.

## Sign a release

A signed installer embeds **`elide.run`** and **`elide.run.sig`** as ordinary ZIP members. These filenames are fixed even for a different product. The first line of `elide.run` binds the descriptor to the SHA-256 of the executable stage, including both architecture slices and the pinned public key. The remaining lines are your release descriptor.

Use a trusted builder, unused output paths and the full fingerprint of a signing-capable GPG primary key. Replace `release.rhun` with your reviewed input. The private key stays with GnuPG.

```sh
export RHUN_SIGNING_FINGERPRINT="YOUR_40_HEX_DIGIT_PRIMARY_FINGERPRINT"
gpg --export "$RHUN_SIGNING_FINGERPRINT" > release.gpg
sh build/rhun.exe --prepare release.gpg release.rhun elide.run
gpg --no-options --local-user "${RHUN_SIGNING_FINGERPRINT}!" \
  --digest-algo SHA256 --detach-sign elide.run
sh build/rhun.exe --seal release.gpg elide.run elide.run.sig install.exe
sh build/rhun.exe --verify release.gpg install.exe
```

The builder trusts its own exact installer stage by default. See [trusted installer stages](stages.md) to verify older installers, inspect capabilities or enforce the current CI policy without launching an older stage.

You can move the signing step to an offline machine. Return the exact descriptor and detached signature to the same builder. Use `unzip -p install.exe elide.run` to inspect what you are shipping.

> **Verify the installer before first use.** A self-check starts after executable code is already running. Someone who replaces the entire installer can replace its verifier and key. Use `--verify` with an independently trusted matching builder and public key, or authenticate the final executable through your distribution channel.

The signed stage checks the signature and stage digest before processing even `--plan`. It rejects modified ZIP directories, appended data and repacking. The supported [OpenPGP profile](https://www.rfc-editor.org/rfc/rfc9580.html#section-5.2) uses GnuPG v4 RSA primary keys of 2048, 3072 or 4096 bits with exponent 65537 and binary detached SHA-256 signatures. Signing subkeys and Ed25519 are unsupported. Enforce key revocation, expiry and rollback policy in your release process.

### Verify upstream provenance

The [Elide release generator](../scripts/elide.py) verifies the Sigstore build bundle for every archive and the GitHub SLSA publication statement. It checks the workflow identities, source repository and commit, signed timestamps, and signed artifact names and digests. The generator emits a final `@github-v1` line with the publication payload, original ECDSA signatures and public keys. The release signer authenticates these pins when signing `elide.run`.

For a tag publication, insert the full ref after the commit in `@github-v1 OWNER/REPO COMMIT refs/tags/v1.2.3 KEY SIGNATURE PAYLOAD ...`. Omitting the ref selects `refs/heads/main`. The workflow, dependency and builder refs must agree. The plan reports `ref` alongside `commit`. For recovery runs the commit identifies the publication statement. Archive signatures bind the archive digests and can come from an earlier build.

At launch, Rhun verifies the original signatures offline and matches every archive to the signed publication statement. This verifier supports the compact GitHub-hosted SLSA v1 profile used by Elide. Certificate identities, trust roots, timestamps and transparency evidence are checked during release generation. The installer relies on the release signer for those checks.

Use `--require-attestation` to require **both** a signed installer and valid upstream proof. The JSON plan distinguishes a valid embedded proof (`attested`) from a proof with signed key pins (`trusted_attestation`). Unsigned development builds fail this policy. A malformed proof fails even without the flag. Generic descriptors may omit upstream proof.

### Verify an immutable GitHub release

A [GitHub immutable release](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases) binds a repository and tag to named assets. Rhun can verify that statement independently of upstream build provenance. Use SHA-256 for every asset covered by the proof.

Fetch the GitHub.com Sigstore v0.3 bundle once on a connected machine. For example, with [GitHub CLI](https://cli.github.com/manual/gh_release_verify) and the example installer:

```sh
gh release verify v1.7.0-rc.1 --repo elide-dev/elide \
  --format json --jq '.attestation.bundle' > release.json
sh build/elide-install.exe --release-bundle release.json \
  --require-release-attestation --plan --json
```

Repeat both flags on install. Bundle verification needs no token or network call. Supply local archive files to keep the whole install offline. By default, a local bundle must match the canonical `https://github.com/OWNER/REPO/releases/download/TAG/NAME` URL in each selected row or its `github` alternate. The tag must match exactly and correspond to the product version, allowing a leading `v` and a build metadata suffix such as `+20261213`. An explicit release pin must include the entire tag.

To embed the proof, add a line after the last distribution and before any `@github-v1` line. Replace the final placeholder with the compact single-line JSON bundle, or `zlib:` followed by standard base64 of its zlib-compressed bytes.

```text
@github-release-v1 OWNER/REPO TAG BUNDLE
```

Embedded evidence covers every distribution. The declared repository and tag also allow CDN mirrors that keep the asset filename. Keep the raw bundle within 512 KiB. Use a sidecar if embedding it would exceed the 262,055-byte combined limit. A sidecar cannot override embedded evidence.

Rhun checks the GitHub signing chain, identity, timestamp, signed payload and release predicate, then binds each selected filename and SHA-256. Duplicate or missing subjects, wrong tags and invalid proofs stop the operation. Archive length and digest must still pass before publication.

The plan reports `verified_release` with repository, tag, commit, issuer, identity and predicate type, and `release_subject` with name and SHA-256 on each selection. These fields are null when no proof is supplied. `--require-release-attestation` rejects that case. Combine it with `--require-attestation` to also require an OpenPGP-signed installer and upstream build provenance. Authenticate the installer separately in all cases.

Rhun embeds [GitHub trust material](../src/github_roots.zig) for the [GitHub CLI release policy](https://github.com/cli/cli/blob/trunk/pkg/cmd/release/shared/attestation.go). Maintainers can refresh it from the [authenticated trusted root](https://cli.github.com/manual/gh_attestation_trusted-root) with [the generator](../scripts/github_roots.py). Review rotations before the last signing window expires in November 2027. Unknown signing windows fail closed.

### Pin a release and install in one CI invocation

Use a trusted builder and an independently authenticated publisher key. For example, to install Elide 1.6.4 from its CDN-only descriptor, save the raw release bundle and pass the signed installer on stdin. The wrapper supplies the expected identity and permitted archive origins from its own configuration.

```sh
gh release verify v1.6.4 --repo elide-dev/elide \
  --format json --jq '.attestation.bundle' > release.json
sh ./rhun.exe --run-stdin publisher.gpg --trusted-stages 0.8,0.9,current --current-policy -- \
  --strict-ci --allow-origin=https://dl.elide.dev \
  --expect-release=elide-dev/elide@v1.6.4 --require-release-attestation \
  --release-bundle release.json --with-python --events=jsonl-v2 \
  --prefix "$RUNNER_TEMP/elide" < installer.exe
```

The legacy installer predates these flags. `--trusted-stages` explicitly admits its stage and `--current-policy` applies the trusted builder's installer policy to the verified descriptor. For an installer built with this exact builder, omit both builder flags. Omit `--release-bundle` when the descriptor embeds the proof. No separate `--plan` is necessary.

* `--expect-release` requires a signed installer and implies `--require-release-attestation`. The repository and tag are case-sensitive. A tag of `v1.6.4` may describe product version `1.6.4`, but a pin of `@1.6.4` cannot match that tag. The pin lets a sidecar authenticate a CDN-only descriptor. Each selected filename and SHA-256 must match a distinct GitHub subject, including every requested overlay. Conflicting GitHub release URLs are rejected.
* Repeat `--allow-origin` for each allowed HTTPS origin, up to 64. Supply a hostname and optional decimal port, with no wildcard, credentials, path, query or fragment. Host matching ignores case and the default port is 443. Rhun checks the URL selected for the base and each component, including any `--github` preference, before transferring bytes. It checks each redirect before contacting its destination. A blocked hop ends the download. Without this option there is no host allowlist.
* `--strict-ci` forces a portable, noninteractive install with direct connections. It disables reporting even when the descriptor or environment enables it, and skips PATH edits, launcher links and registry integration. It rejects conflicting options including `--interactive`, `--allow-native`, `--add-path`, `--shell`, `--register`, `--telemetry`, `--proxy` and `--preserve-installer`. Supply an explicit destination under a trusted parent.

Any of these three options disables bandwidth probes and ignores ambient proxy settings and `GITHUB_TOKEN`. Fetch the raw proof separately if authentication is needed. The archive policy applies to Rhun downloads. Authenticate the builder and configure the wrapper's own downloads independently.

## Give users an install command

After authenticating the download, users can preview the selected archive without fetching it. Choose a new destination under an existing, trusted parent. These commands assume the installer was distributed as `elide-install.exe`.

**macOS and Linux** can use the APE shell bootstrap.

```sh
chmod +x ./elide-install.exe
sh ./elide-install.exe --plan
sh ./elide-install.exe --prefix "$HOME/elide-1.7.0-rc.1"
"$HOME/elide-1.7.0-rc.1/bin/elide" --version
```

**On Windows**, run the same executable directly from PowerShell. CI runs the builder and installer on Windows x64. The generated PowerShell bootstrap and registry edits have separate mock coverage. Validate your own integration settings on a native host before release.

```powershell
.\elide-install.exe --plan
.\elide-install.exe --prefix "$HOME\elide-1.7.0-rc.1"
& "$HOME\elide-1.7.0-rc.1\bin\elide.exe" --version
```

Elide uses [manifest-based upgrades](upgrade.md). An installer without a manifest requires a new destination.

### User PATH and Windows registration

Pass the same integration options to `--plan` first to review exactly which profile or registry key will change.

```sh
sh ./elide-install.exe --plan --add-path --shell zsh
sh ./elide-install.exe --add-path --shell zsh
```

On Unix, publishers can enable PATH integration by default. Put a single command name after `launcher` between the product header and the first distribution.

```text
launcher elide
```

This requires an executable file at `bin/elide` in the verified archive. Rhun links `~/.local/bin/elide` to that file and creates missing user directories. If `~/.local/bin` already appears on PATH, the launcher is available immediately and Rhun leaves the profile alone. Otherwise Rhun appends a quoted, repeat-safe PATH entry for `~/.local/bin`. It reuses an identical symlink on upgrades and refuses to replace any other launcher. Use `--no-path` to skip both the link and the profile edit.

Without a `launcher` directive, PATH integration is off by default and `--add-path` appends the installed `bin` directory directly. The shell defaults to `$SHELL`, falling back to sh when unset. Rhun checks file ownership and refuses unsafe profiles. Start a new shell to pick up a profile change.

| Shell | Profile |
| --- | --- |
| bash | `~/.bashrc` |
| zsh | `${ZDOTDIR:-$HOME}/.zshrc` |
| fish | `${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish` |
| sh | `~/.profile` |

```powershell
.\elide-install.exe --plan --add-path --register
.\elide-install.exe --add-path --register
```

On Windows, `--add-path` updates the current user's `HKCU\Environment\Path`. Separately, `--register` creates a per-user [App Paths](https://learn.microsoft.com/en-us/windows/win32/shell/app-registration) entry for `bin\elide.exe` using the lowercase product name. Existing conflicting registrations are refused. Sign out and back in to refresh the Windows environment.

Existing PATH entries stay first, so check which executable your shell resolves after installation. Integration runs after the verified tree is in place. If it fails, Rhun returns an error and leaves the installed files and any completed integration steps in place.

### HTTPS and proxies

Rhun uses TLS 1.3 with certificate-chain and hostname verification against the embedded CA bundle. The same checks apply to the speed sample, byte ranges, single-request retries, redirect targets and HTTPS proxies. Redirects must stay on HTTPS. There is no certificate bypass. A network that requires TLS 1.2 or a private CA outside the embedded bundle needs a verified local ZIP or a separately reviewed build with the appropriate trust roots.

| Routing | Behavior |
| --- | --- |
| Default | libcurl consults `https_proxy`, `all_proxy` and `no_proxy` or their uppercase equivalents for each destination. |
| `--proxy https://proxy.example:8443` | Force the given HTTPS proxy even if the destination matches `NO_PROXY`. An HTTP CONNECT proxy is also supported. |
| `--no-proxy` | Connect directly and ignore proxy environment variables. |

Proxy credentials are rejected on the command line. For authenticated proxies, use an HTTPS proxy through the environment. Plans report routing policy without printing proxy URLs or credentials. A plain HTTP proxy can see the CONNECT destination. Use an HTTPS proxy to protect the connection to the proxy itself.

### Optional installation reports

The [reporting guide](reporting.md) documents both consent modes, the exact data fields and the network privacy limits. The Elide example leaves reporting disabled. To enable it for another product, add a directive before the first distribution and rebuild the installer.

```text
telemetry opt-in https://us.i.posthog.com/i/v1/logs phc_YOUR_PUBLIC_PROJECT_TOKEN
```

Use only a public project token or omit it for a compatible collector. For a human failure prompt, also define `interactive on`, `question confirm` and `question report`. The `opt-out` policy enables success reports and unattended failure reports by default. Local `--archive` installs stay offline unless a user explicitly enables reporting. Every build honors `--no-telemetry`, `INSTALLER_TELEMETRY=0` and `DO_NOT_TRACK=1`. The installer keeps no device ID, reporting history or persistent preference file. A receiving service can still see the connection's IP address.

## Test Elide in Docker

The [Elide 1.7.0-rc.1](https://github.com/elide-dev/elide/releases/tag/v1.7.0-rc.1) example has 23 archives including optional Python components. It covers macOS arm64, Windows amd64, Linux arm64 and Linux amd64, plus a Linux amd64 `--musl` variant. The development CLI installed by mise is separately pinned to 1.6.4.

For the full run, install Python 3.11+ with TLS 1.3, GnuPG, OpenSSL, Cosign with signed timestamp support, GitHub CLI with source and signer digest support, and Docker. Authenticate `gh` with read access to `elide-dev/runtime`. Allow about 11 GB for cached archives, additional scratch space and 4 GiB of container memory.

```sh
mise run container
```

The host verifies the release and generates a disposable signing identity. The container requires attestation and checks the offline JSON plan against the ZIP. The container has no network, a read-only root filesystem and a writable temporary filesystem. It installs the matching Linux ZIP twice, checks that upgrades prune obsolete files and preserve user settings, compares the tree and manifest with the archive, then runs the launcher from PATH.

To try the guided flow from the same test build, open a human terminal and run the following command. Decline at the last prompt for a preview. The disposable key is for testing only.

```sh
sh build/demo-signed/elide-install.exe --interactive --require-attestation
```

To try the installed product without adding it to your host, run the [standalone Docker helper](docker.md). This example uses the cached arm64 ZIP. Omit `-- elide --version` in a terminal to get a disposable shell.

```sh
python3 scripts/try.py build/demo-signed/elide-install.exe \
  --archive build/assets/1.7.0-rc.1/elide.linux-arm64.zip \
  --require-attestation -- elide --version
```

**Recorded result on Linux arm64**

```text
Matched 1882 paths including 1630 regular files and 8 links
Installed Elide 1.7.0-rc.1+6468be8
```

| Command | Result |
| --- | --- |
| `mise run test` | Offline packaging, signature, PTY, integration and local TLS/proxy tests after the source build |
| `mise run integrations` | Exercise Cargo, GitHub Action modes, a Bazel consumer and the TUF release gate. See each integration guide for tool and cache requirements. |
| `mise run verify` | Verify all upstream archives and compare the generated descriptor with the checked-in example |
| `mise run candidate` | Run tests and verification, then build an **unsigned** candidate |
| `mise run container` | Build a test-only signed installer under `build/demo-signed/` and exercise it in Docker |
| `mise run sign` | Use `RHUN_SIGNING_FINGERPRINT` to produce the signed Elide installer under `build/signed/` |
| `sh tests/container.sh build/signed` | Exercise the existing signed release on the Docker host's Linux architecture |

### Update the Elide release

[The verifier](../scripts/elide.py) fetches archives and Sigstore bundles from `elide-dev/elide`. It pins the GitHub OIDC issuer, source commit and two workflow identities in `elide-dev/runtime`. Cosign checks `job.build-dist.yml`. [GitHub CLI](https://cli.github.com/manual/gh_attestation_verify) checks a SLSA v1 statement from `job.publish-release.yml` and the verifier matches the signed filename and digest. See [Sigstore verification](https://docs.sigstore.dev/cosign/verifying/verify/) and [GitHub artifact attestations](https://docs.github.com/en/actions/concepts/security/artifact-attestations) for the upstream trust models.

For a new version, independently review the runtime commit and update `VERSION` and `COMMIT` in the verifier. Generate the new descriptor into a temporary file, review the diff against [examples/elide.rhun](../examples/elide.rhun), then replace the example and rerun the container test. Publish only outputs from a successful run in a clean workspace. The generic builder trusts the supplied descriptor.

## Reference

| Option | Behavior |
| --- | --- |
| `--preview` · `--skin NAME` · `--plain` | Simulate progress, choose artwork or suppress styling |
| `--plan` · `--dry-run` | Review the selection, inventory, trust and destination offline. Add `--json` for automation |
| `--require-sandbox` | Require both Linux protections for `--plan` or `--dry-run` |
| `--telemetry` · `--no-telemetry` | Enable reporting to the configured endpoint or veto all reports and reporting questions |
| `--list` · `--version` | Show every target and variant or print product and release |
| `--verify-only` | Verify an archive or native installer and its publisher without installing |
| `--list-files` | Verify an archive and emit its file list |
| `--allow-native` | Authorize a [native graphical installer](#native-installers) after verification |
| `--gui` | Open the [native Mac review window](macos.md) from a Mach-O installer. Use this option alone |
| `--interactive` | Ask the questions enabled by the release in a supported human terminal |
| `--require-attestation` | Reject unsigned installers and missing upstream proof |
| `--release-bundle FILE` | Verify a local GitHub release attestation |
| `--require-release-attestation` | Require verified GitHub release subjects for the base and every selected component |
| `--expect-release OWNER/REPO@TAG` | Require a signed installer and an exact [GitHub release identity](#pin-a-release-and-install-in-one-ci-invocation) |
| `--allow-origin https://HOST[:PORT]` | Restrict archive requests and redirects. Repeat for additional hosts or ports |
| `--strict-ci` | Install a portable archive without prompts, PATH or registry integration, proxy routing or telemetry |
| `--add-path` · `--no-path` · `--shell NAME` | Enable or skip PATH integration. Select the Unix profile explicitly if needed |
| `--register` | Register the launcher in Windows App Paths for the current user |
| `--proxy URL` · `--no-proxy` | Override proxy routing or connect directly |
| `--prefix DIR` · `--install-dir=DIR` | Override the destination, normally `$HOME/.NAME-VERSION-VARIANT` unless the descriptor specifies a stable location |
| `-y` · `--yes` · `--noninteractive` | Skip questions. Conflicts with `--interactive` |
| `--libc=glibc\|musl` | Select a Linux libc while enforcing its declared minimum |
| `--only-base` | Drop previously selected components on a managed upgrade |
| `--with-NAME[=FILE]` | Add a component. Specify its local file when using `--archive` |
| `--installer-format FMT` | Require a published `txz`, `tgz`, `tzst`, `zip` or `store` for the base and selected components |
| `--github` | Prefer [GitHub release assets](distribution.md#github-release-assets) for rows that provide them |
| `--tool-cache` | Reuse and reverify archive bytes under `RUNNER_TOOL_CACHE` during an online portable install |
| `--events=jsonl`, `--events=jsonl-v2` | Stream [installation events](events.md) to stdout. Version 2 adds archive choices, transfer details and verification status |
| `--github-actions` · `--no-summary` | Emit [Actions workflow commands](actions.md). Add `--no-summary` to skip writing the job summary |
| `--install-digest HASH` | Pin the base download to a specific descriptor digest |
| `--component-digest PIN` | [Pin each selected component](#pin-the-base-and-components) by name, algorithm and digest |
| `--preserve-installer` | Keep verified downloads by original filename in the current directory. Refuse to overwrite files |
| `--debug` · `--trace` | Print selection details or include per-archive digests on stderr |
| `--no-color` · `--no-banner` | Use plain output or skip the startup banner |
| `--archive FILE` | Use a local copy of the selected file with the same length and digest checks |
| `--jobs N` | Share 1–16 workers across downloads, verification and unpacking. Defaults to at most eight. Use 1 for serial operation |
| `--mbps N` | Set the estimated download rate in megabits per second and skip the speed probe |
| `--help` · `--licenses` | List available variant flags or print embedded dependency notices |
| `NO_COLOR=1` | Disable the terminal progress bar. Redirected output also omits it |

**Selection.** Rhun matches OS, architecture, host version and CPU requirements first. An eligible AVX2 row wins over the baseline for the chosen variant. For multiple eligible formats, Rhun estimates transfer plus decode time using archive sizes, available CPU features and the ZIP worker budget. It samples up to 1 MiB once and shares the rate across components. Local files, guided installation, previews, `--plan`, `--tool-cache` and failed probes assume 100 Mbps unless overridden. This is a heuristic. To reproduce a choice, specify the format explicitly.

**Transfer and extraction.** Large foreground downloads use HTTPS ranges and retry a failed batch as one GET. Up to three workers can stage and verify upcoming components from local files, cache hits or downloads. They share the `--jobs` limit with foreground work. By default Rhun checks length, end of input and digest before extracting each private copy. [Signed Zstandard chunks](tar.md#overlap-authenticated-transfer-and-extraction) let extraction start during transfer. Whole-file verification still precedes publication. It can unpack independent ZIP entries, XZ blocks and Zstandard frames concurrently. A single Deflate stream uses one worker. Overlays apply in selection order, and the tree is published only after all succeed.

Reserve space for the expanded tree and in-flight archives. Use `--jobs 1` to reduce memory and disk use. On macOS and Linux, Ctrl-C stops workers and removes staging files. A forced kill, crash or power loss can leave temporary files behind.

**Archive limits.** Use classic ZIP below 4 GiB, at most 30,000 entries and at most 8 GiB expanded. Use simple ASCII paths without traversal components or Windows device names. Archive comments, Windows symlinks, ZIP64 and zstd are unsupported. See [the extractor](../src/unpack.zig) for the exact path and link checks.
