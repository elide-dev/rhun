# cargo-rhun

Package a Rust command-line tool for Rhun. Each release directory contains a ZIP per target, a descriptor with SHA-256 digests and inventories, and optionally one unsigned Cosmopolitan installer. Nothing is uploaded.

## Build from a Cargo project

Use Rust 1.89 or newer. From a temporary Rhun checkout, build the tools for this release job.

```sh
mise run build
cargo build --release --locked --manifest-path cargo-rhun/Cargo.toml
rhun_checkout="$PWD"
```

In your Rust project, commit a reviewed Cargo.lock and run the following command. Replace the URL with the HTTPS directory where you plan to host your release ZIPs.

```sh
PATH="$rhun_checkout/cargo-rhun/target/release:$PATH" cargo rhun \
  --builder "$rhun_checkout/build/rhun.exe" \
  --base-url https://downloads.example.org/demo/1.0.0/assets
```

For a binary named `demo` at version `1.0.0`, inspect `target/rhun/demo-1.0.0/demo.rhun` and try `sh target/rhun/demo-1.0.0/demo-install.exe --plan`. On Windows, launch the installer directly. Pass `--archive` with the matching local ZIP and `--prefix` with a new directory to install offline. The binary installs as `bin/demo` or `bin/demo.exe`.

- `--builder PATH` overrides `RHUN_BUILDER`. Use an independently trusted copy of Rhun.
- `--manifest-path PATH`, `-p PACKAGE` and `--bin NAME` select one binary. Otherwise the workspace default members must contain exactly one binary.
- The subcommand reads [Cargo metadata and compiler artifacts](https://doc.rust-lang.org/cargo/reference/external-tools.html) and builds with `--release --locked`. Use `--offline` to require already cached dependencies. As with any Cargo build, use trusted source and build scripts.
- The default target is the rustc host. Repeat `--target TRIPLE` for additional installed cross-compilation toolchains and linkers. Rhun packages one executable per target. Bundle external libraries and assets separately if your program needs them.
- `--out-dir DIR` sets a new output directory. Existing directories are refused.
- `--descriptor-only` skips the builder. Review and customize the generated descriptor before [signing a release](../docs/guide.md#sign-a-release). The wrapper does not attest to the origin of the binaries.

## Combine CI artifacts

You can also use prebuilt executables without a Cargo workspace. Collect independently verified artifacts from each platform job, then package them together.

```sh
PATH="$rhun_checkout/cargo-rhun/target/release:$PATH" cargo rhun --descriptor-only --bin demo --release-version 1.0.0 \
  --base-url https://downloads.example.org/demo/1.0.0/assets \
  --artifact x86_64-unknown-linux-gnu=artifacts/linux/demo \
  --artifact aarch64-apple-darwin=artifacts/macos/demo \
  --artifact x86_64-pc-windows-msvc=artifacts/windows/demo.exe \
  --out-dir dist
```

Discard the checkout and tools after the build. End users only need the generated installer. Publish the ZIPs using the exact names and bytes from the output directory. ZIP timestamps and permissions are fixed, so identical input bytes and the same locked compressor produce repeatable archives.

Supported [Rust targets](https://doc.rust-lang.org/rustc/platform-support.html) use x86_64 or aarch64 for Linux GNU or musl, macOS, and Windows GNU, GNU LLVM or MSVC. Rhun checks the format, width and CPU of each input. The publisher remains responsible for libc, minimum OS and CPU feature compatibility. When GNU and musl are both available for a Linux CPU, the GNU build is the default and the installer accepts `--musl`. A lone musl build is the default. A binary name must fit Rhun's 31-character portable name limit. Versions may use up to 47 ASCII letters, digits, dots, underscores or hyphens.

## Test offline

From the Rhun checkout, first run `mise run build` and `cargo fetch --locked --manifest-path cargo-rhun/Cargo.toml`. With those inputs in place, run the following checks.

```sh
cargo test --locked --offline --manifest-path cargo-rhun/Cargo.toml
python3 cargo-rhun/tests/roundtrip.py
```

The round trip compiles a temporary Rust workspace, selects a package, checks the installer plan and ZIP metadata, installs and runs the binary, and compares the prebuilt output byte for byte.
