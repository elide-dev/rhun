# Verify a signed installer before launch

A publisher can regenerate an installer without changing the product tag.
For example, two installers for the same Elide version can contain different
Rhun runtimes. A **stage** is the portable executable at the beginning of
the installer, including both CPU slices and their publisher key slots.

Start with an [independently verified builder](releases.md) and the publisher's
binary OpenPGP public key from a trusted source. Keep both outside the
installer download directory. Rhun never downloads another verifier or
reads a trust policy from the installer.

## Choose trusted stages

With no policy option, `--verify`, `--run` and `--run-stdin` require the
exact signed stage embedded in your builder. The following example accepts
only the two published stages 0.7 and 0.8, even if the builder is newer.

```sh
sh ./rhun.exe --verify publisher.gpg setup.exe --trusted-stages 0.7,0.8 --json
sh ./rhun.exe --run publisher.gpg setup.exe --trusted-stages 0.7,0.8 -- --plan --json
```

On Windows invoke `rhun.exe` directly. To read a binary stream, supply
the raw installer bytes on standard input. For example, in a POSIX shell
you can require at least stage 0.8 with the following command.

```sh
sh ./rhun.exe --run-stdin publisher.gpg --min-stage 0.8 -- --plan --json < setup.exe
```

* `--trusted-stages` takes a comma-separated set. Use a stage version,
  `current` for the embedded stage, or `sha256:` followed by a lowercase
  **template** digest from the builder's catalog. A digest can only select
  an existing record. The set replaces the default.
* `--min-stage` takes one known version or `current`. It enables that stage
  and later records in this builder's catalog. Upgrading the builder can
  expand the set. Use explicit digests when policy must stay fixed.
* Use at most one policy. Unknown identifiers, duplicates and empty entries
  fail closed. To revoke a stage immediately, omit it from the explicit set
  and pin the updated policy. A builder with a removed record rejects its
  old version and digest. Offline copies cannot learn about new revocations.

Every invocation verifies the publisher key in both slots, the whole
stage, the signed descriptor's personalized stage hash, its OpenPGP
signature and the complete canonical ZIP envelope. A bad signature ends
verification. The builder never retries with another stage. Trust decisions
ignore unauthenticated version hints, file names and product tags.

## Read verified metadata

`sh ./rhun.exe --stage-manifest` prints the trusted builder's catalog as
JSON with `v: 1` and a `stages` array. Save this output alongside the builder
digest from the signed release checksums. A successful `--verify ... --json`
returns `v: 1`, the matching record as `stage` and `stage_sha256` for this
publisher's executable. Check the exit status before using stdout.

| Record field | Meaning |
| --- | --- |
| `stage_version` | Runtime generation. The embedded generation is 0.11, including custom builds. |
| `stage_bytes` | Length of the executable prefix before `elide.run`. |
| `key_offsets` | Byte offsets of the two 608-byte key slots. |
| `template_sha256` | SHA-256 of the original signed-stage template with both slots unpersonalized. |
| `builder_sha256` | SHA-256 of the published historical builder. The current builder uses `null` and its independent release pin. |
| `capabilities` | Supported installer features, including digest algorithms, CI controls and archive readers. |
| `event_schemas` | Supported JSONL event versions. An empty list means no event stream. |

The [pinned catalog](../src/trust.zig) records the following released templates.

| Stage | Prefix bytes | Template SHA-256 | Event versions |
| --- | ---: | --- | --- |
| 0.7 | 4,686,047 | `d0d72e4c0c1704e6bbd3e1a13b90de8386dbcc88eb2f4eb3adab715a963241af` | None |
| 0.8 | 5,293,769 | `bf5ce5838220004754d6a5440d09eda7085a59ca6edb7135e597bb1537ab3414` | 1 |
| 0.9 | 5,670,113 | `d52eabf93a5a0d581b17c05255592d85d8b3518b3377a514bd2d116bc6c2cfcc` | 1, 2 |
| 0.10 | 5,691,644 | `3ea20e1a10d23db9c7ffc0a2604954b9247d8f6c83acb527d011c83d8ae8248c` | 1, 2 |

Each personalized slot contains a 40-byte NUL-padded stamp, the 8-byte
little-endian stage length and a 560-byte NUL-padded public key packet.
Rhun checks all 608 bytes in both slots before hashing historical templates
with only the length and key bytes reset to zero. It compares the embedded
stage byte for byte. The signed `stage_sha256` always covers the original
personalized bytes. A template pin can therefore serve many publishers
without relaxing key checks.

## Run the verified bytes

Pass installer arguments after `--`. Both run commands repeat verification
on the input they actually use. Calling `--verify` separately is optional.
Avoid launching a previously checked pathname yourself, since another
process could replace the file between commands.

By default the authenticated installer runs with its own feature set.
Rhun rejects newer CI policy flags on historical stages before launching
them. Stages 0.7 and 0.8 cannot pin components. On those stages combining `--install-digest`
with `--with-NAME` requires current policy and a
[pin for every component](guide.md#pin-the-base-and-components).
To apply the builder's current checks to an older signed portable
release, explicitly request `--current-policy` and pass `--strict-ci` to
the installer.

```sh
sh ./rhun.exe --run publisher.gpg setup.exe --trusted-stages 0.7,0.8,0.9,0.10,current \
  --current-policy -- --strict-ci --plan --json \
  --expect-release=elide-dev/elide@v1.6.4 --release-bundle release-bundle.json
```

This mode uses the builder's installer in process with the authenticated
descriptor. It neither runs the older executable nor writes a launcher.
The selected trust policy, publisher signature and stage checks still
apply. The historical record describes the original stage. Look up the
embedded stage in the catalog for the builder's current capabilities.
See the [guide](guide.md) for strict CI and the [event schemas](events.md)
for streaming progress.

For a normal launch, Linux uses an anonymous [sealed file](https://man7.org/linux/man-pages/man2/F_ADD_SEALS.2const.html)
when supported. The builder checks the sealed contents against the verified
bytes and launches through the inherited descriptor. On macOS, Windows
and Linux without this facility, the loader needs a named executable.
Rhun writes a verified snapshot in a private temporary directory, waits
for the child and removes the snapshot on exit, including handled
cancellation. It never reopens the original input path. Use a trusted
temporary directory and loader environment. Abrupt termination can leave a
temporary directory behind. The child controls its own output and exit
status. Verification errors happen before the installer's event stream
starts.
