// Decoder-only zlib-ng. Both targets guarantee their baseline SIMD ISA.
// Share the hardware-dispatched CRC with libdeflate instead of probing twice.
#define DISABLE_RUNTIME_CPU_DETECTION
#define HAVE_BUILTIN_CTZLL
#define HAVE_BUILTIN_CTZ
#define HAVE_BUILTIN_EXPECT
#define HAVE_BUILTIN_BSWAP32
#define HAVE_BUILTIN_BSWAP64
#define HAVE_ATTRIBUTE_ALIGNED
#define HAVE_STDDEF_H
#define HAVE_STDINT_H
#define HAVE_UNISTD_H
#define HAVE_ALIGNED_ALLOC
#define WITH_OPTIM
#define UNALIGNED_OK
#define UNALIGNED64_OK
#define NO_GZCOMPRESS
#define WITHOUT_CHORBA
#include "zbuild.h"
#include "functable.h"
#include "arch/generic/adler32_c.c"
#include "arch/generic/adler32_fold_c.c"
#undef native_crc32
uint32_t libdeflate_crc32(uint32_t, const void *, size_t);
#define native_crc32 libdeflate_crc32
#include "arch/generic/crc32_fold_c.c"
#include "crc32.c"
#include "adler32.c"
#include "zutil.c"
#include "inftrees.c"
#ifdef __aarch64__
#define ARM_NEON
#define ARM_NEON_HASLD4
#include "arch/arm/chunkset_neon.c"
#undef native_chunkmemset_safe
#undef native_inflate_fast
#define native_inflate_fast inflate_fast_neon
#define native_chunkmemset_safe chunkmemset_safe_neon
#else
#define X86_SSE2
#include "arch/x86/chunkset_sse2.c"
#undef native_chunkmemset_safe
#undef native_inflate_fast
#define native_inflate_fast inflate_fast_sse2
#define native_chunkmemset_safe chunkmemset_safe_sse2
#endif
#include "inflate.c"
