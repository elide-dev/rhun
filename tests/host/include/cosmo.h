#pragma once
// Minimal platform bindings for the instrumented native build.
#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <string.h>
#include <sys/stat.h>

#define IsWindows() false
#ifdef __APPLE__
#define IsXnu() true
#define IsLinux() false
#else
#define IsXnu() false
#define IsLinux() true
#endif

// mkdir -p for archive_abi.c when linked without Cosmopolitan. Tests pass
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
