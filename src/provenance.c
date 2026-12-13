#include "provenance.h"
#include <mbedtls/base64.h>
#include <mbedtls/pk.h>
#include <mbedtls/sha256.h>

// Upstream certificate identity, timestamps and transparency are verified by
// the release author. Pin the two sets of verified leaf keys in the signed
// descriptor and recheck their original signatures offline on every launch.
typedef unsigned char Octet;

static size_t decode(const char *s, Octet *out, size_t cap) {
  if (!s || !*s)
    return 0;
  size_t n = strlen(s), len, check;
  if (n % 4 || mbedtls_base64_decode(out, cap, &len, (const Octet *)s, n))
    return 0;
  Octet *encoded = malloc(n + 1);
  bool ok = encoded &&
            !mbedtls_base64_encode(encoded, n + 1, &check, out, len) &&
            check == n && !memcmp(encoded, s, n);
  free(encoded);
  return ok ? len : 0;
}

// Both profiles use P-256, uncompressed points, SHA-256 and DER signatures.
static bool signature(const char *key, const char *sig,
                      const Octet digest[32]) {
  static const Octet prefix[] = {0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a,
                                 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06,
                                 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03,
                                 0x01, 0x07, 0x03, 0x42, 0,    4};
  Octet spki[sizeof prefix + 64], der[72];
  size_t n = decode(sig, der, sizeof der);
  if (!n || decode(key, spki, sizeof spki) != sizeof spki ||
      memcmp(spki, prefix, sizeof prefix))
    return false;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  bool ok = !mbedtls_pk_parse_public_key(&pk, spki, sizeof spki) &&
            !mbedtls_pk_verify(&pk, MBEDTLS_MD_SHA256, digest, 32, der, n);
  mbedtls_pk_free(&pk);
  return ok;
}

static bool take(const char **p, const char *s) {
  size_t n = strlen(s);
  if (strncmp(*p, s, n))
    return false;
  *p += n;
  return true;
}

