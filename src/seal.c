#include "seal.h"
#include "provenance.h"
#include <libc/zip.h>
#include <mbedtls/sha256.h>
#ifdef RHUN_MACOS
#include <zlib.h>
#else
#include <third_party/zlib/zlib.h>
#endif

#define PREFIX "# rhun-v1 stage-sha256="
#define HEADER (sizeof(PREFIX) - 1 + 64 + 1)
static void check(bool ok) {
  if (!ok)
    die("installer integrity check failed");
}

static void header(Byte *dst, const Byte *stage, const Config *cfg) {
  Byte hash[32];
  check(!mbedtls_sha256(stage, cfg->length, hash, 0));
  memcpy(dst, PREFIX, sizeof(PREFIX) - 1);
  for (int i = 0; i < 32; i++)
    snprintf((char *)dst + sizeof(PREFIX) - 1 + 2 * i, 3, "%02x", hash[i]);
  dst[HEADER - 1] = '\n';
}
void prepare(const Byte *stage, const Config *cfg, Envelope *e, const Byte *raw,
             size_t n) {
  check(n && n < SLOT - HEADER);
  header(e->run, stage, cfg);
  memcpy(e->run + HEADER, raw, n);
  e->n = HEADER + n;
}
void parse_checked(char *text, Release *r) {
  if (!parse(text, r))
    die("invalid release descriptor");
  if (r->proof) {
    if (!verify_provenance(r))
      die("invalid build signature or GitHub provenance");
    r->proof = NULL;
    r->attested = true;
  }
}
void validate(const Byte *stage, const Config *cfg, const Envelope *e,
              Release *r) {
  Byte expected[HEADER];
  header(expected, stage, cfg);
  check(e->n > HEADER && e->n < SLOT && !memcmp(e->run, expected, HEADER) &&
        !memchr(e->run, 0, e->n));
  bool signed_image = false;
#ifdef REQUIRE_SIGNATURE
  check_signature(cfg, e);
  signed_image = true;
#elif defined(BUILDER)
  if (cfg->key[0]) {
    check_signature(cfg, e);
    signed_image = true;
  }
#endif
  char text[SLOT] = {0};
  memcpy(text, e->run + HEADER, e->n - HEADER);
  parse_checked(text, r);
  // The unsigned stage has no signature verifier, even if its key slot
  // has been altered. Reject native releases at build and launch alike.
  if (!signed_image)
    for (unsigned i = 0; i < r->count; i++)
      if (native_asset(&r->assets[i]))
        die("native installers require a signed descriptor");
}

static void put16(Byte *p, unsigned v) {
  p[0] = v;
  p[1] = v >> 8;
}
static void put32(Byte *p, unsigned v) {
  put16(p, v);
  put16(p + 2, v >> 16);
}
static const char *names[] = {"elide.run", "elide.run.sig"};

// Keep the original APE byte-for-byte, including its ZIP directory. Append
// stored members and a replacement directory indexing old and new members.
Byte *package(const Byte *stage, const Config *cfg, const Envelope *e,
              size_t *size) {
  size_t base = cfg->length;
  check(base >= 22 && base < MAX_IMAGE);
  const Byte *end = stage + base - 22;
  size_t old = ZIP_CDIR_SIZE(end);
  check(!memcmp(end, "PK\005\006", 4) &&
        old + ZIP_CDIR_OFFSET(end) == base - 22);
  unsigned count = e->s ? 2 : 1;
  size_t dir = base + e->n + 30 + strlen(names[0]);
  if (e->s)
    dir += e->s + 30 + strlen(names[1]);
  size_t len = dir + old + 22 + 46 + strlen(names[0]);
  if (e->s)
    len += 46 + strlen(names[1]);
  check(len <= MAX_IMAGE);
  Byte *out = calloc(1, len);
  check(out != NULL);
  memcpy(out, stage, base);
  memcpy(out + dir, end - old, old);
  Byte *l = out + base, *c = out + dir + old;
  for (unsigned i = 0; i < count; i++) {
    const Byte *data = i ? e->sig : e->run;
    size_t n = i ? e->s : e->n, k = strlen(names[i]);
    memcpy(l, "PK\003\004", 4);
    put16(l + 4, 20);
    put16(l + 12, 33);
    put32(l + 14, crc32(0, data, n));
    put32(l + 18, n);
    put32(l + 22, n);
    put16(l + 26, k);
    memcpy(l + 30, names[i], k);
    memcpy(l + 30 + k, data, n);
    memcpy(c, "PK\001\002", 4);
    put16(c + 4, 20);
    memcpy(c + 6, l + 4, 26);
    put32(c + 42, l - out);
    memcpy(c + 46, names[i], k);
    l += 30 + k + n;
    c += 46 + k;
  }
  memcpy(c, "PK\005\006", 4);
  put16(c + 8, ZIP_CDIR_RECORDS(end) + count);
  put16(c + 10, ZIP_CDIR_RECORDS(end) + count);
  put32(c + 12, c - out - dir);
  put32(c + 16, dir);
  *size = len;
  return out;
}

void inspect(const Byte *image, size_t len, const Config *cfg, Release *r) {
  Envelope e = {0};
  size_t off = cfg->length;
  check(off >= 22 && off < len && len <= MAX_IMAGE);
  unsigned count = cfg->key[0] ? 2 : 1;
  for (unsigned i = 0; i < count; i++) {
    size_t start = off + 30 + strlen(names[i]);
    check(start <= len);
    size_t n = ZIP_LFILE_COMPRESSEDSIZE(image + off);
    check(n && n <= (i ? MAX_SIG : SLOT - 1) && n <= len - start);
    if (i)
      e.s = n;
    else
      e.n = n;
    memcpy(i ? e.sig : e.run, image + start, n);
    off = start + n;
  }
  validate(image, cfg, &e, r);
  // A second ZIP directory, alternate names or trailing data could otherwise
  // mislead external readers. Require the one canonical encoding.
  size_t actual;
  Byte *canonical = package(image, cfg, &e, &actual);
  bool matches = actual == len && !memcmp(canonical, image, len);
  free(canonical);
  check(matches);
}
