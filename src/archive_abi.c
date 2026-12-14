// z_stream and pthread_mutex_t have target-dependent layouts.
#include <cosmo.h>
#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/stat.h>
#if defined(RHUN_MACOS) || defined(RHUN_HOST)
#include <zlib.h>
#else
#include <third_party/zlib/zlib.h>
#endif

// XZ Embedded's standalone userspace build, with bounded multi-call
// decompression, integrity checks and no optional executable filters.
#define XZ_DEC_DYNALLOC
#define XZ_USE_CRC64
#define XZ_USE_SHA256
#include <xz_crc32.c>
#include <xz_crc64.c>
#include <xz_sha256.c>
#include <xz_dec_stream.c>
#include <xz_dec_lzma2.c>

enum Codec { RAW_DEFLATE, GZIP, XZ };
typedef struct {
  struct xz_dec *xz;
  union {
    struct xz_buf buf;
    z_stream z;
  };
} Decoder;

void archive_lock(void);
void archive_unlock(void);
bool archive_makedirs(const char *);
Decoder *archive_open(unsigned char *, unsigned, int);
int archive_read(Decoder *, unsigned char *, unsigned *, unsigned *);
void archive_close(Decoder *);
uint32_t archive_crc(uint32_t, const unsigned char *, unsigned);

static pthread_mutex_t handles = PTHREAD_MUTEX_INITIALIZER;
void archive_lock(void) { pthread_mutex_lock(&handles); }
void archive_unlock(void) { pthread_mutex_unlock(&handles); }
bool archive_makedirs(const char *path) {
#ifdef RHUN_MACOS
  int error = mkpath_np(path, 0700);
  return !error || error == EEXIST;
#else
  return !makedirs(path, 0700) || errno == EEXIST;
#endif
}

Decoder *archive_open(unsigned char *data, unsigned size, int format) {
  Decoder *d = calloc(1, sizeof *d);
  if (!d)
    return NULL;
  if (format == XZ) {
    // The stage decodes compressed tar streams sequentially.
    xz_crc32_init();
    xz_crc64_init();
    d->buf.in = data;
    d->buf.in_size = size;
    d->xz = xz_dec_init(XZ_DYNALLOC, 64 << 20);
    if (d->xz)
      return d;
  } else {
    d->z.next_in = data;
    d->z.avail_in = size;
    if (inflateInit2(&d->z, format == GZIP ? 15 + 16 : -15) == Z_OK)
      return d;
  }
  free(d);
  return NULL;
}

int archive_read(Decoder *d, unsigned char *out, unsigned *length,
                 unsigned *remaining) {
  if (d->xz) {
    d->buf.out = out;
    d->buf.out_pos = 0;
    d->buf.out_size = *length;
    enum xz_ret result = xz_dec_run(d->xz, &d->buf);
    *length = d->buf.out_pos;
    *remaining = d->buf.in_size - d->buf.in_pos;
    return result == XZ_OK ? 0 : result == XZ_STREAM_END ? 1 : -1;
  }
  d->z.next_out = out;
  d->z.avail_out = *length;
  int result = inflate(&d->z, Z_NO_FLUSH);
  *length -= d->z.avail_out;
  *remaining = d->z.avail_in;
  return result;
}
void archive_close(Decoder *d) {
  if (d->xz)
    xz_dec_end(d->xz);
  else
    inflateEnd(&d->z);
  free(d);
}
uint32_t archive_crc(uint32_t crc, const unsigned char *data, unsigned size) {
  return crc32(crc, data, size);
}