static const char names[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-";
static const char hex[] = "0123456789abcdef";
static const char digits[] = "0123456789";

static bool field(const char **p, const char *alphabet) {
  size_t n = strspn(*p, alphabet);
  *p += n;
  return n > 0;
}

// Accept only the compact, ordered GitHub v1 statement emitted by this
// workflow. Consume the entire document. Reject duplicate subject names,
// escapes, unknown fields and alternative spellings instead of searching
// untrusted JSON for a matching substring.
static bool statement(const Release *r, const char *p, const char *source,
                      const char *commit) {
  if (!take(&p, "{\"_type\":\"https://in-toto.io/Statement/v1\",\"subject\":["))
    return false;
  bool found[sizeof r->assets / sizeof r->assets[0]] = {0};
  char name[256] = {0}, previous[256] = {0};
  do {
    if (!take(&p, "{\"name\":\""))
      return false;
    size_t n = strspn(p, names);
    if (!n || n >= sizeof name)
      return false;
    memcpy(name, p, n);
    name[n] = 0;
    p += n;
    if (strcmp(previous, name) >= 0 ||
        !take(&p, "\",\"digest\":{\"sha256\":\"") || strspn(p, hex) != 64)
      return false;
    strcpy(previous, name);
    for (unsigned i = 0; i < r->count; ++i) {
      const Asset *a = &r->assets[i];
      const char *slash = strrchr(a->url, '/');
      if (slash && !strcmp(slash + 1, name)) {
        if (memcmp(a->sha, p, 64))
          return false;
        found[i] = true;
      }
    }
    p += 64;
    if (!take(&p, "\"}}"))
      return false;
  } while (take(&p, ","));
  for (unsigned i = 0; i < r->count; ++i)
    if (!found[i])
      return false;

  return take(&p, "],\"predicateType\":\"https://slsa.dev/provenance/v1\","
                  "\"predicate\":{\"buildDefinition\":{\"buildType\":"
                  "\"https://actions.github.io/buildtypes/workflow/v1\","
                  "\"externalParameters\":{\"workflow\":{\"ref\":\"refs/heads/"
                  "main\","
                  "\"repository\":\"https://github.com/") &&
         take(&p, source) && take(&p, "\",\"path\":\".github/workflows/") &&
         field(&p, names) &&
         take(&p,
              "\"}},\"internalParameters\":{\"github\":{\"event_name\":\"") &&
         field(&p, names) && take(&p, "\",\"repository_id\":\"") &&
         field(&p, digits) && take(&p, "\",\"repository_owner_id\":\"") &&
         field(&p, digits) &&
         take(&p,
              "\",\"runner_environment\":\"github-hosted\"}},"
              "\"resolvedDependencies\":[{\"uri\":\"git+https://github.com/") &&
         take(&p, source) &&
         take(&p, "@refs/heads/main\",\"digest\":{\"gitCommit\":\"") &&
         take(&p, commit) &&
         take(&p, "\"}}]},\"runDetails\":{\"builder\":{\"id\":\"https://"
                  "github.com/") &&
         take(&p, source) && take(&p, "/.github/workflows/") &&
         field(&p, names) &&
         take(&p, "@refs/heads/main\"},\"metadata\":{\"invocationId\":"
                  "\"https://github.com/") &&
         take(&p, source) && take(&p, "/actions/runs/") && field(&p, digits) &&
         take(&p, "/attempts/") && field(&p, digits) && take(&p, "\"}}}}") &&
         !*p;
}

// DSSE pre-authentication encoding signs the original bytes and their media
// type. The terminating NUL used by the parser is never part of the digest.
static bool publication(const Release *r, const char *source,
                        const char *commit, const char *key, const char *sig,
                        const char *payload) {
  static const char type[] = "application/vnd.in-toto+json";
  Octet digest[32], *bytes = malloc(SLOT + 1);
  if (!bytes)
    return false;
  size_t n = decode(payload, bytes, SLOT);
  bytes[n] = 0;
  char prefix[96];
  int len = snprintf(prefix, sizeof prefix, "DSSEv1 %zu %s %zu ",
                     sizeof type - 1, type, n);
  mbedtls_sha256_context hash;
  mbedtls_sha256_init(&hash);
  bool ok = n && !memchr(bytes, 0, n) && len > 0 &&
            (size_t)len < sizeof prefix && !mbedtls_sha256_starts(&hash, 0) &&
            !mbedtls_sha256_update(&hash, (const Octet *)prefix, len) &&
            !mbedtls_sha256_update(&hash, bytes, n) &&
            !mbedtls_sha256_finish(&hash, digest) &&
            signature(key, sig, digest) &&
            statement(r, (const char *)bytes, source, commit);
  mbedtls_sha256_free(&hash);
  free(bytes);
  return ok;
}

bool verify_provenance(Release *r) {
  char *fields = r->proof;
  if (!fields || strcmp(strsep(&fields, " "), "@github-v1"))
    return false;
  size_t n = strlen(fields ? fields : "");
  if (n && fields[n - 1] == '\r')
    fields[n - 1] = 0;
  const char *source = strsep(&fields, " ");
  const char *commit = strsep(&fields, " ");
  const char *p = source;
  if (!source || strlen(source) >= sizeof r->source || !field(&p, names) ||
      !take(&p, "/") || !field(&p, names) || *p || !commit ||
      strlen(commit) != 40 || strspn(commit, hex) != 40)
    return false;
  const char *key = strsep(&fields, " ");
  const char *sig = strsep(&fields, " ");
  const char *payload = strsep(&fields, " ");
  if (!publication(r, source, commit, key, sig, payload))
    return false;
  for (unsigned i = 0; i < r->count; ++i) {
    const char *sha = r->assets[i].sha;
    Octet digest[32];
    for (unsigned j = 0; j < sizeof digest; ++j) {
      int hi = strchr(hex, sha[2 * j]) - hex,
          lo = strchr(hex, sha[2 * j + 1]) - hex;
      digest[j] = hi * 16 + lo;
    }
    key = strsep(&fields, " ");
    sig = strsep(&fields, " ");
    if (!signature(key, sig, digest))
      return false;
  }
  if (fields)
    return false;
  strcpy(r->source, source);
  strcpy(r->commit, commit);
  return true;
}
