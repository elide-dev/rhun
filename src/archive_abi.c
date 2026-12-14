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

void archive_lock(void);
void archive_unlock(void);
bool archive_makedirs(const char *);
z_stream *archive_inflate_open(unsigned char *, unsigned);
int archive_inflate(z_stream *, unsigned char *, unsigned *, unsigned *);
void archive_inflate_close(z_stream *);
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
z_stream *archive_inflate_open(unsigned char *data, unsigned size) {
  z_stream *z = calloc(1, sizeof *z);
  if (!z)
    return NULL;
  z->next_in = data;
  z->avail_in = size;
  if (inflateInit2(z, -15) != Z_OK) {
    free(z);
    return NULL;
  }
  return z;
}
int archive_inflate(z_stream *z, unsigned char *out, unsigned *length,
                    unsigned *remaining) {
  z->next_out = out;
  z->avail_out = *length;
  int result = inflate(z, Z_NO_FLUSH);
  *length -= z->avail_out;
  *remaining = z->avail_in;
  return result;
}
void archive_inflate_close(z_stream *z) {
  inflateEnd(z);
  free(z);
}
uint32_t archive_crc(uint32_t crc, const unsigned char *data, unsigned size) {
  return crc32(crc, data, size);
}
