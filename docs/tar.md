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
Rhun further limits XZ batches to one eighth of detected memory using
the [same host and cgroup signals as ZIP](zip.md), independently of the ZIP
override. A 512 MiB runner gets a 64 MiB XZ batch. Each block must fit in
half the batch or Rhun streams the entire archive. Small frames and blocks
can share a worker group up to 16 items and 2 MiB, with one Zstandard
context per active Zstandard worker. These limits cover decoded batches only. The installer also maps the compressed archive and keeps a
file inventory. The tar reader receives the results in archive order.
Streaming decoders share one 256 KiB output buffer per installer.

Use `--jobs 1` to stream Zstandard and XZ sequentially with lower memory use.
Single frames and single XZ blocks also decode sequentially.

For gzip, Rhun tries [libdeflate](../scripts/deflate.sh) for a single member
with at most 32 MiB of output and 33 MiB of input. The output budget also
respects one thirty-second of detected memory. The trailer size is only a
hint. Rhun checks the CRC, output length and consumed input before using the
result. Larger archives, concatenated members and headers with a CRC use
streaming inflate. The portable installer embeds [zlib-ng](../scripts/zlib-ng.sh)
and the native macOS installer uses Apple’s zlib.

By default Rhun verifies the archive digest before decompression. It streams regular files into a
private staging tree, checks the completed inventory, and creates symbolic
links last. All three codecs are built into the installer. Users need no
system `tar`, `zstd`, `xz` or `gzip` command. The build pins
the [Zstandard decoder](../scripts/zstd.sh) and
[XZ Embedded](../scripts/xz.sh) by SHA-256.

Zstandard uses the upstream decoder's runtime BMI2 dispatch on supported
x86 builds. XZ uses the [same CPU-selected CRC-32](zip.md) as ZIP for
stream metadata and blocks with CRC-32 checks. CRC-64 processes eight bytes per iteration.
SHA-256 uses XZ Embedded’s implementation. These checks preserve the archive's original
checksum method.

## A two-worker Zstandard profile

Use the same producer for a complete bundle and for each component tar.
The [producer](../scripts/zstd_frames.py) compresses independent 32 MiB
slices at level 19, with checksums and declared content sizes. It runs up to
four compressors and writes their results in input order. Two full frames
fit the 64 MiB decode batch. The final frame can be short. One worker or
an unpaired final frame uses the streaming decoder.

```sh
tar -C dist -cf app.tar .
python3 scripts/zstd_frames.py app.tar > app.tzst
zstd -qdc app.tzst | cmp - app.tar
```

On the Linux AMD64 Elide 1.7.0-rc.1 tar (1,746,176,000 bytes), Zstandard
1.5.7 produced 497,773,216 bytes with `-T0 -19 --long=26` and 511,096,059
bytes with 53 independent frames (+2.7%). The short frame held 1,345,536
bytes. Three local Rhun 0.10 runs per configuration on macOS arm64 gave
median two-worker JSONL extraction times of 6.53 s and 1.75 s respectively.
The framed archive took 2.48 s with one worker. These measurements include
filesystem writes on a shared development host. Measure on the target runner
and network before enabling this profile across releases.

## Overlap authenticated transfer and extraction

For signed installers, append one optional `chunks-sha256` line after a
`tzst` distribution row. Generate it from the final compressed file before
signing. Keep the normal size and whole-file digest in the distribution row.

```sh
python3 - app.tzst <<'PY'
import hashlib, sys
with open(sys.argv[1], "rb") as archive:
    print("chunks-sha256", *(hashlib.sha256(chunk).hexdigest()
          for chunk in iter(lambda: archive.read(4 << 20), b"")))
PY
```

Supply one lowercase SHA-256 per consecutive 4 MiB of compressed bytes,
including the short tail, separated by single spaces. The table counts
toward the descriptor byte limit. Chunk boundaries can cross frames.

A signed foreground install with at least two available jobs and multiple
chunks uses one ordered GET or local read and one streaming Zstandard
decoder. Only matching chunks become visible to that decoder. It can see
at most two new chunks per refill. The compressed file still uses the normal
payload mapping. This mode trades parallel ranges and frame batches for
overlap. Unsigned builds, inventory checks, prefetched components, single
jobs and rows without a table use whole-file verification before decoding.

Extraction writes into a private tree. The exact length, EOF, whole-file
digest and complete inventory must all pass before cache insertion, overlay
or publication. A failed chunk stops the transfer. All workers join before
cleanup. See [events](events.md) for overlapping durations.
