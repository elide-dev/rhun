# Rhun for GitHub Actions

The [composite action](../action.yml) turns an existing release descriptor into an installer, or prepares, seals and verifies a signed release. It runs a supplied builder locally. It does not download or run the installer, publish artifacts or handle private keys.

Use a runner with Bash, Python 3.9+ and a trusted Rhun builder. These steps assume a checked-out copy of this repository and a prior `mise run build`. To use Rhun from another repository, replace `./` with the repository containing this action pinned to a reviewed commit SHA. Provide your own trusted `builder` file in the runner workspace. Pin the action and builder independently.

```yaml
- name: Package the installer
  id: rhun
  uses: ./
  with:
    builder: build/rhun.exe
    source: examples/elide.rhun
    output: dist/elide-install.exe
- name: Record the installer digest
  shell: bash
  env:
    INSTALLER: ${{ steps.rhun.outputs.path }}
    SHA256: ${{ steps.rhun.outputs.sha256 }}
  run: printf '%s  %s\n' "$SHA256" "$INSTALLER"
```

Inputs are file paths relative to the workspace or absolute paths. A new output file is required for each build. The action creates parent directories. It returns `path` (absolute) and `sha256` (lowercase hexadecimal). If the builder comes from a binary distribution, pass its independently trusted SHA-256 as `builder-sha256` to check the executable before use. The default builder is `build/rhun.exe`.

| `mode` | `source` | Other inputs | Default output |
| --- | --- | --- | --- |
| `build` (default) | Release descriptor | — | Unsigned `installer.exe` |
| `prepare` | Release descriptor | `public-key` | `elide.run` |
| `seal` | Prepared `elide.run` | `public-key`, `signature` | Signed and verified `installer.exe` |
| `verify` | Signed installer | `public-key` | Original file, unchanged |

For a [signed release](../docs/guide.md#sign-a-release), use the same builder and binary OpenPGP public key throughout. Sign the prepared bytes in a separate trusted signing environment, then pass the detached signature back. Use these steps on either side of the signing step.

```yaml
- uses: ./
  with:
    mode: prepare
    public-key: release.gpg
    source: app.rhun

# Retrieve elide.run.sig from your signing process before continuing.
- uses: ./
  id: signed
  with:
    mode: seal
    public-key: release.gpg
    source: elide.run
    signature: elide.run.sig
    output: dist/app.exe
```

Run `python3 .github/test_action.py` after building to exercise all modes with an isolated GnuPG key. Add `--act` to run the local composite workflow using act, Docker and a cached `python:3.13-slim-bookworm` image with container networking disabled. Lint the workflow with `actionlint .github/action-test.yml`.
