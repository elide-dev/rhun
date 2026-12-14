# Rhun adoption guide

[Project overview](../README.md) · [Release layout](distribution.md) · [Offline replay](guide.html)

This guide takes you from an offline test with a tiny ZIP to a signed, multi-platform release. Run the commands from the repository root unless a step specifies another directory.

**Rhun is a release tool.** Run it in a temporary workspace, publish your product installer and discard the builder. Your users see your product name and version. They never install Rhun. The same portable executable runs on Linux, macOS and Windows, either directly or through [generated curl and PowerShell launchers](distribution.md).

HTTPS, ZIP extraction and signature checks are built in. A ZIP install leaves only the software tree by default. Signed releases can also open a [native graphical installer](#native-installers). PATH integration, Windows registration, guided setup and [installation reports](reporting.md) are optional, and a release can [make PATH integration its default](#path-by-default). No background service, post-install script or updater runs.

The launchers clean up their temporary executable on exit. A copy you download yourself stays where you saved it. Neither route creates a Rhun directory, a loader cache or a settings file in your home directory.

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

1. **Package the installed tree.** Put `bin/mytool` at the ZIP root if you want `$prefix/bin/mytool`. Rhun keeps every directory level. Preserve Unix executable bits and keep the Windows ZIP free of symlinks.
2. **Verify your release artifacts.** Enforce your signing and provenance policy before generating the descriptor. Compute the byte count and SHA-256 from each verified ZIP. Publish those exact bytes at stable HTTPS URLs with byte-range support.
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

The [distribution guide](distribution.md) walks through building and signing for S3 and a CDN. Here is a local example using the verified Elide ZIP names and an **unsigned development build**. Both commands accept the same CDN base and prefix. Replace the sample domain before publishing.

```sh
base=https://downloads.example.org
prefix=products/elide/1.7.0-rc.1
stage=$(mktemp -d)
sh build/rhun.exe --cdn "$base" "$prefix" examples/elide.rhun "$stage/release.rhun"
sh build/rhun.exe "$stage/release.rhun" "$stage/elide-install.exe"
sh build/rhun.exe --bootstrap "$base" "$prefix" "$stage/elide-install.exe" "$stage/dist"
```

Under the versioned prefix, serve `install.sh`, `install.ps1`, `installer.exe` and `assets/<each original ZIP name>`. Omit the `--cdn` step and build from the original descriptor to keep downloading ZIPs from GitHub. The public launch scripts point to the final installer and check its digest before running it. Generate them **after** signing the production installer.

A user who trusts the script source can request an offline plan from Bash or Zsh with a TLS 1.3 capable curl. The launcher downloads the installer. The plan itself fetches no software archive.

```sh
(set -o pipefail && curl -qfsSL --proto '=https' --tlsv1.3 https://downloads.example.org/products/elide/1.7.0-rc.1/install.sh | sh -s -- --plan)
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
| Variant | `default` needs no flag. A row named `musl` becomes `--musl`. A [`libc` line](#select-by-host-c-library) can select it automatically |
| Format | `zip` allows Deflate and stored entries. `store` requires stored entries. Signed [native installers](#native-installers) accept `msi`, `exe`, `pkg` or `dmg` |
| Bytes | Exact file length in decimal |
| SHA-256 | 64 lowercase hexadecimal digits |
| URL | Direct HTTPS URL without credentials or spaces |

Fields are whitespace-delimited. Use letters, digits, dots, underscores and hyphens in the name, version and variant. Variant names cannot collide with installer options. Keep the descriptor under 32 KiB including its generated header and terminating NUL. Up to 64 distributions are supported. Each combination of OS, architecture, CPU, variant and format must be unique.

An optional `contents` line directly after a ZIP records the number of central directory entries, total expanded bytes and comma-separated top-level names. For the Linux arm64 row above, the line is `contents 1882 1713889874 LICENSE.txt,README.txt,bin,conf,doc,include,lib,release`. Rhun compares all three fields with the verified ZIP before extracting it.

### Select by host C library

An optional `libc` line directly after a Linux ZIP row, before or after its `contents` line, states which C library the build needs.

```text
linux amd64 base default zip … https://…/elide.linux-amd64.zip
libc glibc 2.17
linux amd64 base musl zip … https://…/elide.linux-amd64-musl.zip
libc musl
```

`libc glibc MAJOR.MINOR` names the oldest glibc release the build runs on. `libc musl` marks a build that needs no glibc, such as a static musl build. When the user names no variant and the host cannot run the selected variant's glibc build, the installer picks the first `libc musl` row for the same OS and architecture instead: on musl hosts and on glibc older than the stated release. An explicit variant flag such as `--default` or `--musl` always wins.

The installer never runs a host program to decide. It reads the ELF interpreter of `/bin/sh`, falling back to the presence of `/lib/ld-musl-*.so.1`, and for glibc maps the `libc.so.6` beside that interpreter or in the usual library directories to read the release it reports, the same string `gnu_get_libc_version` returns. An unidentified host or an unreadable version keeps the default. Detection runs only for releases with a `libc` line. Plans show a `C library` line, and JSON plans a `libc` object with `requires`, `host`, `host_version` and `auto_selected`.

### Choose the default destination

Without further settings, the installer proposes a new versioned directory, `$HOME/.NAME-VERSION-VARIANT`. A `destination` line between the header and the first distribution fixes an unversioned default instead.

```text
destination data elide ELIDE_HOME
```

| Field, in order | What to put there |
| --- | --- |
| Scope | `data` places the directory in the user data directory: `${XDG_DATA_HOME:-$HOME/.local/share}/NAME` on Linux and macOS, `%LOCALAPPDATA%\NAME` on Windows, falling back to `%USERPROFILE%\.local\share\NAME`. `home` uses `$HOME/NAME` |
| Name | One path component using the descriptor token characters, such as `elide` or `.elide`. No separators, `..`, trailing dot or Windows device names |
| Variable | Optional. An uppercase environment variable that overrides the default with an absolute path, like `--prefix` |

`--prefix` wins over the variable, and the variable wins over the scope. A relative `XDG_DATA_HOME` is ignored, as the XDG specification requires. For the release default only, the installer creates missing parent directories such as `~/.local/share` with mode 0700. An override or `--prefix` needs an existing parent. The plan reports the destination, where it came from (`destination_source`: `prefix`, `default`, `release` or the variable name) and whether parents will be created (`create_parents`).

### Upgrade in place

By default a destination must be new. An `upgrade` line between the header and the first distribution lets the installer replace a previous installation of the same product.

```text
upgrade .elide-manifest
```

The optional name is the owned-file manifest at the installation root. It defaults to `.install-manifest`. The manifest holds one `/`-separated relative path per line, sorted in byte order, for every file and symbolic link the installation owns. Directories are not listed. This is the format Elide's own installer and `elide upgrade` read and write.

| Destination | Result |
| --- | --- |
| Absent | Install as usual and write the manifest |
| Empty directory | Replace it |
| Directory with a valid manifest | Upgrade, as below |
| Anything else, including a symlink, a file, a directory owned by another user, a non-empty directory without a manifest or a manifest with unsafe paths | Refuse with exit status 1. Nothing changes |

An upgrade extracts and verifies the new tree beside the destination and records its manifest there. It then moves every file the previous manifest does not list into the new tree, keeping user-added files and directories. If the new release ships a path the user created, it refuses before changing anything. On Linux the two trees switch with one atomic rename. Elsewhere, or when the filesystem refuses, two renames switch them and any failure restores the previous tree and moves the files back. Finally only the paths the previous manifest lists, and the old manifest, are deleted from the switched-out tree. No walk follows a symbolic link, so a link into another directory is moved or removed as a link. Anything unexpected that appears in the old tree is kept and reported. A crash or power loss during the switch can leave files in the `NAME.install-*` staging directory beside the destination.

The plan reports `replaces`, the `manifest` name and the number of `owned_files`. Descriptors without `upgrade` keep the "destination must be new" rule. Interactive installs show the same decision in their review.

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

**No download is needed for these commands.** The plan includes the selected build, SHA-256, transfer policy, signature status, source commit, destination and any requested profile or registry changes. It shows the inventory when the publisher supplied one. A JSON plan goes to stdout and diagnostics go to stderr. The default installation makes no changes to PATH or the registry unless the release [enables PATH by default](#path-by-default).

On Linux, `--plan` and `--dry-run` apply Landlock and a seccomp filter through Cosmo pledge where available. Check the `sandbox` field for the active protection, or use `--plan --require-sandbox` to fail unless both are enforced. The [sandbox guide](sandbox.md) covers fallback behavior and limitations. Inspection and preview commands never send reports.

For a file-by-file review, use a cached ZIP or omit `--archive` to fetch the selected distribution. Both commands use temporary storage and leave the install destination untouched.

```sh
zip=build/assets/1.7.0-rc.1/elide.macos-arm64.zip
sh build/elide-install.exe --verify-only --archive "$zip"
sh build/elide-install.exe --list-files --archive "$zip" > inventory.tsv
```

`--verify-only` checks the archive length, SHA-256 and ZIP inventory. `--list-files` does the same checks, then emits one tab-separated row per entry with type, expanded bytes and relative path. These checks skip decompression. Installation additionally checks the extracted data and CRCs.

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

The user starts it with `sh ./elide-install.exe --interactive`. Omitting the flag skips installation questions. A separately configured failure report can still ask for consent in a supported terminal unless the user passes `-y`, `--yes` or `--noninteractive`. Omitting `interactive on` disables the feature even if the questions are present. A guided build must include a final `confirm` question. Each question has a fixed purpose and a printable ASCII label of at most 127 characters. Descriptors cannot supply executable commands.

Guided setup requires a shared, foreground terminal with line input, color support and at least 40 columns by 8 rows. Redirects, recognized agents and CI, plain mode and unsupported terminals make an explicit interactive request fail before any payload transfer or changes. The installer shows its plan and requires a final **yes**. Press Enter at confirmation, type `q` or send EOF to leave without installing. When a system APE loader is unavailable, the executable uses a private temporary loader and cleans it up on exit. On Apple Silicon the bundled loader requires the Xcode command line tools.

| Question | Behavior |
| --- | --- |
| `method` | Offer Rhun's ZIP. For Elide's default destination, detected mise or apt-get can also show instructions and exit. Rhun never launches those programs. Their version and trust policy may differ. A local ZIP or `--require-attestation` suppresses these alternatives. |
| `path` | Offer user PATH integration, defaulting to no. An explicit `--add-path` already selects it. |
| `cleanup` | Report Elide launchers on PATH. At the default destination, offer to move one earlier guided installation with a matching `.install-receipt` receipt to a private `$HOME/.Elide-backup-*` directory. The move happens only after the new installation and requested integration succeed. Keep all by default. |
| `confirm` | Review the chosen settings and approve the installation. This question is required. |
| `report` | Ask separately before sending a failure or crash report to a configured endpoint. The default answer is no. |

Only a guided install with cleanup enabled at the default location writes the receipt. Rhun leaves unmanaged directories, package-manager installs and shell entries for earlier versions alone. To restore an archived install, move the original directory from its printed backup path back to its old location.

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

You can move the signing step to an offline machine. Return the exact descriptor and detached signature to the same builder. Use `unzip -p install.exe elide.run` to inspect what you are shipping.

> **Verify the installer before first use.** A self-check starts after executable code is already running. Someone who replaces the entire installer can replace its verifier and key. Use `--verify` with an independently trusted matching builder and public key, or authenticate the final executable through your distribution channel.

The signed stage checks the signature and stage digest before processing even `--plan`. It rejects modified ZIP directories, appended data and repacking. The supported [OpenPGP profile](https://www.rfc-editor.org/rfc/rfc9580.html#section-5.2) uses GnuPG v4 RSA primary keys of 2048, 3072 or 4096 bits with exponent 65537 and binary detached SHA-256 signatures. Signing subkeys and Ed25519 are unsupported. Enforce key revocation, expiry and rollback policy in your release process.

### Verify upstream provenance

The [Elide release generator](../scripts/elide.py) verifies the Sigstore build bundle for every ZIP and the GitHub SLSA publication statement. It checks the workflow identities, source repository and commit, signed timestamps, and signed artifact names and digests. The generator emits a final `@github-v1` line with the publication payload, original ECDSA signatures and public keys. The release signer authenticates these pins when signing `elide.run`.

At launch, Rhun verifies the original signatures offline and matches every ZIP to the signed publication statement. This verifier supports the compact GitHub-hosted SLSA v1 profile used by Elide. Certificate identities, trust roots, timestamps and transparency evidence are checked during release generation. The installer relies on the release signer for those checks.

Use `--require-attestation` to require **both** a signed installer and valid upstream proof. The JSON plan distinguishes a valid embedded proof (`attested`) from a proof with signed key pins (`trusted_attestation`). Unsigned development builds fail this policy. A malformed proof fails even without the flag. Generic descriptors may omit upstream proof.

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

Unless the release [enables upgrades](#upgrade-in-place), an existing destination is refused: the installer names the path, changes nothing and exits with status 1, including through the generated launchers.

### User PATH and Windows registration

Pass the same integration options to `--plan` first to review exactly which profile or registry key will change.

```sh
sh ./elide-install.exe --plan --add-path --shell zsh
sh ./elide-install.exe --add-path --shell zsh
```

On Unix, `--add-path` appends a quoted, repeat-safe entry for the installed `bin` directory. The shell defaults to `$SHELL`, falling back to sh when unset. Rhun checks file ownership and refuses unsafe profiles. Start a new shell to pick up the change.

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

### PATH by default

A `path on` line between the header and the first distribution makes PATH integration the default for ZIP installs. Users opt out with `--no-path`, and a guided install asks the `path` question with yes as the default.

```text
path on
```

On Unix such a release first tries a symbolic link named after the lowercase product, `~/.local/bin/elide` for Elide, pointing to the same name in the installed `bin` directory. That needs `~/.local/bin` to exist, to appear literally on `PATH`, and to be owned by the user and not writable by group or others, like `HOME` and `~/.local`. The installer then needs no new shell. An existing link is kept when it already points there and replaced in one rename when it points to a launcher of the same name in another `bin` directory. Anything else at that name is refused before installation, leaving the destination untouched. Otherwise, or with an explicit `--shell`, the installer appends the profile entry described above. Windows keeps updating `HKCU\Environment\Path`. The plan reports `add_path`, the `integration` summary and the planned link as `path_link`. Releases without `path on` keep PATH integration opt-in and never create links.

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

The [Elide 1.7.0-rc.1](https://github.com/elide-dev/elide/releases/tag/v1.7.0-rc.1) example has five ZIPs. It covers macOS arm64, Windows amd64, Linux arm64 and Linux amd64, plus a Linux amd64 `--musl` variant. The development CLI installed by mise is separately pinned to 1.6.4.

For the full run, install Python 3.11+ with TLS 1.3, GnuPG, OpenSSL, Cosign with signed timestamp support, GitHub CLI with source and signer digest support, and Docker. Authenticate `gh` with read access to `elide-dev/runtime`. Allow about 2.8 GB for cached ZIPs, additional scratch space and 4 GiB of container memory.

```sh
mise run container
```

The host verifies the release and generates a disposable signing identity. The container requires attestation and checks the offline JSON plan against the ZIP. The container has no network, a read-only root filesystem and a writable temporary filesystem. It installs the matching Linux ZIP, checks the complete tree against the archive, retries to confirm overwrite protection, then runs the installed launcher.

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
| `mise run verify` | Verify all five upstream ZIPs and compare the generated descriptor with the checked-in example |
| `mise run candidate` | Run tests and verification, then build an **unsigned** candidate |
| `mise run container` | Build a test-only signed installer under `build/demo-signed/` and exercise it in Docker |
| `mise run sign` | Use `RHUN_SIGNING_FINGERPRINT` to produce the signed Elide installer under `build/signed/` |
| `sh tests/container.sh build/signed` | Exercise the existing signed release on the Docker host's Linux architecture |

### Update the Elide release

[The verifier](../scripts/elide.py) fetches ZIPs and Sigstore bundles from `elide-dev/elide`. It pins the GitHub OIDC issuer, source commit and two workflow identities in `elide-dev/runtime`. Cosign checks `job.build-dist.yml`. [GitHub CLI](https://cli.github.com/manual/gh_attestation_verify) checks a SLSA v1 statement from `job.publish-release.yml` and the verifier matches the signed filename and digest. See [Sigstore verification](https://docs.sigstore.dev/cosign/verifying/verify/) and [GitHub artifact attestations](https://docs.github.com/en/actions/concepts/security/artifact-attestations) for the upstream trust models.

For a new version, independently review the runtime commit and update `VERSION` and `COMMIT` in the verifier. Generate the new descriptor into a temporary file, review the diff against [examples/elide.rhun](../examples/elide.rhun), then replace the example and rerun the container test. Publish only outputs from a successful run in a clean workspace. The generic builder trusts the supplied descriptor.

## Reference

| Option | Behavior |
| --- | --- |
| `--preview` · `--skin NAME` · `--plain` | Simulate progress, choose artwork or suppress styling |
| `--plan` · `--dry-run` | Review the selection, inventory, trust and destination offline. Add `--json` for automation |
| `--require-sandbox` | Require both Linux protections for `--plan` or `--dry-run` |
| `--telemetry` · `--no-telemetry` | Enable reporting to the configured endpoint or veto all reports and reporting questions |
| `--list` · `--version` | Show every target and variant or print product and release |
| `--verify-only` | Verify a ZIP or native installer and its publisher without installing |
| `--list-files` | Verify a ZIP and emit its file list |
| `--allow-native` | Authorize a [native graphical installer](#native-installers) after verification |
| `--gui` | Open the [native Mac review window](macos.md) from a Mach-O installer. Use this option alone |
| `--interactive` | Ask the questions enabled by the release in a supported human terminal |
| `-y` · `--yes` · `--noninteractive` | Accepted for compatibility with shell installers. Installation is already unattended without `--interactive`. These flags conflict with `--interactive` and also suppress the failure-report question |
| `--require-attestation` | Reject unsigned installers and missing upstream proof |
| `--add-path` · `--shell NAME` | Append the installed bin directory to user PATH. Select the Unix profile explicitly if needed |
| `--no-path` | Skip PATH integration that the release [enables by default](#path-by-default) |
| `--register` | Register the launcher in Windows App Paths for the current user |
| `--proxy URL` · `--no-proxy` | Override proxy routing or connect directly |
| `--prefix DIR` | Choose a new directory, or a previous installation when the release [enables upgrades](#upgrade-in-place). The default is `$HOME/.NAME-VERSION-VARIANT` unless the descriptor [sets a destination](#choose-the-default-destination) |
| `--archive FILE` | Use a local copy of the selected file with the same length and digest checks |
| `--jobs N` | Use 1–16 workers. Defaults to at most eight. Use 1 to disable parallel transfers |
| `--mbps N` | Override the throughput estimate when both ZIP formats are offered |
| `--help` · `--licenses` | List available variant flags or print embedded dependency notices |
| `NO_COLOR=1` | Disable the terminal progress bar. Redirected output also omits it |

**Selection.** Rhun checks the host OS, architecture and usable AVX2 support, and on Linux the [host C library](#select-by-host-c-library) when rows state one. An eligible AVX2 row wins over the baseline for the chosen variant. If both formats are available, Rhun samples up to 1 MiB to estimate transfer and decode time. Local archives, guided installation, previews and `--plan` assume 100 Mbps unless overridden, so their selection can differ from a live run.

**Transfer and extraction.** Large downloads use HTTPS byte ranges. A failed range batch retries as one GET. Rhun verifies the full SHA-256 before extracting, inflates independent ZIP entries concurrently, checks CRCs, creates relative links last and renames the staged tree into place. A single Deflate stream uses one worker. Reserve space for the archive and expanded tree. On macOS and Linux, Ctrl-C during transfer, verification or extraction stops the workers and removes staging files. A forced kill, crash or power loss can leave temporary files behind.

**Archive limits.** Use classic ZIP below 4 GiB, at most 30,000 entries and at most 8 GiB expanded. Use simple ASCII paths without traversal components or Windows device names. Archive comments, Windows symlinks, ZIP64, xz and zstd are unsupported. See [the extractor](../src/unpack.zig) for the exact path and link checks.
