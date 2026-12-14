#pragma once
#include <cosmo.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define SLOT 32768
typedef struct {
  char os[16], arch[16], cpu[16], flavor[32], format[12];
  unsigned long long size;
  char sha[65], url[1024];
  char publisher[65], member[256];
  unsigned entries;
  unsigned long long expanded;
  char roots[512];
} Asset;
enum Question { METHOD, PATH_CHANGE, CLEANUP, CONFIRM, REPORT, QUESTION_COUNT };
typedef struct {
  bool attested, interactive, opt_out;
  char endpoint[512], project[129];
  char *proof;
  char source[160], commit[41];
  char questions[QUESTION_COUNT][128];
  char name[32], version[48];
  unsigned color, count;
  char skin[12];
  unsigned rgb[3];
  bool palette;
  Asset assets[64];
} Release;

static bool token(const char *s) {
  return *s && strspn(s, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0"
                         "123456789._-") == strlen(s);
}
static bool valid_skin(const char *name) {
  return !strcmp(name, "aurora") || !strcmp(name, "ember") ||
         !strcmp(name, "tide");
}

// NAME VERSION INDEX [SKIN [#RRGGBB #RRGGBB #RRGGBB]]
// The skin can select built-in art and colors only. Never accept terminal
// escapes.
static bool branding(char *line, Release *r) {
  char hex[3][10], extra;
  int fields =
      sscanf(line, "%31s %47s %u %11s %9s %9s %9s %c", r->name, r->version,
             &r->color, r->skin, hex[0], hex[1], hex[2], &extra);
  if ((fields != 3 && fields != 4 && fields != 7) || !token(r->name) ||
      !token(r->version) || r->color > 255 ||
      (fields >= 4 && !valid_skin(r->skin)))
    return false;
  if (fields == 7) {
    for (int i = 0; i < 3; i++) {
      if (hex[i][0] != '#' || strlen(hex[i]) != 7 ||
          strspn(hex[i] + 1, "0123456789abcdefABCDEF") != 6)
        return false;
      r->rgb[i] = strtoul(hex[i] + 1, NULL, 16);
    }
    r->palette = true;
  }
  return true;
}
static bool reserved(const char *s) {
  static const char *flags[] = {"preview",
                                "skin",
                                "plain",
                                "licenses",
                                "plan",
                                "dry-run",
                                "help",
                                "gui",
                                "version",
                                "prefix",
                                "archive",
                                "jobs",
                                "mbps",
                                "interactive",
                                "allow-native",
                                "add-path",
                                "shell",
                                "register",
                                "proxy",
                                "no-proxy",
                                "require-attestation",
                                "require-sandbox",
                                "telemetry",
                                "no-telemetry",
                                "list-files",
                                "verify-only",
                                "json",
                                "list"};
  for (size_t i = 0; i < sizeof flags / sizeof *flags; i++)
    if (!strcmp(s, flags[i]))
      return true;
  return false;
}

static bool question(Release *r, char *p) {
  static const char *ids[] = {"method", "path", "cleanup", "confirm", "report"};
  char *label = strchr(p, ' ');
  if (!label || r->count)
    return false;
  *label++ = 0;
  size_t n = strlen(label);
  if (n && label[n - 1] == '\r')
    label[--n] = 0;
  if (!n || n >= sizeof r->questions[0] || *label == ' ')
    return false;
  for (size_t i = 0; i < n; i++)
    if (label[i] < 32 || label[i] > 126)
      return false;
  for (int i = 0; i < QUESTION_COUNT; i++) {
    if (strcmp(p, ids[i]))
      continue;
    if (*r->questions[i])
      return false;
    strcpy(r->questions[i], label);
    return true;
  }
  return false;
}

static bool native_asset(const Asset *a) {
  return (!strcmp(a->os, "windows") &&
          (!strcmp(a->format, "msi") || !strcmp(a->format, "exe"))) ||
         (!strcmp(a->os, "macos") &&
          (!strcmp(a->format, "pkg") || !strcmp(a->format, "dmg")));
}

