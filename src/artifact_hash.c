// Hash the bytes consumed by the installer. Signature and provenance checks
// continue to use their own algorithms and contexts.
#include "artifact_hash.h"
#include <mbedtls/sha256.h>

// The official BLAKE3 dispatcher checks CPUID and XCR0 before calling any
// x86 SIMD kernel. Its feature cache is shared by the four archive workers.
#define BLAKE3_ATOMICS 1
#ifndef RHUN_HASH_PORTABLE
#define RHUN_HASH_PORTABLE 0
#endif
#if RHUN_HASH_PORTABLE
#define BLAKE3_NO_AVX512
#define BLAKE3_NO_AVX2
#define BLAKE3_NO_SSE41
#define BLAKE3_NO_SSE2
#define BLAKE3_USE_NEON 0
#endif
#include <blake3_dispatch.c>
#include <blake3_portable.c>
#if BLAKE3_USE_NEON
#include <blake3_neon.c>
#endif
#include <blake3.c>

// Only the block transform may use the optional SHA instructions. Leave
// dispatch, buffering, padding and the unsupported-CPU path at baseline.
#if defined(__x86_64__)
#define SHA_NAME "SHA-NI"
#define sha_blocks sha256_process_x86
__attribute__((target("sha,ssse3,sse4.1")))
void sha_blocks(uint32_t state[8], const uint8_t data[], uint32_t length);
#include <sha/sha256-x86.c>
static bool has_sha(void) {
  uint32_t regs[4];
  cpuid(regs, 0);
  if (regs[0] < 7 || (get_cpu_features() & (SSSE3 | SSE41)) != (SSSE3 | SSE41))
    return false;
  cpuidex(regs, 7, 0);
  return (regs[1] & (1u << 29)) != 0;
}
#elif defined(__aarch64__)
#define SHA_NAME "ARM SHA2"
#define sha_blocks sha256_process_arm
#ifdef __clang__
__attribute__((target("sha2")))
#else
__attribute__((target("+crypto")))
#endif
void sha_blocks(uint32_t state[8], const uint8_t data[], uint32_t length);
#include <sha256-arm.c>
#if defined(__APPLE__)
#include <sys/sysctl.h>
static bool has_sha(void) {
  int supported = 0;
  size_t size = sizeof supported;
  return !sysctlbyname("hw.optional.arm.FEAT_SHA256", &supported, &size, NULL,
                       0) && supported;
}
#else
#include <sys/auxv.h>
#ifdef __COSMOPOLITAN__
#include <libc/sysv/consts/hwcap.h>
#else
#include <asm/hwcap.h>
#endif
static bool has_sha(void) {
  // The bundled Apple silicon APE loader translates sysctls to Linux HWCAP.
  return (getauxval(AT_HWCAP) & HWCAP_SHA2) != 0;
}
#endif
#endif

static bool accelerated(void) { return !RHUN_HASH_PORTABLE && has_sha(); }

const char *artifact_backend(bool blake3) {
  if (!blake3)
    return accelerated() ? SHA_NAME : "mbedTLS";
  switch (blake3_simd_degree()) {
  case 16:
    return "AVX-512";
  case 8:
    return "AVX2";
  case 4:
#if BLAKE3_USE_NEON
    return "NEON";
#elif defined(IS_X86)
    return (get_cpu_features() & SSE41) ? "SSE4.1" : "SSE2";
#endif
  default:
    return "portable";
  }
}

typedef struct {
  union {
    blake3_hasher b3;
    mbedtls_sha256_context sha;
  };
  bool active, blake3, hardware;
} Hash;

// Four archive digests and a dedicated foreground chunk digest.
enum { SLOTS = 5 };
static Hash slots[SLOTS];

bool artifact_init(unsigned slot, bool blake3) {
  if (slot >= SLOTS)
    return false;
  Hash *h = &slots[slot];
  h->blake3 = blake3;
  if (blake3) {
    blake3_hasher_init(&h->b3);
    h->active = true;
  } else {
    h->hardware = accelerated();
    mbedtls_sha256_init(&h->sha);
    h->active = mbedtls_sha256_starts(&h->sha, 0) == 0;
  }
  return h->active;
}

static bool update_sha(Hash *h, const uint8_t *data, size_t n) {
  mbedtls_sha256_context *ctx = &h->sha;
  if (h->hardware && n >= 64) {
    // The pinned Mbed TLS context counts bytes in two 32-bit words. Let
    // Mbed TLS complete any pending block, then transform whole blocks in
    // place and advance its count, leaving only the tail for buffering.
    uint32_t *total = ctx->MBEDTLS_PRIVATE(total);
    size_t fill = (64 - (total[0] & 63)) & 63;
    if (fill && mbedtls_sha256_update(ctx, data, fill))
      return false;
    data += fill;
    n -= fill;
    while (n >= 64) {
      uint32_t bytes = (n > UINT32_MAX ? UINT32_MAX : (uint32_t)n) & ~63u;
      sha_blocks(ctx->MBEDTLS_PRIVATE(state), data, bytes);
      total[0] += bytes;
      total[1] += total[0] < bytes;
      data += bytes;
      n -= bytes;
    }
  }
  return mbedtls_sha256_update(ctx, data, n) == 0;
}

bool artifact_update(unsigned slot, const uint8_t *data, size_t n) {
  if (slot >= SLOTS || !slots[slot].active || (!data && n))
    return false;
  if (!n)
    return true;
  Hash *h = &slots[slot];
  if (h->blake3)
    blake3_hasher_update(&h->b3, data, n);
  else
    h->active = update_sha(h, data, n);
  return h->active;
}

bool artifact_final(unsigned slot, uint8_t out[32]) {
  if (slot >= SLOTS || !slots[slot].active || !out)
    return false;
  Hash *h = &slots[slot];
  h->active = false;
  if (h->blake3) {
    blake3_hasher_finalize(&h->b3, out, BLAKE3_OUT_LEN);
    return true;
  }
  int rc = mbedtls_sha256_finish(&h->sha, out);
  mbedtls_sha256_free(&h->sha);
  return rc == 0;
}
