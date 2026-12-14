#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Only fields consumed by Zig. Darwin and Cosmopolitan use different stat ABIs.
struct os_stat {
  uint64_t device, inode, size, links;
  bool directory, regular, owner;
  uint32_t mode;
};
int os_errno(void);
#if !defined(RHUN_MACOS) && !defined(RHUN_HOST)
uint16_t *os_utf8to16(const char *, size_t, size_t *);
char *os_utf16to8(const uint16_t *, size_t, size_t *);
void os_pledge_penalty(int);
#endif
bool os_lstat(const char *, struct os_stat *);
bool os_fstat(int, struct os_stat *);
bool os_lstatat(int, const char *, struct os_stat *);
int os_open_dir(int, const char *);
int os_mkdirat(int, const char *, unsigned);
int os_open_profile(int, const char *, bool, unsigned);
int os_lock(int, bool);
int os_create_exclusive(const char *, unsigned);
int os_create_at(int, const char *, unsigned);
void *os_dir_open(int);
const char *os_dir_next(void *);
void os_dir_close(void *);
int os_renameat(int, const char *, int, const char *);
int os_unlinkat(int, const char *, bool);
int os_symlinkat(const char *, int, const char *);
long os_readlinkat(int, const char *, char *, size_t);
int os_exchange(const char *, const char *);

struct os_signals {
  int hup, interrupt, term, segv, abrt, ill, fpe, bus;
};
void os_signals(struct os_signals *);
void os_ignore_pipe(void);
void os_handle(int, void (*)(int));
int os_cloexec_pipe(int *);
int os_wait(int, bool, int *, int *);
bool os_release(char *, size_t);
int os_spawn(int *, char **, char **);
#if !defined(RHUN_MACOS) && !defined(RHUN_HOST) && defined(REQUIRE_SIGNATURE)
int64_t os_nt_spawn(char **, char **, const uint16_t *);
#endif
