# Publish a versioned installer

Run the builder in your release job. The distribution consists of two optional launch scripts, one product installer and the ZIPs for the supported platforms. The end user needs none of the release tools.

## Object layout

For a CDN base of `https://downloads.example.org` and prefix `products/elide/1.7.0-rc.1`, use these exact keys under the bucket root.

```text
products/elide/1.7.0-rc.1/
├── install.sh
├── install.ps1
├── installer.exe
└── assets/
    ├── elide.linux-amd64.zip
    ├── elide.linux-amd64-musl.zip
    ├── elide.linux-arm64.zip
    ├── elide.macos-arm64.zip
    └── elide.windows-amd64.zip
```

Use a new prefix for every published set of bytes. Both builder commands accept an HTTPS base with an optional path, then a public prefix composed of letters, numbers, dots, underscores, hyphens and slashes. Pass `-` for an empty prefix. Avoid credentials and temporary signed URLs. Keep private signing material and build inputs out of the public tree.

## Build the release

The example assumes a clean workspace with `mise run candidate` already completed and a trusted GnuPG primary key selected as described in [Sign a release](../README.md#sign-a-release).

```sh
set -eu
base=https://downloads.example.org
prefix=products/elide/1.7.0-rc.1
builder=build/rhun.exe
sh "$builder" --cdn "$base" "$prefix" build/verified.rhun build/cdn.rhun

gpg --export "$RHUN_SIGNING_FINGERPRINT" > build/publisher.gpg
sh "$builder" --prepare build/publisher.gpg build/cdn.rhun build/elide.run
gpg --no-options --local-user "${RHUN_SIGNING_FINGERPRINT}!" \
  --digest-algo SHA256 --detach-sign build/elide.run
sh "$builder" --seal build/publisher.gpg build/elide.run build/elide.run.sig build/setup.exe
sh "$builder" --verify build/publisher.gpg build/setup.exe
sh "$builder" --bootstrap "$base" "$prefix" build/setup.exe build/dist

mkdir build/dist/assets
cp build/assets/1.7.0-rc.1/elide.*.zip build/dist/assets/
```

`--cdn` maps each ZIP to `BASE/PREFIX/assets/ORIGINAL_FILENAME` before signing. It preserves the upstream proof and rechecks its bindings. Keep the original ZIP names, lengths and bytes. Skip this step to leave assets hosted at their original HTTPS URLs. The Rust packager can also take the final assets directory directly as `--base-url`.

`--bootstrap` requires a matching builder and a new output directory. It validates the installer structure and stage, copies the input bytes as `installer.exe`, and embeds that file's URL and SHA-256 into both scripts. The separate `--verify` step pins your independently trusted publisher key. An unsigned development installer is also accepted for local testing. Discard any partial staging output on failure.

Before publishing, compare the staged files with your authorized targets using the optional [tough release check](../integrations/tuf/README.md). Keep the root of trust outside the CDN. This workflow covers initial installation only.

## Serve from S3

Use a private S3 bucket behind CloudFront with [origin access control](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-s3.html). Configure TLS 1.3 and preserve the original bytes and [range responses](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/RangeGETs.html). Use a dedicated versioned prefix, avoid content transformations and stage the assets before the installer and launchers. The following commands are for an authorized publication job.

```sh
destination="s3://YOUR-BUCKET/$prefix"
aws s3 cp build/dist/assets/ "$destination/assets/" --recursive --content-type application/zip
aws s3 cp build/dist/installer.exe "$destination/installer.exe" --content-type application/octet-stream
aws s3 cp build/dist/install.sh "$destination/install.sh" --content-type text/plain
aws s3 cp build/dist/install.ps1 "$destination/install.ps1" --content-type text/plain
```

## End-user commands

The scripts require a trusted source. An attacker who can replace the first script can change the digest inside it. Distribute an independently authenticated script or executable when the CDN alone is insufficient as the trust anchor. Neither launcher needs the Rhun builder, GPG or a package manager.

With a TLS 1.3 capable curl and `sha256sum`, `shasum` or `openssl`, preview the plan on macOS or Linux. Remove `--plan` to install. Use `--interactive` to request a guided installation if the product enables it.

```sh
curl -qfsSL --proto '=https' --tlsv1.3 https://downloads.example.org/products/elide/1.7.0-rc.1/install.sh | sh -s -- --plan
```

In PowerShell 7.4 or newer on a TLS 1.3 capable platform, use a child PowerShell process so the launcher's exit code reaches the calling shell. Windows users can also run the native `installer.exe` directly.

```powershell
$url = 'https://downloads.example.org/products/elide/1.7.0-rc.1/install.ps1'
$script = (Invoke-WebRequest -Uri $url -SslProtocol Tls13).Content
pwsh -NoProfile -Command { param($source) & ([scriptblock]::Create($source)) --plan } -args $script
```

The launcher downloads to private scratch, compares the entire executable with the pinned digest, invokes it with the user's options, then removes temporary files. A plan still fetches the installer itself. It skips the product ZIP. The executable checks its own signed release envelope and selects the correct ZIP. Interruption by a forced kill or power loss can leave temporary files behind. No persistent installer service, updater or user preference store is installed.
