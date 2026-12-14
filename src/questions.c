#include "guide.h"
#include "skin.h"
#include "transport.h"
#include <dirent.h>
#include <termios.h>

static Terminal term;
static Skin skin;

bool prompt_supported(const Plan *p) {
  term = terminal_detect(2);
  struct stat in, out, err;
  struct termios tty;
  if (p->app.plain || !term.interactive || term.width < 40 || term.height < 8 ||
      !isatty(0) || fstat(0, &in) || fstat(1, &out) || fstat(2, &err) ||
      in.st_rdev != out.st_rdev || in.st_rdev != err.st_rdev ||
      tcgetattr(0, &tty) || !(tty.c_lflag & ICANON))
    return false;
  int group = tcgetpgrp(0);
  if (group > 0 && group != getpgrp())
    return false;
  skin = choose_skin(p->app);
  return true;
}

void check_terminal(const Plan *p) {
  const Release *r = p->app.release;
  if (!r->interactive || !*r->questions[CONFIRM])
    die("this release was built without interactive installation");
  if (!prompt_supported(p))
    die("--interactive requires a supported human terminal");
}

static void heading(const char *message) {
  accent(stderr, term, skin.color[1]);
  fprintf(stderr, "\n%s %s\033[0m\n", term.unicode ? skin.symbol : ">",
          message);
}

// Read an entire canonical line. A prefix of a long answer must never commit.
static int choice(const char *label, int max) {
  for (;;) {
    fprintf(stderr, "  %s ", label);
    fflush(stderr);
    char line[32];
    if (!fgets(line, sizeof line, stdin) || !strchr(line, '\n'))
      return -1;
    line[strcspn(line, "\r\n")] = 0;
    if (!strcasecmp(line, "q") || !strcasecmp(line, "quit"))
      return -1;
    if (!*line)
      return 0;
    if (!max) {
      if (!strcasecmp(line, "y") || !strcasecmp(line, "yes"))
        return 1;
      if (!strcasecmp(line, "n") || !strcasecmp(line, "no"))
        return 0;
    } else if (!line[1] && line[0] >= '0' && line[0] <= '0' + max)
      return line[0] - '0';
    fputs("  Invalid choice. Enter q to cancel.\n", stderr);
  }
}

bool report_consent(const Plan *p, const char *category) {
  const Release *r = p->app.release;
  if (!r->interactive || !*r->questions[REPORT] || !prompt_supported(p))
    return false;
  heading(r->questions[REPORT]);
  fprintf(stderr,
          "  Send error category '%s', version %s, OS and coarse timings to\n  "
          "%s? The server can see your IP address.\n",
          category, r->version, r->endpoint);
  return choice("Send [y/N]", 0) == 1;
}

// Inspect executable paths only. Running discovered programs could execute
// an untrusted wrapper even when the user ultimately declines installation.
static bool discover(const char *tool, bool show) {
  const char *path = getenv("PATH");
  if (!path)
    return false;
  unsigned found = 0;
  while (*path && found < 8) {
    size_t n = strcspn(path, IsWindows() ? ";" : ":");
    char file[1024];
    struct stat st;
    bool absolute = *path == '/' || (IsWindows() && n > 2 && path[1] == ':' &&
                                     (path[2] == '/' || path[2] == '\\'));
    if (absolute && n < sizeof file &&
        (size_t)snprintf(file, sizeof file, "%.*s/%s%s", (int)n, path, tool,
                         IsWindows() ? ".exe" : "") < sizeof file &&
        !stat(file, &st) && S_ISREG(st.st_mode) && !access(file, X_OK)) {
      if (!show)
        return true;
      bool safe = true;
      for (const unsigned char *p = (const unsigned char *)file; *p; p++)
        if (*p < 32 || *p == 127)
          safe = false;
      if (safe) {
        if (!found)
          heading("Already on PATH");
        fprintf(stderr, "  %s\n", file);
        found++;
      }
    }
    path += n;
    if (*path)
      path++;
  }
  if (found)
    fputs("  Earlier PATH entries take precedence. Cleanup only moves selected "
          "installations.\n",
          stderr);
  return found != 0;
}

