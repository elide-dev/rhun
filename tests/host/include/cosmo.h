#pragma once
// Native Clang test binaries use the real Cosmopolitan ZIP layout macros.
#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <sys/stat.h>

#define __veil(reg, value) (value)
#define libcesque
#define IsWindows() false

// mkdir -p for src/unpack.c when linked without Cosmopolitan. Tests pass
// freshly created private directories and let unpack validate member names.
static inline int makedirs(const char *path, mode_t mode) {
  char copy[1024];
  if (!*path || strlen(path) >= sizeof copy) {
    errno = ENAMETOOLONG;
    return -1;
  }
  strcpy(copy, path);
  for (char *p = copy + 1; *p; ++p) {
    if (*p == '/') {
      *p = 0;
      if (mkdir(copy, mode) && errno != EEXIST)
        return -1;
      *p = '/';
    }
  }
  return mkdir(copy, mode);
}

#include <sys/ioctl.h>
#define tcgetwinsize(fd, ws) ioctl((fd), TIOCGWINSZ, (ws))
