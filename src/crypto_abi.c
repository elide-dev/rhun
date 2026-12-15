// Keep the layout and lifetime of opaque Mbed TLS contexts on the C side.
// Packet formats, key profiles and digest inputs are checked in Zig.
#include <mbedtls/pk.h>
#include <mbedtls/rsa.h>
#include <mbedtls/sha256.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <unistd.h>
#if defined(RHUN_MACOS) || defined(RHUN_HOST)
#include <zlib.h>
#else
#include <third_party/zlib/zlib.h>
#endif

typedef unsigned char Octet;
unsigned rhun_release_inflate(Octet *, unsigned, Octet *, unsigned);
typedef bool (*VerifyRange)(const void *, size_t, size_t);
bool rhun_verify_batch(const void *, size_t, VerifyRange);
bool rhun_sha256_parts(const Octet *const *, const size_t *, size_t, Octet *);
bool rhun_pk_sha256(const Octet *, size_t, const Octet *, size_t,
                    const Octet *);
bool rhun_pk_sha384(const Octet *, size_t, const Octet *, size_t,
                    const Octet *);
bool rhun_rsa_sha256(const Octet *, size_t, const Octet *, size_t,
                     const Octet *, const Octet *);

// The builder and stage both require one complete bounded zlib stream.
unsigned rhun_release_inflate(Octet *input, unsigned size, Octet *output,
                              unsigned capacity) {
  z_stream z = {.next_in = input, .avail_in = size,
                .next_out = output, .avail_out = capacity};
  if (inflateInit(&z) != Z_OK)
    return 0;
  bool ok = inflate(&z, Z_FINISH) == Z_STREAM_END && !z.avail_in;
  unsigned n = capacity - z.avail_out;
  return inflateEnd(&z) == Z_OK && ok ? n : 0;
}

bool rhun_sha256_parts(const Octet *const *parts, const size_t *lengths,
                       size_t count, Octet *digest) {
  mbedtls_sha256_context sha;
  mbedtls_sha256_init(&sha);
  int rc = mbedtls_sha256_starts(&sha, 0);
  for (size_t i = 0; !rc && i < count; ++i)
    rc = mbedtls_sha256_update(&sha, parts[i], lengths[i]);
  if (!rc)
    rc = mbedtls_sha256_finish(&sha, digest);
  mbedtls_sha256_free(&sha);
  return !rc;
}

static bool verify_pk(const Octet *key, size_t key_size, const Octet *signature,
                      size_t sig_size, const Octet *digest, mbedtls_md_type_t md,
                      size_t digest_size) {
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  bool ok = !mbedtls_pk_parse_public_key(&pk, key, key_size) &&
            !mbedtls_pk_verify(&pk, md, digest, digest_size, signature,
                               sig_size);
  mbedtls_pk_free(&pk);
  return ok;
}

bool rhun_pk_sha256(const Octet *key, size_t key_size, const Octet *signature,
                    size_t sig_size, const Octet *digest) {
  return verify_pk(key, key_size, signature, sig_size, digest, MBEDTLS_MD_SHA256, 32);
}

bool rhun_pk_sha384(const Octet *key, size_t key_size, const Octet *signature,
                    size_t sig_size, const Octet *digest) {
  return verify_pk(key, key_size, signature, sig_size, digest, MBEDTLS_MD_SHA384, 48);
}

// Build signatures are independent. Each call owns its Mbed TLS contexts.
// Keep the slices and their results alive until all started threads join.
struct ProofBatch {
  const void *items;
  VerifyRange verify;
  size_t begin, end;
  bool ok;
};

static void *verify_batch(void *arg) {
  struct ProofBatch *batch = arg;
  batch->ok = batch->verify(batch->items, batch->begin, batch->end);
  return NULL;
}

bool rhun_verify_batch(const void *items, size_t count, VerifyRange verify) {
  enum { MAX_HELPERS = 7 };
  struct ProofBatch batches[MAX_HELPERS];
  pthread_t threads[MAX_HELPERS];
  long cores = sysconf(_SC_NPROCESSORS_ONLN);
  size_t helpers = 0;
  while (helpers < MAX_HELPERS && (long)helpers + 1 < cores &&
         2 * (helpers + 2) <= count)
    ++helpers;

  size_t started = 0, begin = 0;
  for (; started < helpers; ++started) {
    size_t end = (started + 1) * count / (helpers + 1);
    batches[started] = (struct ProofBatch){items, verify, begin, end, false};
    if (pthread_create(&threads[started], NULL, verify_batch, &batches[started]))
      break;
    begin = end;
  }
  // A thread creation failure leaves its entire remaining range to the caller.
  bool ok = verify(items, begin, count);
  for (size_t i = 0; i < started; ++i) {
    if (pthread_join(threads[i], NULL))
      abort(); // Returning while another thread reads the descriptor is unsafe.
    if (!batches[i].ok)
      ok = false;
  }
  return ok;
}

bool rhun_rsa_sha256(const Octet *modulus, size_t width, const Octet *exponent,
                     size_t exponent_size, const Octet *signature,
                     const Octet *digest) {
  mbedtls_rsa_context rsa;
  mbedtls_rsa_init(&rsa);
  bool ok = !mbedtls_rsa_import_raw(&rsa, modulus, width, NULL, 0, NULL, 0,
                                    NULL, 0, exponent, exponent_size) &&
            !mbedtls_rsa_complete(&rsa) && !mbedtls_rsa_check_pubkey(&rsa) &&
            !mbedtls_rsa_pkcs1_verify(&rsa, MBEDTLS_MD_SHA256, 32, digest,
                                      signature);
  mbedtls_rsa_free(&rsa);
  return ok;
}