// A manager can resolve a different artifact. Offer instructions separately,
// never execute tools discovered through PATH or silently drop ZIP policy.
static bool method(Plan *p) {
  const Release *r = p->app.release;
  if (!*r->questions[METHOD])
    return true;
  heading(r->questions[METHOD]);
  fprintf(stderr, "  1  Install %s  [%s]\n", r->name,
          p->archive ? "local ZIP"
          : !strncmp(p->app.asset->url, "https://github.com/", 19)
              ? "GitHub ZIP"
              : "HTTPS ZIP");
  int count = 1, mise = 0, apt = 0;
  if (!strcmp(r->name, "Elide") && !p->archive && !p->require_attestation &&
      p->home) {
    if (discover("mise", false))
      fprintf(stderr, "  %d  Show mise instructions and exit\n",
              mise = ++count);
    if (IsLinux() && discover("apt-get", false))
      fprintf(stderr, "  %d  Show apt-get instructions and exit\n",
              apt = ++count);
  }
  int n = choice("Choose [1] or q to cancel", count);
  if (n < 0) {
    fputs("Cancelled. No changes made.\n", stderr);
    return false;
  }
  if (n && n == mise)
    printf("mise use -g github:elide-dev/elide@%s\n", r->version);
  else if (n && n == apt)
    puts(
        "Configure the Elide repository from "
        "https://elide.help/docs/installation/packages\napt-get install elide");
  else
    return true;
  puts("The package manager controls version selection and verification. No "
       "changes made.");
  return false;
}

static bool enabled(const Plan *p) {
  return p->interactive && p->home &&
         (*p->home == '/' || (IsWindows() && p->home[0] && p->home[1] == ':' &&
                              (p->home[2] == '/' || p->home[2] == '\\'))) &&
         *p->app.release->questions[CLEANUP];
}

static const char *base(const char *path) { return strrchr(path, '/') + 1; }

bool record_install(const Plan *p, const char *root) {
  if (!enabled(p))
    return true;
  char file[1200];
  if ((size_t)snprintf(file, sizeof file, "%s/.install-receipt", root) >=
      sizeof file)
    return false;
  int fd = open(file, O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (fd < 0)
    return false;
  char data[256];
  int n = snprintf(data, sizeof data, "Receipt 1\n%s\n%s\n",
                   p->app.release->name, base(p->prefix));
  bool ok = n > 0 && (size_t)n < sizeof data && write(fd, data, n) == n;
  return !close(fd) && ok;
}

// Manage only a direct child of HOME created by an earlier guided install.
// Recheck the receipt and directory identity just before moving it.
static bool receipt(const Plan *p, const char *path, struct stat *st) {
  char file[1200], data[256], expected[256];
  int len = snprintf(expected, sizeof expected, "Receipt 1\n%s\n%s\n",
                     p->app.release->name, base(path));
  if (len < 1 || (size_t)len >= sizeof expected)
    return false;
  struct stat marker;
  if (lstat(path, st) || !S_ISDIR(st->st_mode) || st->st_uid != geteuid() ||
      (size_t)snprintf(file, sizeof file, "%s/.install-receipt", path) >=
          sizeof file ||
      lstat(file, &marker) || !S_ISREG(marker.st_mode) ||
      marker.st_uid != geteuid() || marker.st_nlink != 1 ||
      marker.st_size != len)
    return false;
  int fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0)
    return false;
  ssize_t n = read(fd, data, sizeof data);
  close(fd);
  return n > 0 && n == marker.st_size && n == len && !memcmp(data, expected, n);
}

static bool previous(Plan *p) {
  if (!enabled(p))
    return true;
  DIR *d = opendir(p->home);
  if (!d)
    return true;
  const Release *r = p->app.release;
  char start[40], paths[9][1024];
  snprintf(start, sizeof start, ".%s-", r->name);
  unsigned n = 0;
  struct dirent *ent;
  while (n < 9 && (ent = readdir(d))) {
    const char *s = ent->d_name;
    if (strncmp(s, start, strlen(start)) || !token(s) ||
        !strcasecmp(s, base(p->prefix)))
      continue;
    char *file = paths[n];
    if (snprintf(file, 1024, "%s/%s", p->home, s) >= 1024)
      continue;
    struct stat st;
    if (receipt(p, file, &st))
      n++;
    else if (!lstat(file, &st) && S_ISDIR(st.st_mode))
      fprintf(stderr, "  Leaving unmanaged directory in place: %s\n", file);
  }
  closedir(d);
  if (n) {
    heading(r->questions[CLEANUP]);
    for (unsigned i = 0; i < n; i++)
      fprintf(stderr, "  %u  %s\n", i + 1, paths[i]);
    fputs("  Move one directory to a private backup in your home after "
          "installation.\n",
          stderr);
    int k = choice("Archive [0 to keep all]", n);
    if (k < 0)
      return false;
    if (k) {
      strcpy(p->previous, paths[k - 1]);
      struct stat st;
      if (!receipt(p, p->previous, &st))
        die("previous installation changed");
      p->device = st.st_dev;
      p->inode = st.st_ino;
    }
  }
  return true;
}

