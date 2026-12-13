// Tern Surface Protocol v1. See https://docs.stencil.so/tern/protocol/
#include "tern.h"
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define APC "\033_tsp;"
#define ST "\033\\"
#define FRAME APC "f;{\"sf\":\"installer\",\"s\":%u,\"ops\":["
#define END_FRAME "]}" ST

static unsigned seq;

static long long now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000LL + ts.tv_nsec / 1000000;
}

// Tern always answers hello before the primary device attributes reply.
// Consume both before handing input back. Never print received bytes.
static bool query(char *reply, size_t size) {
  static const char probe[] =
      APC "q;{\"q\":\"hello\",\"v\":[1],\"app\":\"installer\"}" ST "\033[c";
  struct pollfd tty = {STDIN_FILENO, POLLIN, 0};
  if (poll(&tty, 1, 0) != 0 ||
      write(STDERR_FILENO, probe, sizeof probe - 1) != sizeof probe - 1)
    return false;
  long long deadline = now_ms() + 350;
  size_t used = 0;
  while (used < size - 1) {
    int wait = deadline - now_ms();
    if (wait <= 0 || poll(&tty, 1, wait) != 1)
      break;
    // Stop on DA1's final byte. A read of an arbitrary block could swallow
    // keystrokes already queued *after* the response.
    if (read(STDIN_FILENO, reply + used, 1) != 1)
      break;
    if (reply[used++] != 'c')
      continue;
    reply[used] = 0;
    char *da = strstr(reply, "\033[?");
    if (da) {
      if (da - reply < 2 || memcmp(da - 2, ST, 2))
        return false;
      da[-2] = 0;
      return true;
    }
  }
  return false;
}

static bool negotiate(char *reply, size_t size) {
  struct stat in, out;
  struct termios old;
  if (!isatty(0) || !isatty(1) || !isatty(2) || fstat(0, &in) ||
      fstat(2, &out) || in.st_rdev != out.st_rdev || tcgetattr(0, &old))
    return false;
  int foreground = tcgetpgrp(0);
  if (foreground > 0 && foreground != getpgrp())
    return false;
  // The only input mode change lasts one bounded probe. Defer interruption
  // until echo and canonical input have been put back, including on timeout.
  sigset_t defer, prior;
  sigemptyset(&defer);
  sigaddset(&defer, SIGINT);
  sigaddset(&defer, SIGHUP);
  sigaddset(&defer, SIGTERM);
  sigaddset(&defer, SIGQUIT);
  sigaddset(&defer, SIGTSTP);
  if (pthread_sigmask(SIG_BLOCK, &defer, &prior))
    return false;
  struct termios probe = old;
  probe.c_lflag &= ~(ECHO | ICANON);
  probe.c_cc[VMIN] = 1;
  probe.c_cc[VTIME] = 0;
  bool ok = false;
  if (tcsetattr(0, TCSANOW, &probe) == 0) {
    ok = query(reply, size);
    int rc;
    do {
      rc = tcsetattr(0, TCSANOW, &old);
    } while (rc < 0 && errno == EINTR);
    ok &= rc == 0;
  }
  pthread_sigmask(SIG_SETMASK, &prior, NULL);
  return ok;
}

// A conservative subset of the compact hello reply. Skip unknown fields, and
// require each capability in the right list, not just anywhere in the body.
static bool listed(const char *list, const char *item) {
  if (!list)
    return false;
  const char *end = strchr(list, ']');
  const char *match = strstr(list, item);
  return end && match && match < end;
}

static bool label(const char *s) {
  return *s && strspn(s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0"
                         "123456789 ._-") == strlen(s);
}

