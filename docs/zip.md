# Parallel ZIP extraction

Rhun assigns independent ZIP files to workers after checking the archive
archive digest and inventory. Use `--jobs 8` to request eight workers. A single
DEFLATE stream runs on one worker. Other workers can extract other entries.
Stored entries bypass decompression. All extracted files still require CRC-32.

Use `--trace` to see the selected implementations for the host. For example,
an Apple Silicon install can report the following line.

```text
ZIP block DEFLATE NEON | streaming zlib | CRC-32 PMULL+CRC32+EOR3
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

Workers start the largest members first. Each reuses a decoder and an
output buffer capped at the smaller of 192 MiB and its equal share of
384 MiB. At two jobs, a 192 MiB member fits. At sixteen, each worker
gets 24 MiB. Members exceeding the output cap or whose compressed input
exceeds that cap plus 1 MiB use streaming zlib in 64 KiB chunks. This also lets the installer continue
when it cannot allocate a block buffer. The selected CRC implementation
covers both paths, including the largest files.

Both paths require the exact compressed length, expanded length and CRC.
A decoder rejection fails the install without retrying a different codec.
The installer publishes the staged tree only after all workers finish.
The usual 30,000-entry and 8 GiB expansion limits still apply.

Run `python3 tests/fast_zip.py` after building Rhun for single-worker and
parallel extraction, dispatch checks, malformed streams and CRC failures.
The sanitizer suite exercises both block and streaming inputs as well.