bool archive_previous(const Plan *p) {
  if (!*p->previous)
    return true;
  char backup[1024], to[1300];
  struct stat st;
  if (receipt(p, p->previous, &st) && st.st_dev == p->device &&
      st.st_ino == p->inode &&
      (size_t)snprintf(backup, sizeof backup, "%s/.%s-backup-XXXXXX", p->home,
                       p->app.release->name) < sizeof backup &&
      mkdtemp(backup)) {
    snprintf(to, sizeof to, "%s/%s", backup, base(p->previous));
    if (!rename(p->previous, to)) {
      printf("Previous installation moved to %s\n", to);
      return true;
    }
    rmdir(backup);
  }
  fprintf(stderr, "Could not archive %s\n", p->previous);
  return false;
}

// All prompts use the same terminal. Keep arbitrary file names out of the
// format strings and make the complete source and digest available for review.
static void detail(const char *key, const char *value) {
  accent(stderr, term, skin.color[2]);
  fprintf(stderr, "  %-12s\033[0m", key);
  if (14 + (int)strlen(value) > term.width)
    fputs("\n    ", stderr);
  fprintf(stderr, "%s\n", value);
}

static void review(const Plan *p) {
  const Release *r = p->app.release;
  const Asset *a = p->app.asset;
  char line[512];
  heading("Review installation");
  snprintf(line, sizeof line, "%s %s  /  %s-%s %s  /  %s %s", r->name,
           r->version, a->os, a->arch, a->cpu, a->flavor, a->format);
  detail("Build", line);
  if (a->entries)
    snprintf(line, sizeof line,
             "%.1f MiB ZIP  /  %.1f MiB expanded  /  %u entries",
             a->size / 1048576., a->expanded / 1048576., a->entries);
  else
    snprintf(line, sizeof line, "%.1f MiB %s", a->size / 1048576.,
             native_asset(a) ? a->format : "ZIP");
  detail("Size", line);
  if (a->entries)
    detail("Contents", a->roots);
  detail(p->archive ? "Local file" : "Download",
         p->archive ? p->archive : a->url);
  if (!p->archive) {
    snprintf(line, sizeof line, "TLS 1.3  /  %s", transport_policy());
    detail("Network", line);
  }
  detail("SHA-256", a->sha);
  detail("Installer", p->app.signed_stage ? "OpenPGP signature verified"
                                          : "Unsigned development build");
  if (r->attested) {
    snprintf(line, sizeof line, "%s @ %s%s", r->source, r->commit,
             p->app.signed_stage ? "" : " (untrusted keys)");
    detail("Provenance", line);
  } else
    detail("Provenance", "No upstream proof");
  if (native_asset(a)) {
    detail(publisher_type(a), a->publisher);
    if (*a->member)
      detail("Member", a->member);
    detail("Handoff", native_action(a));
    detail("Approval",
           "The graphical installer may request administrator approval.");
  } else {
    detail("Destination", p->prefix);
    detail("Integration", p->integration.summary);
  }
  if (*r->endpoint)
    detail("Reporting", p->report_success ? r->endpoint
                        : p->ask_failure  ? "Ask on failure only"
                                          : "Off");
  if (enabled(p))
    detail("Receipt", ".install-receipt for future cleanup");
  if (*p->previous)
    detail("Archive", p->previous);
}

bool questions(Plan *p) {
  const Release *r = p->app.release;
  accent(stderr, term, skin.color[0]);
  fprintf(stderr, "\n%s %s %s\033[0m  |  q to cancel\n",
          term.emoji     ? skin.emoji
          : term.unicode ? skin.symbol
                         : ">",
          r->name, r->version);
  if (native_asset(p->app.asset))
    goto confirm;
  if (*r->questions[CLEANUP] && !strcmp(r->name, "Elide"))
    discover("elide", true);
  if (!method(p))
    return false;
  struct stat target;
  if (!lstat(p->prefix, &target) || errno != ENOENT)
    die("destination must be new");
  if (*r->questions[PATH_CHANGE] && !p->integration.add_path) {
    heading(r->questions[PATH_CHANGE]);
    int k = choice("[y/N]", 0);
    if (k < 0)
      goto cancel;
    p->integration.add_path = k;
  }
  if (!integration_plan(&p->integration, p->prefix, r->name))
    exit(1);
  if (!previous(p))
    goto cancel;
confirm:
  review(p);
  heading(r->questions[CONFIRM]);
  if (choice("[y/N]", 0) == 1)
    return true;
cancel:
  fputs("Cancelled. No changes made.\n", stderr);
  return false;
}
