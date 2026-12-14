// Optional per-user integration. No command from the archive is executed.
#include "integration.h"
#include <cosmo.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#ifndef RHUN_MACOS
#include <libc/nt/enum/keyaccess.h>
#include <libc/nt/enum/regtype.h>
#include <libc/nt/errors.h>
#include <libc/nt/registry.h>
#include <libc/x/x.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <wctype.h>

#ifndef RHUN_MACOS
// Cosmocc 5.0.0's libc/nt/files.h pulls in two definitions of
// NtSidIdentifierAuthority. Use the declaration of its thunk directly.
uint32_t GetFullPathName(const char16_t *, uint32_t, char16_t *, char16_t **);

#endif
static bool error(const char *why) {
  fprintf(stderr, "installer: %s\n", why);
  return false;
}
static bool printable(const char *p) {
  for (; *p; ++p)
    if ((unsigned char)*p < 32 || *p == 127)
      return false;
  return true;
}

// Always keep existing PATH entries first, including any existing Java tools.
static bool profile_plan(Integration *o, const char *prefix) {
  const char *home = getenv("HOME"), *file = ".profile", *dir = home;
  if (!o->shell) {
    const char *path = getenv("SHELL");
    o->shell = path && *path ? path : "sh";
    const char *slash = strrchr(o->shell, '/');
    if (slash)
      o->shell = slash + 1;
  }
  if (!strcmp(o->shell, "bash"))
    file = ".bashrc";
  else if (!strcmp(o->shell, "zsh")) {
    if (getenv("ZDOTDIR") && *getenv("ZDOTDIR"))
      dir = getenv("ZDOTDIR");
    file = ".zshrc";
  } else if (!strcmp(o->shell, "fish")) {
    if (getenv("XDG_CONFIG_HOME") && *getenv("XDG_CONFIG_HOME")) {
      dir = getenv("XDG_CONFIG_HOME");
      file = "fish/config.fish";
    } else
      file = ".config/fish/config.fish";
  } else if (strcmp(o->shell, "sh"))
    return error("choose --shell bash, zsh, fish or sh");
  if (!dir || dir[0] != '/' || !printable(dir) ||
      strlen(dir) + strlen(file) + 2 > sizeof o->profile)
    return error("a valid absolute shell configuration directory is required");
  o->home_len = strlen(dir);
  while (o->home_len > 1 && dir[o->home_len - 1] == '/')
    o->home_len--;
  snprintf(o->profile, sizeof o->profile, "%.*s/%s", (int)o->home_len, dir,
           file);
  char cwd[1024] = "";
  if (*prefix != '/' && !getcwd(cwd, sizeof cwd))
    return error("cannot resolve working directory");
  if (snprintf(o->bin, sizeof o->bin, "%s%s%s/bin", cwd, *cwd ? "/" : "",
               prefix) >= (int)sizeof o->bin ||
      !printable(o->bin) || strchr(o->bin, ':'))
    return error(
        "unsafe PATH entry (control character, colon or excessive length)");
  snprintf(o->summary, sizeof o->summary, "Append %s to PATH in %s", o->bin,
           o->profile);
  return true;
}

static bool owned(struct stat *s) {
  return s->st_uid == geteuid() && !(s->st_mode & 0022);
}

// Open each directory under the configured home without following symlinks.
// macOS /var and /tmp are aliases, so resolve the home root first.
static int profile_fd(const Integration *o, bool apply) {
  char full[sizeof o->profile];
  strcpy(full, o->profile);
  full[o->home_len] = 0;
  char *part = full + o->home_len + 1;
  int flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW;
  int dir = open(full, flags);
  if (dir < 0)
    return -1;
  struct stat st;
  for (;;) {
    if (fstat(dir, &st) || !owned(&st))
      break;
    char *slash = strchr(part, '/');
    if (!slash) {
      if (fstatat(dir, part, &st, AT_SYMLINK_NOFOLLOW)) {
        if (errno != ENOENT)
          break;
        if (!apply) {
          close(dir);
          return -2;
        }
      } else if (!S_ISREG(st.st_mode) || !owned(&st) || st.st_nlink != 1)
        break;
      int fd = openat(dir, part,
                      O_NOFOLLOW | O_NONBLOCK |
                          (apply ? O_RDWR | O_APPEND | O_CREAT : O_RDONLY),
                      0600);
      close(dir);
      return fd;
    }
    *slash = 0;
    int next = openat(dir, part, flags);
    if (next < 0 && errno == ENOENT) {
      if (!apply) {
        close(dir);
        return -2;
      }
      if (!mkdirat(dir, part, 0700))
        next = openat(dir, part, flags);
    }
    if (next < 0)
      break;
    close(dir);
    dir = next;
    part = slash + 1;
  }
  close(dir);
  return -1;
}

