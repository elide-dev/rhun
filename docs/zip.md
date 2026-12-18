# Parallel ZIP extraction

Rhun checks the archive digest and inventory before assigning regular files
to workers. Use `--jobs 2` to allow up to two workers. Rhun starts at most
one worker per regular file and skips workers for empty directory trees. A single
DEFLATE stream runs on one worker. Other workers can extract other entries.
Stored entries bypass decompression. All extracted files still require CRC-32.

Use `--trace` to see the selected implementations for the host. For example,
an Apple Silicon install can report the following line.

```text
ZIP block DEFLATE NEON | streaming zlib-ng NEON | CRC-32 PMULL+CRC32+EOR3
```

The installer embeds a [pinned libdeflate 1.27 decoder](../scripts/deflate.sh).
The block decoder and CRC select instructions independently. These choices
also apply when the installed product itself targets a baseline CPU.

| Host | Block DEFLATE | CRC-32 |
| --- | --- | --- |
| x86-64 | BMI2 with BMI, LZCNT and SSSE3 when available | AVX-512 or AVX2 with VPCLMULQDQ, then PCLMULQDQ with AVX or SSE4.1, then portable code |
| ARM64 | NEON | Hardware CRC32, PMULL or both, with EOR3 where selected |

The [x86 selector](https://github.com/ebiggers/libdeflate/blob/v1.27/lib/x86/cpu_features.c)
checks CPU flags and OS support for vector register state. The
[CRC implementation](https://github.com/ebiggers/libdeflate/blob/v1.27/lib/x86/crc32_impl.h)
uses 512-bit vectors on eligible CPUs and 256-bit vectors on some earlier
Intel models to avoid frequency drops. Darwin skips AVX-512. The
[portable ARM64 build](../src/fast_zip.c) reads hardware capabilities
from the kernel or the Apple Silicon loader. No SIMD extension beyond
the target ABI is required.

## Memory and rejection limits

ZIP names point directly into the archive. Rhun builds each destination
path in a temporary buffer when needed. A sorted index lets Rhun check for
conflicts, look up link targets and create shared directories while preserving
archive order for `--list-files`.

Rhun automatically budgets 1/32 of physical memory for ZIP block output
buffers, rounded down to whole MiB and capped at 384 MiB. On Linux it also
checks cgroup v2 and v1 hard memory limits at the standard mounts under
`/sys/fs/cgroup`, including visible parent groups. The lowest detected limit
wins. A 512 MiB container gets 16 MiB and a 1 GiB runner gets 32 MiB.
If no memory size is available, Rhun falls back to 384 MiB.

No CI configuration is needed. Use `--trace` to see the decision, for example
`ZIP block buffer budget 32 MiB (cgroup)`. The archive, inventory and decoder
state use additional memory.

To override detection, set `RHUN_ZIP_BUFFER_MIB` to a whole number from 0
to 384. Larger values are capped at 384 and invalid values use detection.
Zero streams every DEFLATE entry, which can take more CPU time.

Rhun divides the budget equally across the requested jobs and caps each
worker at 192 MiB. A single worker processes files in archive order.
Multiple workers start the largest members first.

Each worker reuses a decoder and an output buffer. Members exceeding the
output cap or whose compressed input exceeds that cap plus 1 MiB use
64 KiB streaming buffers. The portable installer uses
[zlib-ng 2.3.3](../scripts/zlib-ng.sh) with NEON on ARM64 and SSE2 on
x86-64. The native macOS installer uses Apple’s zlib. Rhun also streams
if a block allocation fails. Both paths use the selected CRC implementation. Stored and block-decoded
files use the same CRC and write loop, processing up to 1 MiB at a time.

Both paths require the exact compressed length, expanded length and CRC.
A decoder rejection fails the install without retrying a different codec.
The installer publishes the staged tree only after all workers finish.
The usual 30,000-entry and 8 GiB expansion limits still apply.

Run `python3 tests/fast_zip.py` after building Rhun for single-worker and
parallel extraction, dispatch checks, malformed streams and CRC failures.
The sanitizer suite exercises both block and streaming inputs as well.
