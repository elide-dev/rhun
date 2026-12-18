// Bind OS-defined structures and flag macros to fixed Zig interfaces.
#include "os_abi.h"
#include <cosmo.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

int os_errno(void) { return errno; }
#if !defined(RHUN_MACOS) && !defined(RHUN_HOST)
#include <libc/x/x.h>
uint16_t *os_utf8to16(const char *s, size_t n, size_t *len) {
  return utf8to16(s, n, len);
}
char *os_utf16to8(const uint16_t *s, size_t n, size_t *len) {
  return utf16to8(s, n, len);
}
void os_pledge_penalty(int penalty) { __pledge_mode = penalty; }
#endif

static void info(const struct stat *s, struct os_stat *out) {
  *out = (struct os_stat){s->st_dev,
                          s->st_ino,
                          s->st_size,
                          s->st_nlink,
                          S_ISDIR(s->st_mode),
                          S_ISREG(s->st_mode),
                          s->st_uid == geteuid(),
                          s->st_mode};
}

#ifndef RHUN_REGISTRY_TEST
bool os_lstat(const char *path, struct os_stat *out) {
  struct stat s;
  if (lstat(path, &s))
    return false;
  info(&s, out);
  return true;
}
#endif

bool os_fstat(int fd, struct os_stat *out) {
  struct stat s;
  if (fstat(fd, &s))
    return false;
  info(&s, out);
  return true;
}

bool os_lstatat(int fd, const char *name, struct os_stat *out) {
  struct stat s;
  if (fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW))
    return false;
  info(&s, out);
  return true;
}

int os_open_dir(int fd, const char *name) {
  return openat(fd < 0 ? AT_FDCWD : fd, name,
                O_RDONLY | O_NOFOLLOW | O_DIRECTORY);
}

int os_mkdirat(int fd, const char *name, unsigned mode) {
  return mkdirat(fd, name, mode);
}

int os_rmdir_at(int fd, const char *name) {
  return unlinkat(fd, name, AT_REMOVEDIR);
}

int os_open_profile(int fd, const char *name, bool append, unsigned mode) {
  int flags = append ? O_RDWR | O_APPEND | O_CREAT : O_RDONLY;
  return openat(fd, name, O_NOFOLLOW | O_NONBLOCK | flags, mode);
}

int os_lock(int fd, bool exclusive) {
  return flock(fd, LOCK_NB | (exclusive ? LOCK_EX : LOCK_SH));
}

int os_create_exclusive(const char *path, unsigned mode) {
  return open(path, O_WRONLY | O_CREAT | O_EXCL, mode);
}

void os_signals(struct os_signals *out) {
  *out = (struct os_signals){SIGHUP,  SIGINT, SIGTERM, SIGSEGV,
                             SIGABRT, SIGILL, SIGFPE,  SIGBUS};
}

void os_ignore_pipe(void) { signal(SIGPIPE, SIG_IGN); }

void os_handle(int sig, void (*handler)(int)) {
  struct sigaction sa = {.sa_handler = handler};
  sigemptyset(&sa.sa_mask);
  sigaction(sig, &sa, NULL);
}

int os_cloexec_pipe(int *fds) {
#if defined(RHUN_MACOS) || defined(__APPLE__)
  if (pipe(fds))
    return -1;
  if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) ||
      fcntl(fds[1], F_SETFD, FD_CLOEXEC)) {
    close(fds[0]);
    close(fds[1]);
    return -1;
  }
  return 0;
#else
  return pipe2(fds, O_CLOEXEC);
#endif
}

int os_wait(int child, bool poll, int *code, int *sig) {
  int status;
  int pid = waitpid(child, &status, poll ? WNOHANG : 0);
  if (pid > 0) {
    *code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    *sig = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
  }
  return pid;
}

#if defined(__x86_64__) && defined(__COSMOPOLITAN__)
#include <libc/nt/dll.h>
// RTL_OSVERSIONINFOEXW. The portable PE slice uses the Windows x64 ABI.
struct WindowsVersion {
  uint32_t size, major, minor, build, platform;
  uint16_t service_pack[128], service_major, service_minor, suite;
  uint8_t product_type, reserved;
};
_Static_assert(sizeof(struct WindowsVersion) == 284, "RTL_OSVERSIONINFOEXW");
typedef int32_t(__attribute__((ms_abi)) *ReadVersion)(struct WindowsVersion *);
#endif

// Use the loaded system module, without depending on PATH or the executable's
// compatibility manifest. Return zero when the host version is unavailable.
uint64_t os_windows_version(bool *server) {
  *server = false;
#if defined(__x86_64__) && defined(__COSMOPOLITAN__)
  if (!IsWindows())
    return 0;
  intptr_t module = GetModuleHandleW(u"ntdll.dll");
  if (!module)
    return 0;
  ReadVersion read_version = (ReadVersion)GetProcAddress(module, "RtlGetVersion");
  struct WindowsVersion v = {.size = sizeof v};
  if (!read_version || read_version(&v) != 0 || !v.major ||
      v.major > UINT16_MAX || v.minor > UINT16_MAX || !v.build)
    return 0;
  // VER_NT_DOMAIN_CONTROLLER and VER_NT_SERVER are both Server editions.
  *server = v.product_type == 2 || v.product_type == 3;
  return (uint64_t)v.major << 48 | (uint64_t)v.minor << 32 | v.build;
#else
  return 0;
#endif
}

bool os_release(char *out, size_t size) {
  struct utsname u;
  if (uname(&u))
    return false;
  size_t n = strnlen(u.release, sizeof u.release);
  if (n >= size)
    return false;
  memcpy(out, u.release, n);
  out[n] = 0;
  return true;
}

int os_spawn(int *pid, char **argv, char **env) {
  return posix_spawn(pid, argv[0], NULL, NULL, argv, env);
}

#if !defined(RHUN_MACOS) && !defined(RHUN_HOST) && defined(REQUIRE_SIGNATURE)
asm(".pushsection .rodata\n"
    ".globl mac_adapter, win_adapter\n"
    "mac_adapter:\n.incbin \"scripts/native/macos.sh\"\n.byte 0\n"
    "win_adapter:\n.incbin \"scripts/native/windows.ps1\"\n.byte 0\n"
    ".popsection");
#ifdef __x86_64__
#include <libc/nt/enum/processcreationflags.h>
#include <libc/nt/enum/startf.h>
#include <libc/nt/runtime.h>
#include <libc/proc/ntspawn.h>
int64_t os_nt_spawn(char **argv, char **env, const uint16_t *cwd) {
  struct NtProcessInformation process;
  struct NtStartupInfo startup = {
      .dwFlags = kNtStartfUsestdhandles,
      .hStdInput = GetStdHandle(kNtStdInputHandle),
      .hStdOutput = GetStdHandle(kNtStdOutputHandle),
      .hStdError = GetStdHandle(kNtStdErrorHandle),
  };
  struct NtSpawnArgs args = {.prog = argv[0],
                             .argv = argv,
                             .envp = env,
                             .dwCreationFlags = kNtCreateNewProcessGroup,
                             .opt_lpCurrentDirectory = cwd,
                             .lpStartupInfo = &startup,
                             .opt_out_lpProcessInformation = &process};
  if (ntspawn(&args))
    return -1;
  CloseHandle(process.hThread);
  return process.hProcess;
}
#else
int64_t os_nt_spawn(char **argv, char **env, const uint16_t *cwd) {
  (void)argv;
  (void)env;
  (void)cwd;
  return -1;
}
#endif
#endif
