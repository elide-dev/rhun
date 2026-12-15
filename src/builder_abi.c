#include <stdbool.h>
#include <stddef.h>
#include <cosmo.h>
#include <fcntl.h>
#include <libc/calls/syscall-sysv.internal.h>
#include <libc/sysv/consts/mfd.h>
#include <spawn.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <third_party/zlib/zlib.h>

asm(".pushsection .rodata\n"
    "stage:\n.incbin \"build/stage.exe\"\nendstage:\n"
    "sealed:\n.incbin \"build/signed-stage.exe\"\nendsealed:\n"
    ".globl shell_template, ps_template\n"
    "shell_template:\n.incbin \"scripts/bootstrap/install.sh\"\n.byte 0\n"
    "ps_template:\n.incbin \"scripts/bootstrap/install.ps1\"\n.byte 0\n"
    ".popsection");
extern const unsigned char stage[], endstage[], sealed[], endsealed[];
const unsigned char *rhun_template(bool, size_t *);
const unsigned char *rhun_template(bool sign, size_t *n) {
  *n = sign ? endsealed - sealed : endstage - stage;
  return sign ? sealed : stage;
}

int rhun_memfd(void);
bool rhun_seal_fd(int, const unsigned char *, size_t);
bool rhun_spawn_group(int *, char **, char **);

// Linux's APE loader reopens /proc/self/fd/N, including for the stage's
// own integrity check. Keep this anonymous descriptor across exec.
int rhun_memfd(void) {
  if (!IsLinux() || access("/proc/self/fd", X_OK))
    return -1;
  int fd = sys_memfd_create("rhun", MFD_ALLOW_SEALING);
  if (fd >= 0 && (fd < 3 || fchmod(fd, 0500))) {
    close(fd);
    return -1;
  }
  return fd;
}

bool rhun_seal_fd(int fd, const unsigned char *bytes, size_t size) {
  // Linux UAPI values absent from Cosmopolitan 5's fcntl.h.
  enum { add_seals = 1033, seal = 1, shrink = 2, grow = 4, write_seal = 8 };
  struct stat st;
  if (!IsLinux() || __sys_fcntl(fd, add_seals, seal | shrink | grow | write_seal) ||
      fstat(fd, &st) || (size_t)st.st_size != size)
    return false;
  void *map = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
  if (map == MAP_FAILED)
    return false;
  bool ok = !memcmp(map, bytes, size);
  return !munmap(map, size) && ok;
}

// A noninteractive POSIX launch can forward cancellation to the entire
// loader group. Interactive children must stay in the foreground group.
bool rhun_spawn_group(int *pid, char **argv, char **env) {
  posix_spawnattr_t attr;
  if (posix_spawnattr_init(&attr))
    return false;
  bool ok = !posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP) &&
            !posix_spawnattr_setpgroup(&attr, 0) &&
            !posix_spawn(pid, argv[0], NULL, &attr, argv, env);
  posix_spawnattr_destroy(&attr);
  return ok;
}

#ifdef WITH_MACOS
asm(".pushsection .rodata\n"
    "apple_template:\n.incbin \"build/macos-stage.z\"\napple_end:\n"
    ".globl apple_sign\n"
    "apple_sign:\n.incbin \"scripts/macos/sign.sh\"\n.byte 0\n.popsection");
extern const unsigned char apple_template[], apple_end[];
bool rhun_apple_template(unsigned char *, size_t *);
bool rhun_apple_template(unsigned char *out, size_t *size) {
  uLongf len = *size;
  int status = uncompress(out, &len, apple_template, apple_end - apple_template);
  *size = len;
  return status == Z_OK;
}
#endif
