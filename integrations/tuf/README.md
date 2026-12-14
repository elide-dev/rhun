# Verify a staged release with TUF

`rhun-tuf` is an optional publisher-side check for an initial installation. It uses [tough](https://github.com/awslabs/tough) to authenticate repository metadata and compare the entire staged CDN release against signed targets. It runs offline, never executes an installer or script, and adds no update service to installed software.

## Release workflow

1. Authenticate the publisher's TUF root independently and pin it in a trusted release environment, for example as `trust/root.json`. Keep the trust anchor separate from the downloaded repository. The root file determines whose signatures the gate accepts.
2. Generate the launchers from the final installer with `sh build/rhun.exe --bootstrap https://cdn.example.org products/tool/1.0.0 installer.exe dist`. Copy every base and component archive in the [CDN descriptor](../../docs/distribution.md) into `dist/assets/`. Freeze this staging tree for the remainder of verification and publication.
3. Use your normal TUF signing process to authorize these exact files under the versioned prefix. For example, `dist/install.sh` must be signed as `products/tool/1.0.0/install.sh`, and `dist/assets/tool.zip` as `products/tool/1.0.0/assets/tool.zip`. Preserve path components. Signing only the basenames will fail verification.
4. Obtain a complete local snapshot of the signed repository metadata, including any intermediate root rotations and delegated roles. Place it under `repository/metadata/`. Configure a persistent trusted state directory per repository, outside both staging and metadata directories. Serialize access to this directory.
5. From the Rhun checkout run the following commands. The first fetches locked build dependencies. Subsequent verification can run with networking disabled.

```sh
cargo fetch --locked --manifest-path integrations/tuf/Cargo.toml
mkdir -p .local/tuf-state
cargo run --locked --offline --manifest-path integrations/tuf/Cargo.toml -- \
  --root trust/root.json --metadata repository/metadata \
  --prefix products/tool/1.0.0 --release dist --state .local/tuf-state
```

Publish the exact verified files only if the command exits successfully. For a CI worker, keep the state directory in trusted persistent storage outside an untrusted checkout. The [repository loader](https://docs.rs/tough/latest/tough/struct.RepositoryLoader.html) checks signatures and metadata expiration. It uses state from earlier checks to detect rollback. Omitting `--state` uses fresh temporary state and cannot detect rollback across separate runs. Use a reliable system clock.

The gate requires `install.sh`, `install.ps1` and `installer.exe`. It checks every regular file in the release, including ZIP, TGZ and TXZ archives, against its signed length and SHA-256. It rejects symlinks, missing or additional files, duplicate target paths and unsafe target names. It accepts ASCII letters, digits, dots, hyphens, underscores and plus signs within path components. Each release uses its own prefix.

This gate authenticates staged bytes at verification time. Changes made afterward require a fresh check. It does not give a client fetching an unauthenticated shell script an independent trust anchor. Continue to verify the Rhun installer with a trusted builder and public key and enforce your provenance policy before publication.

## Test offline

After fetching the build dependencies, run `python3 integrations/tuf/test.py` with OpenSSL 3 available. Tests generate four disposable Ed25519 role keys, build a local repository, and cover valid targets, modified files, invalid metadata signatures, expiry, missing and extra targets, symlinks on Unix, and metadata rollback. The keys live only in temporary test directories.
