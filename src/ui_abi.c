// ABI adapters for libc data structures, flags, and macros.
#include "ui_abi.h"
#include <cosmo.h>
#include <dirent.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

bool ui_executable(const char *path) {
  struct stat st;
  return !stat(path, &st) && S_ISREG(st.st_mode) && !access(path, X_OK);
}
void *ui_opendir(const char *path) { return opendir(path); }
const char *ui_readdir(void *dir) {
  struct dirent *entry = readdir(dir);
  return entry ? entry->d_name : NULL;
}
int ui_next_entry(void *dir, const char **out) {
  errno = 0;
  *out = ui_readdir(dir);
  return *out ? 1 : (errno ? -1 : 0);
}
void ui_closedir(void *dir) { closedir(dir); }

bool ui_winsize(int fd, int *width, int *height) {
  struct winsize ws = {0};
  int result = tcgetwinsize(fd, &ws);
  *width = ws.ws_col;
  *height = ws.ws_row;
  return !result && *width && *height;
}

bool ui_tty(bool prompt) {
  struct stat in, out, err;
  struct termios tty;
  if (fstat(0, &in) || fstat(2, &err) || in.st_rdev != err.st_rdev)
    return false;
  if (prompt && (fstat(1, &out) || in.st_rdev != out.st_rdev ||
                 tcgetattr(0, &tty) || !(tty.c_lflag & ICANON)))
    return false;
  int foreground = tcgetpgrp(0);
  return foreground <= 0 || foreground == getpgrp();
}

// Only used on the main thread, before the painter starts. Defer interrupts
// until the original tty mode has been restored.
static struct termios saved;
static sigset_t prior;
bool ui_probe_begin(void) {
  if (tcgetattr(0, &saved))
    return false;
  sigset_t blocked;
  sigemptyset(&blocked);
  sigaddset(&blocked, SIGINT);
  sigaddset(&blocked, SIGHUP);
  sigaddset(&blocked, SIGTERM);
  sigaddset(&blocked, SIGQUIT);
  sigaddset(&blocked, SIGTSTP);
  if (pthread_sigmask(SIG_BLOCK, &blocked, &prior))
    return false;
  struct termios probe = saved;
  probe.c_lflag &= ~(ECHO | ICANON);
  probe.c_cc[VMIN] = 1;
  probe.c_cc[VTIME] = 0;
  if (!tcsetattr(0, TCSANOW, &probe))
    return true;
  pthread_sigmask(SIG_SETMASK, &prior, NULL);
  return false;
}
bool ui_probe_end(void) {
  int rc;
  do {
    rc = tcsetattr(0, TCSANOW, &saved);
  } while (rc < 0 && errno == EINTR);
  return !pthread_sigmask(SIG_SETMASK, &prior, NULL) && !rc;
}
int ui_poll(int timeout) {
  struct pollfd tty = {STDIN_FILENO, POLLIN, 0};
  return poll(&tty, 1, timeout);
}

static pthread_t painter;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
bool ui_spawn(void *(*animate)(void *)) {
  return !pthread_create(&painter, NULL, animate, NULL);
}
void ui_join(void) { pthread_join(painter, NULL); }
void ui_lock(void) { pthread_mutex_lock(&lock); }
void ui_unlock(void) { pthread_mutex_unlock(&lock); }