static bool profile(Integration const *o, bool apply) {
  int fd = profile_fd(o, apply);
  if (fd == -2)
    return true;
  int lock = apply ? LOCK_EX : LOCK_SH;
  struct stat st;
  if (fd < 0 || flock(fd, lock | LOCK_NB) || fstat(fd, &st) ||
      !S_ISREG(st.st_mode) || !owned(&st) || st.st_nlink != 1 ||
      st.st_size > 1048576) {
    if (fd >= 0)
      close(fd);
    fprintf(stderr,
            "installer: refusing unsafe, inaccessible, locked or oversized "
            "profile %s\n",
            o->profile);
    return false;
  }
  bool fish = !strcmp(o->shell, "fish");
  char quoted[4 * sizeof o->bin + 3], *q = quoted;
  *q++ = '\'';
  for (const char *p = o->bin; *p; p++) {
    if (fish && (*p == '\'' || *p == '\\'))
      *q++ = '\\';
    else if (*p == '\'') {
      memcpy(q, "'\\'", 3);
      q += 3;
    }
    *q++ = *p;
  }
  *q++ = '\'';
  *q = 0;
  char line[2 * sizeof quoted + 128];
  int n = snprintf(
      line, sizeof line,
      fish ? "\n\ncontains -- %s $PATH; or set -gx PATH $PATH %s # User PATH\n"
           : "\n\ncase \":${PATH-}:\" in *:%s:*) ;; *) export "
             "PATH=\"${PATH:+$PATH:}\"%s ;; esac # User PATH\n",
      quoted, quoted);
  char *old = calloc(st.st_size + 1, 1);
  bool ok = n > 0 && n < (int)sizeof line && old &&
            read(fd, old, st.st_size) == st.st_size &&
            !memchr(old, 0, st.st_size);
  if (ok && !strstr(old, line + 1)) {
    ok = st.st_size + n <= 1048576;
    if (ok && apply) {
      ssize_t written = write(fd, line, n);
      ok = written == n && fsync(fd) == 0;
      struct stat after;
      if (!ok && written > 0 && !fstat(fd, &after) &&
          after.st_size == st.st_size + written)
        ftruncate(fd, st.st_size);
    }
  }
  free(old);
  if (close(fd) || !ok)
    return error("could not safely update shell profile");
  if (apply)
    printf("PATH configured in %s. Start a new shell.\n", o->profile);
  return true;
}

#ifndef RHUN_MACOS
#define APP_PATHS "Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\"
static bool windows_plan(Integration *o, const char *prefix,
                         const char *product) {
  if (o->shell)
    return error("--shell only applies on Unix");
  if (!printable(prefix) || strpbrk(prefix, ";%\""))
    return error("invalid character in Windows integration path");
  char path[1024];
  if (snprintf(path, sizeof path, "%s\\bin", prefix) >= (int)sizeof path)
    return error("prefix too long");
  if (path[0] == '/' && isalpha((unsigned char)path[1]) && path[2] == '/') {
    path[0] = path[1];
    path[1] = ':';
  }
  char16_t native[2048], *input = utf8to16(path, -1, NULL);
  unsigned len = input ? GetFullPathName(input, 2048, native, NULL) : 0;
  free(input);
  char *bin = len && len < 2048 ? utf16to8(native, len, NULL) : NULL;
  if (!bin || strlen(bin) >= sizeof o->bin || !printable(bin) ||
      strpbrk(bin, ";%\"") || !isalpha((unsigned char)bin[0]) ||
      bin[1] != ':' || bin[2] != '\\') {
    free(bin);
    return error("integration requires an absolute local Windows path");
  }
  strcpy(o->bin, bin);
  free(bin);
  snprintf(o->launcher, sizeof o->launcher, "%s.exe", product);
  for (char *p = o->launcher; *p; p++)
    *p = tolower((unsigned char)*p);
  snprintf(o->summary, sizeof o->summary, "%s%s%s%s%s",
           o->add_path ? "Append to HKCU\\Environment\\Path: " : "",
           o->add_path ? o->bin : "", o->reg && o->add_path ? " | " : "",
           o->reg ? "Register HKCU\\" APP_PATHS : "",
           o->reg ? o->launcher : "");
  return true;
}

// RegQueryValueEx returns unexpanded data. Keep the existing value type and
// preserve the UTF-16 code units of every unrelated entry.
static bool contains_path(const char16_t *text, const char16_t *dir) {
  while (*text) {
    size_t n = 0;
    while (text[n] && text[n] != ';')
      n++;
    size_t end = n, i = 0;
    while (end && text[end - 1] == '\\')
      end--;
    while (i < end && dir[i] && towlower(text[i]) == towlower(dir[i]))
      i++;
    if (i == end && !dir[i])
      return true;
    text += n;
    if (*text)
      text++;
  }
  return false;
}

