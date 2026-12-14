#pragma once
// Minimal compatibility layer for the shared stage sources on Darwin.
#include <stdbool.h>
#include <stddef.h>
#include <sys/ioctl.h>
#define IsWindows() false
#define IsLinux() false
#define IsXnu() true
#define __veil(reg, value) (value)
#define libcesque
static inline int tcgetwinsize(int fd, struct winsize *ws) {
  return ioctl(fd, TIOCGWINSZ, ws);
}
bool isutf8(const char *, size_t);
