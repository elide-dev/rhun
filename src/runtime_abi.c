// Bind libc macros and compile-time CPU selection once, in the target compiler.
#include <cosmo.h>
#include <stdbool.h>
#include <stdio.h>
#include <time.h>

FILE *rhun_stdin(void);
FILE *rhun_stdout(void);
FILE *rhun_stderr(void);
bool rhun_is_windows(void);
bool rhun_is_linux(void);
bool rhun_is_xnu(void);
bool rhun_is_amd64(void);
double rhun_seconds(void);

FILE *rhun_stdin(void) { return stdin; }
FILE *rhun_stdout(void) { return stdout; }
FILE *rhun_stderr(void) { return stderr; }
#ifdef RHUN_REGISTRY_TEST
bool rhun_is_windows(void) { return true; }
#else
bool rhun_is_windows(void) { return IsWindows(); }
#endif
bool rhun_is_linux(void) { return IsLinux(); }
bool rhun_is_xnu(void) { return IsXnu(); }
bool rhun_is_amd64(void) {
#ifdef __x86_64__
  return true;
#else
  return false;
#endif
}
double rhun_seconds(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec * 1e-9;
}

#if defined(__APPLE__) && defined(__x86_64__)
// Apple's Intel compiler-rt omits these three conversions because Clang
// normally lowers them to SSE2. zig.h calls the ABI symbols explicitly.
int __fixdfsi(double);
double __floatsidf(int);
double __floatunsidf(unsigned);
int __fixdfsi(double value) { return (int)value; }
double __floatsidf(int value) { return (double)value; }
double __floatunsidf(unsigned value) { return (double)value; }
#endif
