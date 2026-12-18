// Use the same decoder and runtime dispatch in the portable, Universal 2 and
// sanitizer builds. Include only DEFLATE, gzip and CRC from libdeflate.
#ifdef __COSMOPOLITAN__
#include <cosmo.h>
#undef forceinline
#endif

#if defined(__aarch64__) && defined(__COSMOPOLITAN__)
// Cosmopolitan supplies Linux and Apple Silicon hardware capabilities in
// the auxiliary vector. libdeflate's own ARM probe needs a native OS macro.
#include <libc/sysv/consts/hwcap.h>
#include <libc/sysv/consts/auxv.h>
#include <lib/arm/cpu_features.h>
static uint32_t ape_arm_features(void) {
  unsigned long caps = getauxval(AT_HWCAP);
  uint32_t features = 0;
  if (caps & HWCAP_CRC32) features |= ARM_CPU_FEATURE_CRC32;
  if (caps & HWCAP_PMULL) features |= ARM_CPU_FEATURE_PMULL;
  if (caps & HWCAP_SHA3) features |= ARM_CPU_FEATURE_SHA3;
  if (IsXnu()) features |= ARM_CPU_FEATURE_PREFER_PMULL;
  return features;
}
#define get_arm_cpu_features() ape_arm_features()
#undef HAVE_PREFER_PMULL
#define HAVE_PREFER_PMULL(features) ((features) & ARM_CPU_FEATURE_PREFER_PMULL)
#elif defined(__aarch64__)
#include <lib/arm/cpu_features.c>
#else
#include <lib/x86/cpu_features.c>
#ifdef __COSMOPOLITAN__
// Preserve libdeflate's Darwin exception for AVX-512 when one x86-64 binary
// runs across several kernels and __APPLE__ isn't a compile-time constant.
static uint32_t ape_x86_features(void) {
  uint32_t bits = get_x86_cpu_features();
  if (IsXnu())
    bits &= ~(X86_CPU_FEATURE_AVX512BW | X86_CPU_FEATURE_AVX512VL);
  return bits;
}
#define get_x86_cpu_features() ape_x86_features()
#endif
#endif
#include <lib/utils.c>
#include <lib/deflate_decompress.c>
#include <lib/crc32.c>
#include <lib/gzip_decompress.c>

// Report the same selectors used by the pinned library without issuing
// any instructions from optional implementations just to identify them.
const char *zip_decoder_name(void);
const char *zip_crc_name(void);

const char *zip_decoder_name(void) {
#ifdef deflate_decompress_neon
  return "NEON";
#elif defined(deflate_decompress_bmi2)
#ifdef arch_select_decompress_func
  if (arch_select_decompress_func() != deflate_decompress_bmi2)
    return "portable";
#endif
  return "BMI2+SSSE3";
#else
  return "portable";
#endif
}

const char *zip_crc_name(void) {
  crc32_func_t selected = arch_select_crc32_func();
#ifdef crc32_x86_vpclmulqdq_avx512_vl512
  if (selected == crc32_x86_vpclmulqdq_avx512_vl512)
    return "AVX-512 VPCLMULQDQ (512-bit)";
  if (selected == crc32_x86_vpclmulqdq_avx512_vl256)
    return "AVX-512 VPCLMULQDQ (256-bit)";
#endif
#ifdef crc32_x86_vpclmulqdq_avx2
  if (selected == crc32_x86_vpclmulqdq_avx2)
    return "AVX2 VPCLMULQDQ";
#endif
#ifdef crc32_x86_pclmulqdq
  if (selected == crc32_x86_pclmulqdq_avx)
    return "AVX PCLMULQDQ";
  if (selected == crc32_x86_pclmulqdq)
    return "SSE4.1 PCLMULQDQ";
#endif
#ifdef crc32_arm_pmullx12_crc_eor3
  if (selected == crc32_arm_pmullx12_crc_eor3)
    return "PMULL+CRC32+EOR3";
#endif
#ifdef crc32_arm_pmullx12_crc
  if (selected == crc32_arm_pmullx12_crc)
    return "PMULL+CRC32";
  if (selected == crc32_arm_crc_pmullcombine)
    return "CRC32+PMULL";
  if (selected == crc32_arm_pmullx4)
    return "PMULL";
  if (selected == crc32_arm_crc)
    return "CRC32";
#endif
  return "portable";
}
