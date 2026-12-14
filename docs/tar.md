# Compressed tar distributions

A descriptor can offer `txz` (XZ) and `tgz` (gzip) alongside `zip`. Give
each file its own row, compressed length and SHA-256. For example, this excerpt
describes Elide 1.7.0-rc.1 for Apple Silicon.

```text
macos arm64 base default txz 431393568 4ad87378183c67a71015c7e4524fda3950fc8a9151383e80346a0e9f6f064ef9 https://github.com/elide-dev/elide/releases/download/v1.7.0-rc.1/elide.macos-arm64.txz
contents 1726 1634747984 LICENSE.txt,README.txt,bin,conf,doc,include,lib,release
```

The installer selects the smallest compatible compressed row by default.
Use `--installer-format=txz`, `--installer-format=tgz` or
`--installer-format=zip` to request a specific format. With
`--archive FILE`, a matching filename suffix also helps select the row.
The archive must still match the declared length and digest. Run
`--list-files` to verify and inspect the archive before installation.

## Preparing an archive

Pack the installation tree from its root, for example with
`tar -C dist -cJf "$PWD/app.txz" .`. Rhun strips one leading `./` and skips
the root directory marker. The optional `contents` line counts files, links
and explicit directories. Expanded bytes include regular file sizes and
the byte lengths of symbolic link targets. Both counts exclude the root
marker, extended headers and tar padding.

* Supply one gzip or XZ stream with a complete tar end marker. XZ supports
  LZMA2 with a dictionary of up to 64 MiB, including the standard XZ
  compression presets. Concatenated streams and BCJ filters are unsupported.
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

Rhun verifies SHA-256 before decompression. It streams regular files into a
private staging tree, checks the completed inventory, and creates symbolic
links last. Both codecs are built into the installer. No system tar, xz or
gzip command is needed. The build uses the existing zlib and a
[digest-pinned XZ Embedded decoder](../scripts/xz.sh) (0BSD).
