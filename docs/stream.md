# Check streamed builds in a release job

This is an optional release-engineering check. Distribute the branded installer or its generated launch scripts to users. In the release job, use a trusted copy of the **matching Rhun builder** and the publisher's independently authenticated OpenPGP public key. The builder accepts a signed installer on stdin. Use the literal `--` separator before installer options.

```sh
curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 \
  https://downloads.example.org/install.exe |
  sh build/rhun.exe --run-stdin release.gpg -- --plan
```

Omit `--plan` to install. To try a local test signature after `mise run container`, run the following command.

```sh
sh build/rhun.exe --run-stdin build/demo-signed/release.gpg -- \
  --require-attestation --plan < build/demo-signed/elide-install.exe
```

Rhun buffers up to 64 MiB, compares both architecture slices and the key with the trusted builder, checks the signed descriptor and validates the ZIP layout before launching anything. The child receives argument strings unchanged and stdin at EOF. Guided installation requires terminal input and is unavailable in this mode.

The APE reopens its own executable to verify the stage and descriptor. Rhun creates a private temporary directory under `TMPDIR` or the platform temporary directory, runs the validated copy and removes it on child exit, including failed installs. Use a trusted, executable temporary filesystem. Abrupt termination of the launcher can leave the directory behind. No previously saved installer is removed. A streamed plan uses this same temporary launcher before the stage starts enforcing its plan restrictions.