static bool registry_value(const Integration *o, bool path, bool apply) {
  char where[256], value[2200];
  snprintf(where, sizeof where, "%s%s", path ? "Environment" : APP_PATHS,
           path ? "" : o->launcher);
  snprintf(value, sizeof value, "%s%s%s", o->bin, path ? "" : "\\",
           path ? "" : o->launcher);
  if (!path && apply) {
    struct stat st;
    if (lstat(value, &st) || !S_ISREG(st.st_mode))
      return error("--register requires the product executable in bin");
  }
  const char16_t *name = path ? u"Path" : u"";
  size_t length = 0;
  char16_t *sub = utf8to16(where, -1, NULL),
           *entry = utf8to16(value, -1, &length);
  uint32_t bytes = 32767 * sizeof(char16_t);
  char16_t *data = calloc(1, bytes);
  int64_t key = 0;
  int type = path ? kNtRegExpandSz : kNtRegSz;
  int64_t hkcu = (int32_t)kNtHkeyCurrentUser;
  int rc = kNtErrorNotEnoughMemory;
  if (!sub || !entry || !data)
    goto finish;
  if (apply)
    rc = RegCreateKeyEx(hkcu, sub, 0, NULL, 0,
                        kNtKeyQueryValue | kNtKeySetValue, NULL, &key, NULL);
  else
    rc = RegOpenKeyEx(hkcu, sub, 0, kNtKeyQueryValue, &key);
  if (!apply && rc == kNtErrorFileNotFound) {
    rc = 0;
    goto finish;
  }
  if (rc)
    goto finish;
  rc = RegQueryValueEx(key, name, NULL, &type, (unsigned char *)data, &bytes);
  size_t used = 0;
  if (rc == kNtErrorFileNotFound) {
    type = path ? kNtRegExpandSz : kNtRegSz;
    rc = 0;
  } else {
    if (rc)
      goto finish;
    if ((type != kNtRegSz && type != kNtRegExpandSz) || bytes % 2) {
      rc = kNtErrorInvalidData;
      goto finish;
    }
    used = bytes / 2;
    if (used && data[used - 1] == 0)
      used--;
    for (size_t i = 0; i < used; i++)
      if (!data[i]) {
        rc = kNtErrorInvalidData;
        goto finish;
      }
    if (used >= 32767) {
      rc = kNtErrorInvalidData;
      goto finish;
    }
    if ((path && contains_path(data, entry)) ||
        (!path && used == length && !memcmp(data, entry, used * 2)))
      goto finish;
    if (!path && used) {
      rc = kNtErrorAlreadyExists;
      goto finish;
    }
  }
  if (used && data[used - 1] != ';')
    data[used++] = ';';
  if (used + length + 1 > 32767) {
    rc = kNtErrorMoreData;
    goto finish;
  }
  memcpy(data + used, entry, (length + 1) * sizeof(char16_t));
  if (apply)
    rc = RegSetValueEx(key, name, 0, type, (const unsigned char *)data,
                       (used + length + 1) * 2);
finish:
  if (key)
    RegCloseKey(key);
  free(data);
  free(sub);
  free(entry);
  if (rc)
    fprintf(stderr, "installer: cannot %s HKCU\\%s (Windows error %d)\n",
            apply ? "update" : "check", where, rc);
  return rc == 0;
}

static bool registry(const Integration *o, bool apply) {
  if (o->reg && !registry_value(o, false, apply))
    return false;
  if (o->reg && apply)
    printf("Registered %s in the current user's App Paths.\n", o->launcher);
  if (o->add_path && !registry_value(o, true, apply))
    return false;
  if (o->add_path && apply)
    puts("User PATH configured. Sign out and back in to refresh it.");
  return true;
}

#endif

bool integration_plan(Integration *o, const char *prefix, const char *product) {
#ifdef RHUN_MACOS
  (void)product;
#endif
  if (o->shell && !o->add_path)
    return error("--shell requires --add-path");
  if (!o->add_path && !o->reg) {
    strcpy(o->summary, "No PATH or registry changes");
    return true;
  }
#ifndef RHUN_MACOS
  if (IsWindows())
    return windows_plan(o, prefix, product) && registry(o, false);
#endif
  if (o->reg)
    return error("--register requires Windows");
  return profile_plan(o, prefix) && profile(o, false);
}

bool integration_apply(const Integration *o) {
  if (!o->add_path && !o->reg)
    return true;
  struct stat st;
  if (lstat(o->bin, &st) || !S_ISDIR(st.st_mode))
    return error("integration requires a real bin directory in the package");
#ifndef RHUN_MACOS
  if (IsWindows())
    return registry(o, true);
#endif
  return profile(o, true);
}