static bool open_surface(const char *name, const char *version,
                         const unsigned rgb[3], bool document) {
  const char *program = getenv("TERM_PROGRAM"), *tsp = getenv("TERN_TSP");
  const char *term = getenv("TERM");
  if (seq || (tsp && !strcmp(tsp, "0")) || getenv("TMUX") || getenv("STY") ||
      getenv("ZELLIJ") ||
      (term && (!strncmp(term, "tmux", 4) || !strncmp(term, "screen", 6))) ||
      ((!program || strcasecmp(program, "tern")) &&
       (!tsp || strcmp(tsp, "1"))) ||
      !label(name) || !label(version) || strlen(name) > 64 ||
      strlen(version) > 48)
    return false;
  char reply[8192];
  if (!negotiate(reply, sizeof reply) ||
      strncmp(reply, APC "r;{", sizeof(APC "r;{") - 1))
    return false;
  // Normalize whitespace between tokens. Capability names are plain ASCII.
  bool quoted = false;
  char *out = reply;
  for (char *p = reply; *p; p++) {
    if (*p == '\\')
      return false;
    if (*p == '"')
      quoted = !quoted;
    if (quoted || !strchr(" \t\r\n", *p))
      *out++ = *p;
  }
  *out = 0;
  const char *kinds = strstr(reply, "\"kinds\":[");
  const char *features = strstr(reply, "\"features\":[");
  const char *limit = strstr(reply, "\"apc\":");
  if (quoted || out[-1] != '}' || !strstr(reply, "\"r\":\"hello\"") ||
      !strstr(reply, "\"term\":\"tern\"") ||
      (!strstr(reply, "\"v\":1,") && !strstr(reply, "\"v\":1}")) ||
      !listed(features, "\"flow\"") || !listed(kinds, "\"col\"") ||
      !listed(kinds, "\"row\"") || !listed(kinds, "\"text\"") ||
      (!document &&
       (!listed(kinds, "\"progress\"") || !listed(kinds, "\"spinner\""))) ||
      (limit && strtoul(limit + 6, NULL, 10) < 1024))
    return false;
  // listen:false means the terminal never sends events or frame acks.
  fprintf(stderr,
          APC "o;{\"id\":\"installer\",\"mode\":\"flow\",\"role\":\"installer."
              "install\","
              "\"listen\":false%s}" ST,
          listed(features, "\"font\"") ? ",\"font\":\"sans\"" : "");
  if (listed(features, "\"styles\""))
    fprintf(
        stderr,
        APC
        "s;{\"sf\":\"installer\",\"name\":\"brand\",\"css\":\""
        "[data-role='brand']{color:#%06x;font-weight:600}"
        "[data-role='flag']{font-family:monospace;min-width:204px;color:#%06x}"
        "[data-role='title']{font-size:18px;font-weight:700;color:#%06x}"
        ".sf.sf-progress .track "
        ".fill{background:linear-gradient(90deg,#%06x,#%06x,#%06x)}\"}" ST,
        rgb[1] & 0xffffff, rgb[2] & 0xffffff, rgb[0] & 0xffffff,
        rgb[0] & 0xffffff, rgb[1] & 0xffffff, rgb[2] & 0xffffff);
  if (document) {
    fprintf(stderr,
            FRAME "[\"add\",\"main\",\"installer\",null,{\"id\":\"main\",\"k\":"
                  "\"col\",\"p\":{\"gap\":\"xs\"}}]" END_FRAME,
            ++seq);
    return true;
  }
  fprintf(stderr,
          FRAME
          "[\"add\",\"main\",\"installer\",null,{\"id\":\"main\",\"k\":\"col\","
          "\"c\":["
          "{\"id\":\"head\",\"k\":\"row\",\"p\":{\"align\":\"center\",\"gap\":"
          "\"sm\"},\"c\":["
          "{\"id\":\"name\",\"k\":\"text\",\"p\":{\"text\":\"%s\",\"role\":"
          "\"brand\"}},"
          "{\"id\":\"release\",\"k\":\"text\",\"p\":{\"text\":\"%s\",\"tone\":"
          "\"muted\",\"grow\":1}},"
          "{\"id\":\"activity\",\"k\":\"spinner\",\"p\":{\"style\":\"orbit\","
          "\"label\":\"Preparing\"}}]},"
          "{\"id\":\"bar\",\"k\":\"progress\"}]}]" END_FRAME,
          ++seq, name, version);
  return true;
}

void tern_progress(const char *phase, size_t done, size_t total) {
  if (!seq || !label(phase) || strlen(phase) > 48)
    return;
  if (!total) {
    fprintf(stderr,
            FRAME "[\"set\",\"activity\",{\"label\":\"%s\"}],[\"set\",\"bar\",{"
                  "\"value\":null,\"label\":\"\"}]" END_FRAME,
            ++seq, phase);
    return;
  }
  if (done > total)
    done = total;
  unsigned p = (double)done / total * 10000;
  char detail[80];
  if (!strcmp(phase, "Extracting"))
    snprintf(detail, sizeof detail, "%zu / %zu entries", done, total);
  else if (total >= 1048576)
    snprintf(detail, sizeof detail, "%zu / %zu MiB", done >> 20, total >> 20);
  else
    snprintf(detail, sizeof detail, "%u%%", p / 100);
  fprintf(stderr,
          FRAME "[\"set\",\"activity\",{\"label\":\"%s\"}],[\"set\",\"bar\",{"
                "\"value\":%u.%04u,\"label\":\"%s\"}]" END_FRAME,
          ++seq, phase, p / 10000, p % 10000, detail);
}

void tern_close(bool success) {
  if (!seq)
    return;
  fprintf(stderr,
          FRAME
          "[\"del\",\"activity\"],[\"del\",\"bar\"],"
          "[\"add\",\"result\",\"head\",null,{\"id\":\"result\",\"k\":\"text\","
          "\"p\":{\"text\":\"%s\",\"tone\":\"%s\"}}]" END_FRAME APC
          "x;{\"id\":\"installer\",\"keep\":true}" ST,
          ++seq, success ? "Complete" : "Failed",
          success ? "success" : "error");
  seq = 0;
}

bool tern_open(const char *name, const char *version, const unsigned rgb[3]) {
  return open_surface(name, version, rgb, false);
}
bool tern_help(const char *name, const char *version, const unsigned rgb[3]) {
  return open_surface(name, version, rgb, true);
}

// Help text and option names are bounded ASCII literals or descriptor tokens.
// Each row fits the negotiated minimum APC size, including both JSON strings.
void tern_option(const char *key, const char *value) {
  if (!seq || strlen(key) > 128 || strlen(value) > 256 ||
      strpbrk(key, "\"\\") || strpbrk(value, "\"\\"))
    return;
  unsigned n = ++seq;
  fprintf(stderr,
          FRAME "[\"add\",\"row%u\",\"main\",null,{\"id\":\"row%u\",\"k\":"
                "\"row\",\"p\":{\"gap\":\"sm\"},\"c\":["
                "{\"id\":\"key%u\",\"k\":\"text\",\"p\":{\"text\":\"%s\","
                "\"role\":\"%s\"}},"
                "{\"id\":\"val%u\",\"k\":\"text\",\"p\":{\"text\":\"%s\","
                "\"grow\":1}}]}]" END_FRAME,
          n, n, n, n, key,
          *value   ? "flag"
          : n == 2 ? "title"
                   : "brand",
          n, value);
}
void tern_end_help(void) {
  if (seq)
    fputs(APC "x;{\"id\":\"installer\",\"keep\":true}" ST, stderr);
  seq = 0;
}
