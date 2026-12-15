# Compressed tar distributions

A descriptor can offer `tzst` (Zstandard), `txz` (XZ) and `tgz` (gzip) alongside `zip`. Give
each file its own row, compressed length and digest. For example, this excerpt
describes Elide 1.7.0-rc.1 for Apple Silicon.

```text
macos arm64 base default txz 431393568 4ad87378183c67a71015c7e4524fda3950fc8a9151383e80346a0e9f6f064ef9 https://github.com/elide-dev/elide/releases/download/v1.7.0-rc.1/elide.macos-arm64.txz
contents 1726 1634747984 LICENSE.txt,README.txt,bin,conf,doc,include,lib,release
```

The installer estimates download and extraction time for compatible rows. Among formats within 15% of the fastest estimate, Rhun prefers Zstandard, gzip, ZIP and then XZ. With eight or more workers, XZ moves ahead of gzip. On slower links XZ can still win outright. When expanded sizes are missing, the estimate uses the largest known size among compatible archives. Stored and compressed ZIPs share the same priority.
Use `--installer-format=tzst`, `--installer-format=txz`, `--installer-format=tgz`
or `--installer-format=zip` to request a specific format. With
`--archive FILE`, a matching filename suffix such as `.tar.zst`, `.tzst`,
`.tar.xz` or `.tar.gz` also helps select the row.
The archive must still match the declared length and digest. Run
`--list-files` to verify and inspect the archive before installation.

## Preparing an archive

Pack the installation tree from its root, for example with
`tar -C dist -cJf "$PWD/app.txz" .`. Rhun strips one leading `./` and skips
the root directory marker. The optional `contents` line counts files, links
and explicit directories. Expanded bytes include regular file sizes and
the byte lengths of symbolic link targets. Both counts exclude the root
marker, extended headers and tar padding.

* Compress one tar archive with a complete end marker. A Zstandard file
  may contain multiple frames, including skippable metadata. Each frame
  must decode without an external dictionary and use a window of at most
  64 MiB. Gzip files may contain multiple checksummed members.
* Supply one XZ stream. LZMA2 dictionaries up to 64 MiB are supported,
  including the standard XZ compression presets. Concatenated XZ streams
  and BCJ filters are unsupported.
* Use ustar headers, GNU long names and links, or per-file POSIX pax
  `path` and `linkpath` records. Extended headers are limited to 4096 bytes.
  File sizes must fit the ordinary octal size field and be under 4 GiB.
  Sparse files, hard links, special devices and global headers are rejected.
* Use portable paths up to 512 bytes. Absolute paths, traversal, duplicate
  names and paths beneath a file or link are rejected. As with ZIP, relative
  symlinks must resolve within that archive's inventory and are unsupported
  on Windows.
* An archive can contain up to 30,000 entries and 8 GiB of expanded data.
  The whole decoded stream is capped at 8 GiB plus 64 MiB for metadata and
  padding.

## Parallel extraction

To let the installer decode several parts at once, compress the tar stream
into independent Zstandard frames or indexed XZ blocks. For example, a
publisher can run `tar -C dist -cf - . | xz -T2 --block-size=8MiB > app.txz`.
For Zstandard, `pzstd` can produce independent frames. A multithreaded
compressor can also produce a single frame, which decodes sequentially.

Rhun shares the `--jobs` budget with active downloads. A batch holds up to
64 MiB of Zstandard output or 384 MiB of XZ output across all workers.
The XZ limit fits two of Elide’s 192 MiB blocks. These limits cover decoded
batches only. The installer also maps the compressed archive and keeps a
file inventory. The tar reader receives the results in archive order.

Use `--jobs 1` to stream sequentially with lower memory use. Single frames,
single XZ blocks, streams with XZ blocks larger than 192 MiB and gzip members
also decode sequentially.

Rhun verifies the archive digest before decompression. It streams regular files into a
private staging tree, checks the completed inventory, and creates symbolic
links last. All three codecs are built into the installer. Users need no
system `tar`, `zstd`, `xz` or `gzip` command. The build uses zlib and pins
the [Zstandard decoder](../scripts/zstd.sh) and
[XZ Embedded](../scripts/xz.sh) by SHA-256.

Zstandard uses the upstream decoder's runtime BMI2 dispatch on supported
x86 builds. XZ uses the [same CPU-selected CRC-32](zip.md) as ZIP for
stream metadata and blocks with CRC-32 checks. CRC-64 and SHA-256 use
separate implementations. These checks preserve the archive's original
checksum method.

## Producing parallel Zstandard archives

Split the original tar byte stream every 16 MiB. Compress each piece as
an independent Zstandard frame with its content size (for example, pass
`--stream-size` with the exact input length when reading from stdin).
Concatenate the frames in input order, including the final short piece.
Tar headers and files may cross frame boundaries. Do not pad the pieces
or create separate tar archives.

This profile fits four full frames in Rhun’s 64 MiB decode budget. One
worker still decodes the same stream in order. Multithreaded compression
alone can produce a single frame and leave extraction serial.

### Overlap transfer with extraction

Run `python3 scripts/zstd_prefix.py app.tzst` on the trusted release file
with libzstd installed. Insert its output immediately below the distribution
row before signing the descriptor. A single frame needs no additional row.
Older builders cannot parse the new directive.

```text
prefix-sha256 COMPRESSED_BYTE_COUNT LOWERCASE_SHA256
```

The offset ends a complete frame near the middle of the compressed file.
The hash covers exactly those first bytes. For a signed base-only installation
with `--strict-ci`, JSONL events and at least two workers, one worker reads
the archive or makes one sequential GET. It hashes the prefix alongside the
whole archive. Only the authenticated prefix can enter the decoder while
the transfer continues. The same tar reader waits at that boundary for
the final length and digest checks, then consumes the suffix. Publication
still requires successful extraction and inventory checks. The extract
interval includes any wait for the suffix and may overlap read or download.

Other modes, overlays, unsigned installers and releases without this directive
continue to verify the entire archive before starting extraction.
