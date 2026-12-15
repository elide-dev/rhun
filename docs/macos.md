# Ship a Mac installer

Use **a disk image for Finder** and **a CLI for terminal users**. Both come from the same [signed release](guide.md#sign-a-release). The app and CLI are Universal 2 executables for macOS 12 or later. They run on Apple silicon and Intel without a compiler, Rosetta or an APE loader.

![Elide on Apple silicon showing the install location, inventory, verified source and optional PATH change](elide-macos.png)

*The AppKit review window rendered offscreen with the signed Elide 1.7.0-rc.1 plan, a disposable test key and a sample home directory.*

## Choose an output

| Output name | What users get | Apple ticket |
| --- | --- | --- |
| `Install Elide.dmg` | A read-only disk image containing `Install Elide.app`. Open the app directly from the image. | Stapled to the app and the image |
| `Install Elide.app` | A Finder app that opens the review window | Stapled to the app |
| `elide-setup` | A native terminal command with the [usual options](guide.md#reference) plus `--gui` | Checked online |

Rhun infers the format from the lowercase suffix. Any other filename produces a CLI. A universal installer still needs a compatible **product** download. Include both `macos arm64` and `macos amd64` rows to support both. The [Elide example](../examples/elide.rhun) has a Mac download for Apple silicon only.

For a ZIP, the app shows the destination, file inventory when supplied, download URL and archive digest. PATH changes and optional reports start unchecked. The window refreshes the plan when choices change. **Edit → Copy Installation Plan** copies the reviewed JSON. The app fixes the throughput estimate at 100 Mbps so the installer uses the ZIP the user reviewed. Use the CLI for a custom destination, archive or [guided terminal questions](guide.md#guided-installation).

For a [PKG or DMG download](guide.md#native-installers), the app shows the publisher pin and requires **Open Installer**. Rhun verifies the payload before handoff. Finish or cancel in the second window. That installer controls its own permissions, files and receipts.

## Test locally

Start with the [verified release builder](releases.md#verify-a-download) in `build/`. Use the same builder that created your signed `install.exe`, plus the public key you trust for this release. These commands run on a Mac with the Apple developer tools. Choose unused output paths.

```sh
sh build/rhun.exe --macos release.gpg install.exe elide-setup \
  --id dev.elide.installer --ad-hoc
./elide-setup --plan --json
./elide-setup --gui

sh build/rhun.exe --macos release.gpg install.exe "Install Elide.dmg" \
  --id dev.elide.installer --ad-hoc
```

Ad hoc signing tests local execution and integrity. It provides no publisher identity or notarization. Keep these files local. To try Elide without a release key, [run the container test](guide.md#test-elide-in-docker) and use `build/demo-signed/release.gpg` and `build/demo-signed/elide-install.exe` as the two inputs.

## Sign and notarize

On a trusted publishing Mac, install Xcode and your **Developer ID Application** certificate with its private key. Choose a reverse-DNS bundle ID you control. Set up a [notarytool Keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) once. Keep account credentials and the certificate out of source control.

```sh
security find-identity -v -p codesigning
xcrun notarytool store-credentials "elide-notary"
```

Set `IDENTITY` to the full identity shown by Keychain, including the team in parentheses. Run this step **only when ready to submit your software to Apple**.

```sh
IDENTITY='Developer ID Application: Example Corporation (A123456789)'
sh build/rhun.exe --macos release.gpg install.exe "Install Elide.dmg" \
  --id dev.elide.installer --identity "$IDENTITY" --notary-profile elide-notary
```

Rhun signs the executable with hardened runtime and a secure timestamp. It verifies the identity, submits a ZIP to Apple and waits for acceptance. For a disk image, it staples and validates the app ticket before creating, signing, submitting and stapling the image. Packaging stops on rejection, timeout, signature mismatch or failed policy assessment. There is no automatic fallback to ad hoc signing.

Apple [cannot staple a ticket to a standalone executable](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow). Rhun verifies the CLI ticket online. Distribute a CLI or standalone app in a ZIP that preserves permissions and bundle contents, for example with `ditto -c -k --keepParent "Install Elide.app" "Install Elide.zip"`. Publish the final DMG as-is. Sign checksums and attestations **after** notarization and stapling. Test a fresh browser download on a clean Mac with Gatekeeper enabled and the quarantine attribute intact.

## What each signature covers

* The builder checks the portable installer against its own stage and your supplied public key. It verifies the OpenPGP signature, stage digest, canonical ZIP and any embedded provenance before packaging.
* Each native slice stores that verified portable file as read-only data. The Mac executable verifies it again before showing help, planning or installing. It runs the shared native installer code directly. To inspect `elide.run` with ZIP tools, use the original `install.exe`.
* The [Developer ID signature and notarization](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) authenticate the Mac deliverable. OpenPGP covers the embedded release. A replacement verifier or key must be detected by authenticating the outer executable. The downloaded software has its own trust requirements.

## Build from source

The released Cosmopolitan builder includes the compressed Universal 2 template. A [source build](guide.md#try-it-locally) on macOS compiles it with the Apple SDK. Set `MACOS=0` for a portable-only builder. A Linux checkout builds portable-only by default. CI compiles the template on a Mac and checks its SHA-256 on Linux before building the single release builder with `MACOS=1`.

For a separate signing pipeline, a template-enabled builder on any host can export an unsigned intermediate with `sh build/rhun.exe --macos release.gpg install.exe installer.macho --unsigned`. The descriptor must still be signed. Protect the intermediate in transit, sign and notarize on macOS and never ship the unsigned file. To use Rhun’s own packaging step, take the verified builder, public key and signed portable installer to the publishing Mac instead.

Run `python3 tests/macos_stage.py` to exercise the embedded template. On macOS, `python3 tests/macos_gui.py` tests the window offscreen and `python3 tests/macos_sign.py` exercises ad hoc signing and disk image mounting. CI simulates the credentialed Apple service responses and never submits a publisher’s code.
