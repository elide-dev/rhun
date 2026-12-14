// Bind OS-defined structures and flag macros to fixed Zig interfaces.
#include "os_abi.h"
#include <cosmo.h>
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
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

int os_create_at(int fd, const char *name, unsigned mode) {
  return openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode);
}

// The stream owns fd from here on, including when it cannot be opened.
void *os_dir_open(int fd) {
  DIR *d = fdopendir(fd);
  if (!d)
    close(fd);
  return d;
}

const char *os_dir_next(void *d) {
  struct dirent *e;
  while ((e = readdir(d)))
    if (strcmp(e->d_name, ".") && strcmp(e->d_name, ".."))
      return e->d_name;
  return NULL;
}

void os_dir_close(void *d) { closedir(d); }

int os_renameat(int from, const char *old, int to, const char *new) {
  return renameat(from, old, to, new);
}

int os_symlinkat(const char *target, int fd, const char *name) {
  return symlinkat(target, fd, name);
}

long os_readlinkat(int fd, const char *name, char *out, size_t size) {
  return readlinkat(fd, name, out, size);
}

int os_unlinkat(int fd, const char *name, bool dir) {
  return unlinkat(fd, name, dir ? AT_REMOVEDIR : 0);
}

// Swap two directories in one step where the kernel allows it. Callers fall
// back to two renames when this fails.
int os_exchange(const char *a, const char *b) {
#if defined(RHUN_MACOS)
  return renamex_np(a, b, RENAME_SWAP);
#elif !defined(RHUN_HOST) && (defined(__x86_64__) || defined(__aarch64__))
  if (!IsLinux()) {
    errno = ENOSYS;
    return -1;
  }
  // renameat2(AT_FDCWD, a, AT_FDCWD, b, RENAME_EXCHANGE) with Linux numbering.
  long rc;
#ifdef __x86_64__
  register long r10 asm("r10") = (long)b;
  register long r8 asm("r8") = 2;
  asm volatile("syscall"
               : "=a"(rc)
               : "0"(316L), "D"(-100L), "S"(a), "d"(-100L), "r"(r10), "r"(r8)
               : "rcx", "r11", "memory");
#else
  register long x0 asm("x0") = -100;
  register long x1 asm("x1") = (long)a;
  register long x2 asm("x2") = -100;
  register long x3 asm("x3") = (long)b;
  register long x4 asm("x4") = 2;
  register long x8 asm("x8") = 276;
  asm volatile("svc #0"
               : "+r"(x0)
               : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x8)
               : "memory");
  rc = x0;
#endif
  if (rc < 0) {
    errno = -rc;
    return -1;
  }
  return 0;
#else
  (void)a;
  (void)b;
  errno = ENOSYS;
  return -1;
#endif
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
