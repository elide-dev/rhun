// The native C compiler owns target-dependent macros, intrinsics and
// opaque libc data structures. Installer policy lives in stage.zig.
#include "seal.h"
#include <mbedtls/sha256.h>
#include <poll.h>
#include <pthread.h>
#include <sys/mman.h>
#ifdef RHUN_MACOS
#include <removefile.h>
#else
#include <libc/x/x.h>
asm(".pushsection .rodata\n.globl licenses\n"
    "licenses:\n.incbin \"build/curl-8.24.0/COPYING\"\n"
    ".incbin \"build/tls/LICENSE\"\n"
    ".incbin \"build/deflate/COPYING\"\n"
    ".incbin \"build/zstd/LICENSE\"\n"
    ".incbin \"build/xz/COPYING\"\n.byte 0\n.popsection");
static volatile Config settings = {.stamp = STAMP};
void stage_config(Config *);
void stage_config(Config *out) { *out = settings; }
int stage_open_self(void);
int stage_open_self(void) { return open(GetProgramExecutableName(), O_RDONLY); }
#endif

int stage_cores(void);
bool stage_avx2(void);
void stage_remove_tree(const char *);
int stage_open_input(const char *);
int stage_open_payload(const char *);
bool stage_fifo(int);
bool stage_again(void);
int stage_readable(int, int);
unsigned char *stage_map(int, size_t, bool);
bool stage_start(unsigned, void *(*)(void *));
void stage_join(unsigned);
mbedtls_sha256_context *stage_hash(unsigned);

int stage_cores(void) { return sysconf(_SC_NPROCESSORS_ONLN); }
bool stage_avx2(void) {
#if defined(RHUN_MACOS) && defined(__x86_64__)
  return __builtin_cpu_supports("avx2");
#elif defined(__x86_64__)
  if (X86_HAVE(AVX2) && X86_HAVE(AVX) && X86_HAVE(OSXSAVE)) {
    unsigned lo, hi;
    asm volatile("xgetbv" : "=a"(lo), "=d"(hi) : "c"(0));
    return (lo & 6) == 6;
  }
#endif
  return false;
}

void stage_remove_tree(const char *path) {
#ifdef RHUN_MACOS
  removefile(path, NULL, REMOVEFILE_RECURSIVE);
#else
  rmrf(path);
#endif
}
int stage_open_input(const char *path) { return open(path, O_RDONLY); }
int stage_open_payload(const char *path) {
  return open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
}
bool stage_fifo(int fd) {
  struct stat s;
  return !fstat(fd, &s) && S_ISFIFO(s.st_mode);
}
bool stage_again(void) { return errno == EAGAIN; }
int stage_readable(int fd, int ms) {
  struct pollfd input = {fd, POLLIN, 0};
  return poll(&input, 1, ms);
}
unsigned char *stage_map(int fd, size_t size, bool writable) {
  void *p = mmap(NULL, size, writable ? PROT_READ | PROT_WRITE : PROT_READ,
                 writable ? MAP_SHARED : MAP_PRIVATE, fd, 0);
  return p == MAP_FAILED ? NULL : p;
}

// Foreground IDs 0..15 and three dedicated background handles. The stage
// subtracts active background workers from the shared 16-job budget.
static pthread_t workers[16 + 3];
bool stage_start(unsigned i, void *(*worker)(void *)) {
  return i < sizeof workers / sizeof workers[0] &&
         !pthread_create(&workers[i], NULL, worker, (void *)(uintptr_t)i);
}
void stage_join(unsigned i) {
  if (pthread_join(workers[i], NULL))
    abort(); // Never release a payload while a worker can still access it.
}
mbedtls_sha256_context *stage_hash(unsigned i) {
  static mbedtls_sha256_context hash[1 + 3];
  return &hash[i];
}
