# Releasing Rhun

This workflow publishes the portable **builder**. Publishers use that builder to [sign their own installers](guide.md#sign-a-release) with their own keys. The unsigned Elide example exercises the CI matrix and stays out of the release.

## Verify a download

The following example uses `0.10`. Use an empty working directory and an authenticated GitHub CLI with attestation support. Check the version, commit and builder digest before running the executable.

```sh
repo=elide-dev/rhun
version=0.10
gh release download "$version" --repo "$repo"
commit=$(gh api "repos/$repo/git/ref/tags/$version" --jq .object.sha)
gh attestation verify rhun.exe --repo "$repo" --source-digest "$commit" --deny-self-hosted-runners
```

Check the OpenPGP signing subkey against an independently trusted fingerprint. The [publisher](../.github/release.py) pins the Elide release asset signing subkey and the shared Sigstore workflow identity. The downloaded certificate alone cannot establish trust.

```sh
(
  set -eu
  export GNUPGHOME="$(mktemp -d)"
  trap 'rm -rf -- "$GNUPGHOME"' EXIT
  gpg --batch --import release-key.asc
  for file in rhun.exe SHA256SUMS release.json; do
    gpg --batch --status-fd=1 --verify "$file.asc" "$file" > "$GNUPGHOME/status"
    grep -F '[GNUPG:] VALIDSIG 82F3BA0161EDF78363D1536221359F95B8A56EE3 ' "$GNUPGHOME/status"
    cosign verify-blob "$file" --bundle "$file.sigstore.json" \
      --certificate-identity 'https://github.com/elide-dev/build-infra/.github/workflows/sign-release-assets.yml@b92090c2407487ab5571c1bf8a6e4993fa4efb12' \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      --certificate-github-workflow-repository "$repo" \
      --certificate-github-workflow-sha "$commit"
  done
  shasum -a 256 -c SHA256SUMS
  jq -e --arg version "$version" --arg commit "$commit" \
    --arg digest "$(shasum -a 256 rhun.exe | cut -d' ' -f1)" \
    '.version == $version and .commit == $commit and .sha256 == $digest' release.json
)
```

On macOS and Linux, downloads can lose their executable bit. After verification, run both commands, even when launching through `sh`.

```sh
chmod +x rhun.exe
sh ./rhun.exe --help
```

On Windows, run `.\rhun.exe --help` directly. You can discard the builder after packaging and verifying the product installer.

## Maintainer workflow

1. Use conventional commits for changes that should appear in the release notes. [PRs](../.github/workflows/on.pr.yml) and [pushes to main](../.github/workflows/on.push.yml) run the same [verification jobs](../.github/workflows/job.verify.yml). A Mac compiles the unsigned Universal 2 template. Linux x86-64 verifies its SHA-256, embeds it in the portable builder and builds the example. Every native test uses the same files and compares the builder digest. The matrix covers Linux and macOS on x86-64 and arm64, plus Windows x64. Both Mac jobs test [native packaging](macos.md) using local ad hoc signatures. Publisher credentials stay out of CI.
2. After verification on protected `main`, the shared Release Please workflow opens or updates a release PR. Review the changelog, manifest and version file. Merge the release PR only after every matrix job passes. The merge triggers a fresh build and verification of the exact commit that will ship.
3. Release Please signs an annotated tag and creates a draft. [Publication](../.github/workflows/job.publish.yml) checks GitHub's tag verification and the commit, stages just the tested builder, `release.json` and `SHA256SUMS`, and creates GitHub attestations. The shared signer returns OpenPGP signatures, Sigstore bundles and the public certificate. CI verifies both signatures and compares all uploaded digests before publishing.
4. If publication stops after signing the tag, inspect the failed job and draft. To resume at the **same** main commit, run `gh workflow run on.push.yml --ref main -f resume=0.10` with the appropriate two-part version. Existing draft files must match. A different commit or an existing public version tag stops publication.

The download URL, GitHub release title, release tag and signed metadata use **major.minor**. Release Please requires a patch component internally. Its manifest and signed tag use a zero patch, such as `release-please-0.10.0`. The short tag `0.10` identifies the same commit. The signed `release.json` binds the short version to that commit and the tested builder digest. Each ordinary release increments the minor number.

The [shared signer](https://github.com/elide-dev/build-infra/blob/b92090c2407487ab5571c1bf8a6e4993fa4efb12/actions/release-please/README.md) requires a protected default branch and an approved workflow revision. Update both workflow pins and the verifier together when rotating the signer. Keep cloud credentials and release keys out of the Rhun repository.
