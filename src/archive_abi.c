// z_stream and pthread_mutex_t have target-dependent layouts.
#include <cosmo.h>
#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef RHUN_MACOS
#include <zlib.h>
#else
#include <zlib-ng.h>
#define z_stream zng_stream
#define inflate zng_inflate
#define inflateInit2 zng_inflateInit2
#define inflateReset zng_inflateReset
#define inflateEnd zng_inflateEnd
#endif

const char *archive_inflate_name(void);
const char *archive_inflate_name(void) {
#ifdef RHUN_MACOS
  return "Apple zlib";
#elif defined(__aarch64__)
  return "zlib-ng NEON";
#else
  return "zlib-ng SSE2";
#endif
}

// XZ Embedded's standalone userspace build. Indexed blocks decode directly
// into their output buffers. Sequential streams use a bounded dictionary.
#define XZ_DEC_DYNALLOC
#define XZ_DEC_SINGLE
#define XZ_USE_CRC64
#define XZ_USE_SHA256
#include <xz_private.h>
// XZ uses the same incremental IEEE CRC-32 as ZIP. Reuse its CPU dispatch
// for stream metadata and CRC-32 block checks. CRC-64 is a distinct check.
uint32_t libdeflate_crc32(uint32_t, const void *, size_t);
uint32_t xz_crc32(const uint8_t *data, size_t len, uint32_t crc) {
  return libdeflate_crc32(crc, data, len);
}
// XZ CRC-64/XZ, slicing by eight. All supported targets are little-endian.
// Streaming and indexed decoders share the same immutable tables.
static uint64_t crc64_table[8][256];
static void crc64_tables(void) {
  for (unsigned i = 0; i < 256; ++i) {
    uint64_t r = i;
    for (unsigned k = 0; k < 8; ++k) {
      for (unsigned j = 0; j < 8; ++j)
        r = (r >> 1) ^ ((r & 1) ? 0xc96c5795d7870f42ULL : 0);
      crc64_table[k][i] = r;
    }
  }
}
void xz_crc64_init(void) {
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  pthread_once(&once, crc64_tables);
}
uint64_t xz_crc64(const uint8_t *data, size_t len, uint64_t crc) {
  crc = ~crc;
  while (len >= 8) {
    uint64_t word;
    __builtin_memcpy(&word, data, sizeof word);
    word ^= crc;
    crc = crc64_table[7][(uint8_t)word] ^
          crc64_table[6][(uint8_t)(word >> 8)] ^
          crc64_table[5][(uint8_t)(word >> 16)] ^
          crc64_table[4][(uint8_t)(word >> 24)] ^
          crc64_table[3][(uint8_t)(word >> 32)] ^
          crc64_table[2][(uint8_t)(word >> 40)] ^
          crc64_table[1][(uint8_t)(word >> 48)] ^
          crc64_table[0][word >> 56];
    data += 8;
    len -= 8;
  }
  while (len--)
    crc = crc64_table[0][(uint8_t)(crc ^ *data++)] ^ (crc >> 8);
  return ~crc;
}
#include <xz_sha256.c>
#include <xz_dec_stream.c>
#include <xz_dec_lzma2.c>
#include "xz_block.h"
#include <zstddeclib.c>

enum Codec { RAW_DEFLATE, GZIP, XZ, ZSTD };
typedef struct {
  struct xz_dec *xz;
  ZSTD_DStream *zstd;
  bool gzip;
  union {
    struct xz_buf buf;
    ZSTD_inBuffer input;
    z_stream z;
  };
} Decoder;

uint64_t archive_physical_memory(void);
uint64_t archive_physical_memory(void) {
  long pages = sysconf(_SC_PHYS_PAGES);
  long size = sysconf(_SC_PAGESIZE);
  return pages > 0 && size > 0 ? (uint64_t)pages * size : 0;
}

void archive_lock(void);
void archive_unlock(void);
bool archive_makedirs(const char *);
Decoder *archive_open(unsigned char *, unsigned, int);
int archive_read(Decoder *, unsigned char *, unsigned *, unsigned *);
void archive_close(Decoder *);
void archive_extend(Decoder *, unsigned);
size_t archive_zstd_frame(const unsigned char *, size_t, size_t *);

// Inspect a complete frame before assigning it to a worker. Unknown output
// sizes use the codec's block bound. Skippable frames carry no tar bytes.
size_t archive_zstd_frame(const unsigned char *data, size_t size, size_t *bound) {
  ZSTD_FrameHeader header;
  if (ZSTD_getFrameHeader(&header, data, size) || header.windowSize > (64 << 20))
    return 0;
  size_t length = ZSTD_findFrameCompressedSize(data, size);
  if (ZSTD_isError(length))
    return 0;
  if (header.frameType == ZSTD_skippableFrame) {
    *bound = 0;
  } else {
    *bound = header.frameContentSize == ZSTD_CONTENTSIZE_UNKNOWN
                 ? ZSTD_decompressBound(data, length)
                 : header.frameContentSize;
    // Even a frame with no content must pass the decoder's checksum check.
    if (!*bound)
      *bound = 1;
  }
  return length;
}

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
    xz_crc64_init();
    d->buf.in = data;
    d->buf.in_size = size;
    d->xz = xz_dec_init(XZ_DYNALLOC, 64 << 20);
    if (d->xz)
      return d;
  } else if (format == ZSTD) {
    d->input = (ZSTD_inBuffer){data, size, 0};
    d->zstd = ZSTD_createDStream();
    if (d->zstd && !ZSTD_isError(ZSTD_DCtx_setParameter(
                       d->zstd, ZSTD_d_windowLogMax, 26)))
      return d;
    ZSTD_freeDStream(d->zstd);
  } else {
    d->gzip = format == GZIP;
    d->z.next_in = data;
    d->z.avail_in = size;
    if (inflateInit2(&d->z, d->gzip ? 15 + 16 : -15) == Z_OK)
      return d;
  }
  free(d);
  return NULL;
}

// Only expose the authenticated prefix to ZSTD_decompressStream.
void archive_extend(Decoder *d, unsigned size) { d->input.size = size; }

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
  if (d->zstd) {
    ZSTD_outBuffer output = {out, *length, 0};
    size_t before = d->input.pos;
    size_t result = ZSTD_decompressStream(d->zstd, &output, &d->input);
    *length = output.pos;
    *remaining = d->input.size - d->input.pos;
    if (ZSTD_isError(result))
      return -1;
    if (!result && !*remaining)
      return 1;
    // A skippable frame consumes input without producing output.
    return output.pos ? 0 : d->input.pos > before ? 2 : -1;
  }
  d->z.next_out = out;
  d->z.avail_out = *length;
  int result = inflate(&d->z, Z_NO_FLUSH);
  *length -= d->z.avail_out;
  *remaining = d->z.avail_in;
  // A gzip file can comprise multiple independently checksummed members.
  // Never accept a second stream inside a raw Deflate ZIP entry.
  if (result == Z_STREAM_END && d->gzip && *remaining) {
    if (inflateReset(&d->z) != Z_OK)
      return -1;
    return *length ? 0 : 2;
  }
  return result == Z_OK ? 0 : result == Z_STREAM_END ? 1 : -1;
}
void archive_close(Decoder *d) {
  if (d->xz)
    xz_dec_end(d->xz);
  else if (d->zstd)
    ZSTD_freeDStream(d->zstd);
  else
    inflateEnd(&d->z);
  free(d);
}