// Bind exactly one publisher to the preceding native asset. A disk image
// also names the only top-level bundle or package eligible for handoff.
static bool publisher(Asset *a, char *line) {
  if (!line)
    return false;
  size_t n = strlen(line);
  if (n && line[n - 1] == '\r')
    line[--n] = 0;
  if (!strcmp(a->os, "windows")) {
    const char prefix[] = "publisher sha256 ";
    if (strncmp(line, prefix, sizeof prefix - 1))
      return false;
    const char *pin = line + sizeof prefix - 1;
    if (strlen(pin) != 64 || strspn(pin, "0123456789abcdef") != 64)
      return false;
    strcpy(a->publisher, pin);
    return true;
  }
  const char prefix[] = "publisher team ";
  if (strncmp(line, prefix, sizeof prefix - 1))
    return false;
  const char *team = line + sizeof prefix - 1;
  if (strspn(team, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") != 10)
    return false;
  memcpy(a->publisher, team, 10);
  a->publisher[10] = 0;
  if (!strcmp(a->format, "pkg"))
    return !team[10];
  if (team[10] != ' ')
    return false;
  const char *name = team + 11;
  n = strlen(name);
  if (n <= 4 || n >= sizeof a->member || strchr(" ._-", name[0]) ||
      strspn(name, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
                   "0123456789 ._-") != n ||
      (strcmp(name + n - 4, ".app") && strcmp(name + n - 4, ".pkg")))
    return false;
  strcpy(a->member, name);
  return true;
}

static bool contents(Asset *a, const char *p) {
  char trailing;
  if (a->entries || native_asset(a) ||
      sscanf(p, "%u %llu %511s %c", &a->entries, &a->expanded, a->roots,
             &trailing) != 3 ||
      !a->entries || a->entries > 30000 || a->expanded > (8ULL << 30))
    return false;
  char names[sizeof a->roots], *next = names, *name;
  strcpy(names, a->roots);
  while ((name = strsep(&next, ","))) {
    if (!token(name) || name[strlen(name) - 1] == '.')
      return false;
    for (const char *prior = names; prior < name; prior += strlen(prior) + 1)
      if (!strcmp(name, prior))
        return false;
  }
  return true;
}

// This data is public in the ZIP descriptor. Accept only a PostHog project
// token or an unauthenticated collector. No arbitrary headers, query, fragment
// or userinfo. Every network destination is fixed before signing.
static bool reporting(Release *r, const char *p) {
  char mode[12], extra;
  int n =
      sscanf(p, "%11s %511s %128s %c", mode, r->endpoint, r->project, &extra);
  if ((n != 2 && n != 3) || (strcmp(mode, "opt-in") && strcmp(mode, "opt-out")))
    return false;
  r->opt_out = !strcmp(mode, "opt-out");
  if (n == 3 &&
      (strncmp(r->project, "phc_", 4) || !r->project[4] || !token(r->project)))
    return false;
  if (strncmp(r->endpoint, "https://", 8))
    return false;
  const char *host = r->endpoint + 8;
  size_t len = strspn(
      host, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-");
  if (!len || host[0] == '.' || host[len - 1] == '.')
    return false;
  const char *path = host + len;
  if (*path == ':') {
    char *end;
    long port = strtol(path + 1, &end, 10);
    if (port < 1 || port > 65535 || end - path > 6 || path[1] < '0' ||
        path[1] > '9')
      return false;
    path = end;
  }
  size_t size = strlen(path);
  if (*path != '/' || size < 8 || strcmp(path + size - 8, "/v1/logs") ||
      strstr(path, "//") || strstr(path, "/."))
    return false;
  for (; *path; path++)
    if (*path != '/' && *path != '-' && *path != '_' && *path != '.' &&
        !(*path >= 'A' && *path <= 'Z') && !(*path >= 'a' && *path <= 'z') &&
        !(*path >= '0' && *path <= '9'))
      return false;
  return true;
}

static inline bool parse(char *data, Release *r) {
  char *save, *line = strtok_r(data, "\n", &save), extra;
  if (!line || !branding(line, r))
    return false;
  while ((line = strtok_r(NULL, "\n", &save))) {
    if (r->proof)
      return false;
    if (!strcmp(line, "interactive on") || !strcmp(line, "interactive on\r")) {
      if (r->interactive || r->count)
        return false;
      r->interactive = true;
      continue;
    }
    if (!strncmp(line, "telemetry ", 10)) {
      if (r->count || *r->endpoint || !reporting(r, line + 10))
        return false;
      continue;
    }
    if (!strncmp(line, "question ", 9)) {
      if (!question(r, line + 9))
        return false;
      continue;
    }
    if (!strncmp(line, "contents ", 9)) {
      if (!r->count || !contents(&r->assets[r->count - 1], line + 9))
        return false;
      continue;
    }
    if (!strncmp(line, "@github-v1 ", 11)) {
      r->proof = line;
      continue;
    }
    if (r->count >= 64)
      return false;
    Asset *a = &r->assets[r->count++];
    if (sscanf(line, "%15s %15s %15s %31s %11s %llu %64s %1023s %c", a->os,
               a->arch, a->cpu, a->flavor, a->format, &a->size, a->sha, a->url,
               &extra) != 8 ||
        (strcmp(a->os, "linux") && strcmp(a->os, "macos") &&
         strcmp(a->os, "windows")) ||
        (strcmp(a->arch, "amd64") && strcmp(a->arch, "arm64")) ||
        (strcmp(a->cpu, "base") &&
         (strcmp(a->cpu, "avx2") || strcmp(a->arch, "amd64"))) ||
        !token(a->flavor) || reserved(a->flavor) ||
        (strcmp(a->format, "zip") && strcmp(a->format, "store") &&
         !native_asset(a)) ||
        !a->size || a->size >= UINT32_MAX ||
        strspn(a->sha, "0123456789abcdef") != 64 ||
        strncmp(a->url, "https://", 8) || !a->url[8] || strpbrk(a->url, "@\\"))
      return false;
    for (char *p = a->url; *p; p++)
      if (*p < 33 || *p > 126)
        return false;
    if (native_asset(a) && !publisher(a, strtok_r(NULL, "\n", &save)))
      return false;
    for (unsigned i = 0; i < r->count - 1; i++) {
      Asset *b = &r->assets[i];
      if (strcmp(a->os, b->os) || strcmp(a->arch, b->arch) ||
          strcmp(a->flavor, b->flavor))
        continue;
      // CPU and bandwidth selection may tune an asset but must never
      // silently switch the installation method.
      if (!strcmp(a->format, b->format)) {
        if (!strcmp(a->cpu, b->cpu))
          return false;
      } else if (native_asset(a) || native_asset(b))
        return false;
    }
  }
  if (*r->questions[REPORT] && !*r->endpoint)
    return false;
  if (r->interactive && !*r->questions[CONFIRM])
    return false;
  return r->count > 0;
}
static inline void die(const char *why) {
#ifdef BUILDER
  fprintf(stderr, "rhun: %s\n", why);
#else
  fprintf(stderr, "installer: %s\n", why);
#endif
  exit(1);
}
