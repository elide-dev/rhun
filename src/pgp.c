// Narrow OpenPGP v4 profile for GnuPG binary detached RSA signatures.
// RFC 9580 sections 5.2 and 5.5. Only the pinned primary packet is trusted.
#include "seal.h"
#include <mbedtls/rsa.h>
#include <mbedtls/sha1.h>
#include <mbedtls/sha256.h>

static unsigned be16(const Byte *p) { return p[0] * 256u + p[1]; }
static void require(bool ok) {
  if (!ok)
    die("invalid or unsupported OpenPGP key/signature");
}

void public_key(Config *cfg, const Byte *p, size_t len) {
  require(len >= 12 && p[0] == 0x99);
  size_t n = 3 + be16(p + 1);
  require(n <= len && n <= sizeof cfg->key && n >= 16 && p[3] == 4 &&
          p[8] == 1);
  unsigned bits = be16(p + 9);
  require((bits == 2048 || bits == 3072 || bits == 4096) &&
          n == 11 + bits / 8 + 5 && (p[11] & 128) &&
          !memcmp(p + n - 5, "\0\021\1\0\1", 5));
  memcpy(cfg->key, p, n);
}

void check_signature(const Config *cfg, const Envelope *env) {
  Config parsed = {0};
  const Byte *key = cfg->key;
  public_key(&parsed, key, sizeof cfg->key);
  size_t width = be16(key + 9) / 8;
  Byte fingerprint[20];
  // SHA-1 is only the v4 issuer identifier. The full RSA key is pinned.
  require(!mbedtls_sha1(key, 3 + be16(key + 1), fingerprint));
  const Byte *sig = env->sig;
  require(env->s >= 26 && env->s <= MAX_SIG && sig[0] == 0x89 &&
          be16(sig + 1) + 3 == env->s && !memcmp(sig + 3, "\4\0\1\10", 4));
  size_t hashed = 6 + be16(sig + 7);
  require(3 + hashed + 16 < env->s);
  bool issuer = false, created = false;
  for (size_t i = 6; i < hashed;) {
    unsigned n = sig[3 + i++];
    require(n > 0 && n < 192 && n <= hashed - i);
    const Byte *p = sig + 3 + i;
    switch (*p) {
    case 33:
      require(!issuer && n == 22 && p[1] == 4 &&
              !memcmp(p + 2, fingerprint, 20));
      issuer = true;
      break;
    case 2:
      require(!created && n == 5);
      created = true;
      break;
    case 20:
      break; // noncritical, signed notation
    default:
      die("unsupported OpenPGP signature subpacket");
    }
    i += n;
  }
  const Byte *tail = sig + 3 + hashed;
  require(issuer && created && !memcmp(tail, "\0\12\11\20", 4) &&
          !memcmp(tail + 4, fingerprint + 12, 8));
  unsigned bits = be16(tail + 14), bytes = (bits + 7) / 8;
  require(bits && bytes <= width && env->s == 3 + hashed + 16 + bytes &&
          (tail[16] >> ((bits - 1) % 8)) == 1);
  Byte signature[512] = {0}, hash[32];
  memcpy(signature + sizeof signature - bytes, tail + 16, bytes);
  Byte trailer[] = {4, 255, 0, 0, hashed >> 8, hashed};
  mbedtls_sha256_context sha;
  mbedtls_sha256_init(&sha);
  bool ok = !mbedtls_sha256_starts(&sha, 0) &&
            !mbedtls_sha256_update(&sha, env->run, env->n) &&
            !mbedtls_sha256_update(&sha, sig + 3, hashed) &&
            !mbedtls_sha256_update(&sha, trailer, 6) &&
            !mbedtls_sha256_finish(&sha, hash) && !memcmp(hash, tail + 12, 2);
  mbedtls_sha256_free(&sha);
  require(ok);
  mbedtls_rsa_context rsa;
  mbedtls_rsa_init(&rsa);
  ok = !mbedtls_rsa_import_raw(&rsa, key + 11, width, NULL, 0, NULL, 0, NULL,
                               0, key + 13 + width, 3) &&
       !mbedtls_rsa_complete(&rsa) && !mbedtls_rsa_check_pubkey(&rsa) &&
       !mbedtls_rsa_pkcs1_verify(&rsa, MBEDTLS_MD_SHA256, 32, hash,
                                 signature + sizeof signature - width);
  mbedtls_rsa_free(&rsa);
  require(ok);
}
