# Package an installer with Bazel

The [rules](defs.bzl) run a trusted Rhun builder on a macOS or Linux execution platform. They produce standalone Cosmopolitan installers for the platforms specified by the release descriptor, including Windows. No signing secret is passed to a Bazel action.

## Try the repository target

```sh
mise run build
bazel build //:elide_installer
cmp bazel-bin/elide_installer.exe build/elide-install.exe
sh bazel-bin/elide_installer.exe --plan
```

The root [BUILD.bazel](../BUILD.bazel) uses the locally built `build/rhun.exe`. Bazel tracks the builder and descriptor as inputs. A build never runs the installer.

## Use from another module

For a local checkout beside your own repository, add the following to `MODULE.bazel`.

```starlark
bazel_dep(name = "rhun")
local_path_override(module_name = "rhun", path = "../rhun")
```

For a shared release pipeline, pin a reviewed commit using [git_override](https://bazel.build/rules/lib/globals/module#git_override) instead of the local path. Supply the corresponding trusted builder as a file label in the execution configuration. The example below uses a file in the consumer package. Use a SHA-256 pin if you fetch the builder from a remote source.

```starlark
load("@rhun//bazel:defs.bzl", "rhun_installer")

rhun_installer(
    name = "my_app",
    builder = "rhun.exe",
    descriptor = "my_app.rhun",
)
```

Run `bazel build //:my_app` to get `bazel-bin/my_app.exe`. This target produces an unsigned development installer.

## Prepare and seal a release

Use the same builder and exported public key for all three rules. Place the following targets in your consumer package.

```starlark
load("@rhun//bazel:defs.bzl", "rhun_prepare", "rhun_seal", "rhun_verify")

rhun_prepare(
    name = "release",
    builder = "rhun.exe",
    descriptor = "my_app.rhun",
    public_key = "release.gpg",
)

rhun_seal(
    name = "setup",
    builder = "rhun.exe",
    prepared = ":release",
    public_key = "release.gpg",
    signature = "release.run.sig",
)

rhun_verify(
    name = "check",
    builder = "rhun.exe",
    installer = ":setup",
    public_key = "release.gpg",
)
```

1. Run `bazel build //:release`. The result is `bazel-bin/release.run`.
2. [Sign the prepared bytes](../docs/guide.md#sign-a-release) outside Bazel. Place the detached OpenPGP signature in the package as `release.run.sig`.
3. Run `bazel build //:setup //:check`. Sealing checks the signature and verifies the resulting `bazel-bin/setup.exe`. The separate check target also accepts an existing installer and writes `bazel-bin/check.verified` on success. Consume the stamp as a build dependency when gating another target.

Bazel can cache successful actions. Use trusted caches or independently verify the downloaded installer with a trusted builder before publishing. The execution environment needs Bash, [five shell utilities](../docs/guide.md#running-the-portable-executable) and temporary storage that permits executing the bundled Cosmopolitan loader.

## Test

```sh
buildifier -mode=check --lint=warn MODULE.bazel BUILD.bazel bazel/BUILD.bazel bazel/defs.bzl
python3 bazel/test_rules.py
```

The test consumes this module from a temporary workspace, checks the development installer against a direct build, signs the prepared descriptor with a disposable GnuPG key, verifies the signed installer and rejects modified bytes.

## Bazel execution

Bazelisk selects [Banda Preview 11](https://github.com/elide-dev/banda/releases/tag/v9.4.0-trufflestar.11) for Bazel 9.4.0. Run `bazel --version` to check the selection.

Builds run locally by default. For authenticated builds, add both headers to the ignored `user.bazelrc`.

```text
build:buildbuddy --remote_header=x-buildbuddy-api-key=<key>
build:buildbuddy --bes_header=x-buildbuddy-api-key=<key>
```

Use `--config=buildbuddy` for the remote cache or `--config=remote` for Linux x86-64 execution via `rbe.elide.dev`. Main-branch CI uses remote execution when the BuildBuddy key is available. Fork builds need no key.
