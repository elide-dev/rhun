#include "guide.h"
#include "report.h"
#include "sandbox.h"
#include "seal.h"
#include "transport.h"
#include "work.h"
#include <ctype.h>
#ifdef RHUN_MACOS
#include "macos/payload.h"
#include <removefile.h>
#else
#include <libc/x/x.h>
#endif
#include <mbedtls/sha256.h>
#include <poll.h>
#include <signal.h>
#include <sys/mman.h>
#include <time.h>

#ifndef RHUN_MACOS
asm(".pushsection .rodata\nlicenses:\n.incbin \"build/curl-8.24.0/COPYING\"\n"
    ".incbin \"build/tls/LICENSE\"\n.byte 0\n.popsection");
static volatile Config settings = {.stamp = STAMP};
#endif
extern char licenses[];
static Release r;

static char tmp[1024], native_path[1100];
int jobs;
// A signal can reach any thread. Only the main thread cleans up, once the
// transfer and extraction workers have stopped using the mapped archive.
atomic_int interrupted;
static void interrupt(int sig) { interrupted = sig; }
static void watch_interrupts(void) {
  struct sigaction sa = {.sa_handler = interrupt};
  sigemptyset(&sa.sa_mask);
  sigaction(SIGINT, &sa, NULL);
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGHUP, &sa, NULL);
}
static void check_interrupt(void) {
  int sig = interrupted;
  if (sig) {
    ui_finish(false);
    fprintf(stderr, "Cancelled.\n");
    exit(128 + sig);
  }
}
static void failure(const char *message) {
  check_interrupt();
  ui_finish(false);
  die(message);
}
// A short FIFO read must return to the cancellation check before waiting for
// more bytes. Bound the wait in case a signal arrives just before poll().
static ssize_t read_archive_chunk(int src, bool fifo, void *dst, size_t size) {
  struct pollfd input = {src, POLLIN, 0};
  for (;;) {
    check_interrupt();
    if (fifo) {
      int ready = poll(&input, 1, 100);
      if (!ready || (ready < 0 && errno == EINTR))
        continue;
      if (ready < 0)
        return -1;
    }
    ssize_t n = read(src, dst, size);
    if (n >= 0 || (errno != EINTR && !(fifo && errno == EAGAIN)))
      return n;
  }
}
bool parallel(void *(*fn)(void *), int n) {
  pthread_t t[MAX_JOBS];
  int i = 0;
  for (; i < n; i++)
    if (pthread_create(t + i, NULL, fn, (void *)(intptr_t)i))
      break;
  bool ok = i == n;
  while (i)
    pthread_join(t[--i], NULL);
  return ok;
}
static int fd = -1;
static unsigned char *buf = MAP_FAILED;
static size_t mapped;
static bool remove_native(void) {
  // A failed detach can leave a live filesystem under tmp. Never recurse.
  char cancel[1120];
  snprintf(cancel, sizeof cancel, "%s.cancel", native_path);
  bool ok = !unlink(cancel) || errno == ENOENT;
  if (unlink(native_path) && errno != ENOENT)
    ok = false;
  if (rmdir(tmp))
    ok = false;
  if (!ok)
    fprintf(stderr, "Native staging cleanup incomplete in %s\n", tmp);
  *tmp = 0;
  return ok;
}
static void cleanup(void) {
  if (buf != MAP_FAILED)
    munmap(buf, mapped);
  if (fd >= 0)
    close(fd);
  if (*tmp && *native_path)
    remove_native();
  else if (*tmp)
#ifdef RHUN_MACOS
    removefile(tmp, NULL, REMOVEFILE_RECURSIVE);
#else
    rmrf(tmp);
#endif
}
static bool avx2(void) {
#if defined(RHUN_MACOS) && defined(__x86_64__)
  return __builtin_cpu_supports("avx2");
#elif defined(__x86_64__)
  if (X86_HAVE(AVX2) && X86_HAVE(AVX) && X86_HAVE(OSXSAVE)) {
    unsigned lo, hi;
    asm volatile("xgetbv" : "=a"(lo), "=d"(hi) : "c"(0));
    return (lo & 6) == 6;
  }
#endif
  return false;
}
static void verify(Asset *a, const unsigned char *data) {
  unsigned char hash[32];
  char hex[65];
  ui_phase(VERIFY, a->size);
  mbedtls_sha256_context ctx;
  mbedtls_sha256_init(&ctx);
  if (mbedtls_sha256_starts(&ctx, 0))
    failure("SHA-256 failed");
  for (size_t i = 0; i < a->size;) {
    check_interrupt();
    size_t n = a->size - i;
    if (n > 1 << 20)
      n = 1 << 20;
    if (mbedtls_sha256_update(&ctx, data + i, n))
      failure("SHA-256 failed");
    i += n;
    ui_update(i);
  }
  if (mbedtls_sha256_finish(&ctx, hash))
    failure("SHA-256 failed");
  mbedtls_sha256_free(&ctx);
  for (int i = 0; i < 32; i++)
    snprintf(hex + i * 2, 3, "%02x", hash[i]);
  if (strcmp(hex, a->sha))
    failure("SHA-256 mismatch");
}
#ifdef REQUIRE_SIGNATURE
static int handoff(Asset *asset, bool verify_only) {
  if (munmap(buf, mapped))
    failure("cannot release payload mapping");
  buf = MAP_FAILED;
  if (fsync(fd))
    failure("cannot flush native payload");
  int closed = close(fd);
  fd = -1;
  if (closed)
    failure("cannot close native payload");
  check_interrupt();
  ui_finish(true);
  fprintf(stderr, "SHA-256 verified. Checking native publisher.\n");
  if (!verify_only)
    fprintf(
        stderr,
        "After verification, use the native installer to finish or cancel.\n");
  int status = native_run(asset, native_path, verify_only);
  bool clean = remove_native();
  check_interrupt();
  if (status == 3) {
    fprintf(stderr, "Native installation cancelled.\n");
    return 130;
  }
  if (status == 1)
    failure("native publisher verification failed");
  report_phase(INSTALL_ERROR);
  if (status == 4 || !clean)
    failure("cannot complete native installer cleanup");
  if (status < 0)
    failure("cannot run the system verification helper");
  if (status != 0 &&
      (status != 5 || verify_only || strcmp(asset->format, "msi")))
    failure("native installer failed");
  if (verify_only)
    fprintf(stderr, "Native publisher verified. No installer launched.\n");
  else {
    puts("Native installer handoff finished.");
    if (status == 5)
      puts("Windows Installer reported a restart is required or in progress.");
    report_phase(SUCCESS);
  }
  return 0;
}
#endif

static bool absolute_temp(const char *s) {
  if (!IsWindows())
    return *s == '/';
  return (s[0] == '/' && isalpha((unsigned char)s[1]) && s[2] == '/') ||
         (isalpha((unsigned char)s[0]) && s[1] == ':' &&
          (s[2] == '/' || s[2] == '\\'));
}

static int number(char *s) {
  char *end;
  long n = strtol(s, &end, 10);
  if (*end || n < 1 || n > 10000000)
    die("invalid positive number");
  return n;
}
int main(int argc, char **argv) {
#ifdef RHUN_MACOS
  macos_inspect(&r);
#else
  Config cfg = settings;
  int self = open(GetProgramExecutableName(), O_RDONLY);
  struct stat info;
  if (self < 0 || fstat(self, &info) || info.st_size <= 0 ||
      info.st_size > MAX_IMAGE)
    die("cannot read installer for verification");
  Byte *image = mmap(NULL, info.st_size, PROT_READ, MAP_PRIVATE, self, 0);
  if (image == MAP_FAILED)
    die("cannot map installer");
  inspect(image, info.st_size, &cfg, &r);
  munmap(image, info.st_size);
  close(self);
#endif
#ifdef REQUIRE_SIGNATURE
  fprintf(stderr, "OpenPGP signature and stage SHA-256 verified\n");
  if (r.attested)
    fprintf(stderr, "Upstream build signatures and GitHub provenance verified "
                    "against signed keys\n");
#else
  fprintf(stderr, "Unsigned development installer\n");
#endif
#ifdef RHUN_MACOS
  if ((argc == 2 && !strcmp(argv[1], "--gui")) ||
      ((argc == 1 || (argc == 2 && !strncmp(argv[1], "-psn_", 5))) &&
       macos_bundle()))
    return macos_gui(&r);
#endif
  const char *os = IsWindows() ? "windows"
                   : IsXnu()   ? "macos"
                   : IsLinux() ? "linux"
                               : "unsupported";
#ifdef __aarch64__
  const char *arch = "arm64";
#else
  const char *arch = "amd64";
#endif
  enum {
    INSTALL_MODE,
    HELP,
    VERSION,
    LIST,
    PLAN,
    PREVIEW,
    LICENSES,
    FILES,
    VERIFY_ONLY
  } mode = INSTALL_MODE;
  bool allow_reports = false, no_reports = false;
  bool require_sandbox = false, allow_native = false;
  bool selected = false, json = false, no_proxy = false;
  const char *variant = "default", *prefix = NULL, *archive = NULL,
             *proxy = NULL;
  Plan plan = {.app = {
                   .release = &r,
#ifdef REQUIRE_SIGNATURE
                   .signed_stage = true,
#endif
               }};
  Presentation *app = &plan.app;
  const char *skin = getenv("RHUN_SKIN");
  if (skin && valid_skin(skin))
    app->skin = skin;
  double mbps = 0;
  jobs = sysconf(_SC_NPROCESSORS_ONLN);
  if (jobs < 1)
    jobs = 1;
  if (jobs > 8)
    jobs = 8;
  for (int i = 1; i < argc; i++) {
    const char *arg = argv[i];
    int action = INSTALL_MODE;
    if (!strcmp(arg, "--help") || !strcmp(arg, "-h"))
      action = HELP;
    else if (!strcmp(arg, "--version"))
      action = VERSION;
    else if (!strcmp(arg, "--licenses"))
      action = LICENSES;
    else if (!strcmp(arg, "--list"))
      action = LIST;
    else if (!strcmp(arg, "--plan") || !strcmp(arg, "--dry-run"))
      action = PLAN;
    else if (!strcmp(arg, "--list-files"))
      action = FILES;
    else if (!strcmp(arg, "--verify-only"))
      action = VERIFY_ONLY;
    else if (!strcmp(arg, "--preview"))
      action = PREVIEW;
    else if (!strcmp(arg, "--telemetry"))
      allow_reports = true;
    else if (!strcmp(arg, "--no-telemetry"))
      no_reports = true;
    else if (!strcmp(arg, "--interactive"))
      plan.interactive = true;
    else if (!strcmp(arg, "--allow-native"))
      allow_native = true;
    else if (!strcmp(arg, "--require-sandbox"))
      require_sandbox = true;
    else if (!strcmp(arg, "--require-attestation"))
      plan.require_attestation = true;
    else if (!strcmp(arg, "--plain"))
      app->plain = true;
    else if (!strcmp(arg, "--json"))
      json = true;
    else if (!strcmp(arg, "--add-path"))
      plan.integration.add_path = true;
    else if (!strcmp(arg, "--register"))
      plan.integration.reg = true;
    else if (!strcmp(arg, "--no-proxy"))
      no_proxy = true;
    else if (!strcmp(arg, "--skin") || !strcmp(arg, "--shell") ||
             !strcmp(arg, "--proxy") || !strcmp(arg, "--prefix") ||
             !strcmp(arg, "--archive") || !strcmp(arg, "--jobs") ||
             !strcmp(arg, "--mbps")) {
      if (++i >= argc || !*argv[i] || !strncmp(argv[i], "--", 2) ||
          !strcmp(argv[i], "-h"))
        die("expected a value after option (see --help)");
      char *value = argv[i];
      for (unsigned char *p = (unsigned char *)value; *p; p++)
        if (*p < 32 || *p == 127)
          die("control character in option value");
      if (!strcmp(arg, "--skin")) {
        if (!valid_skin(value))
          die("expected --skin aurora, ember or tide");
        app->skin = value;
      } else if (!strcmp(arg, "--shell"))
        plan.integration.shell = value;
      else if (!strcmp(arg, "--proxy"))
        proxy = value;
      else if (!strcmp(arg, "--prefix"))
        prefix = value;
      else if (!strcmp(arg, "--archive"))
        archive = value;
      else if (!strcmp(arg, "--jobs"))
        jobs = number(value);
      else
        mbps = number(value);
    } else if (!strncmp(arg, "--", 2) && !selected) {
      for (unsigned k = 0; k < r.count; k++)
        if (!strcmp(arg + 2, r.assets[k].flavor))
          selected = true;
      if (!selected)
        die("unknown option or variant (see --help)");
      variant = arg + 2;
    } else
      die("unknown option or conflicting variants (see --help)");
    if (action) {
      if (mode)
        die("choose a single action (see --help)");
      mode = action;
    }
  }
  if (jobs < 1 || jobs > MAX_JOBS)
    die("invalid job count (1 to 16)");
  if (json && mode != PLAN)
    die("--json requires --plan");
  if (plan.interactive && mode != INSTALL_MODE)
    die("--interactive is only for installation");
  if (plan.require_attestation && (!app->signed_stage || !r.attested))
    die("--require-attestation needs a signed installer and verified upstream "
        "provenance");
  // Record terminal eligibility before a Linux plan closes its input.
  plan.archive = archive;
  if (mode == INSTALL_MODE || mode == PLAN)
    report_policy(&plan, allow_reports, no_reports);
  if (require_sandbox && mode != PLAN)
    die("--require-sandbox requires --plan or --dry-run");
  if (mode == PLAN) {
    plan.sandbox = sandbox_plan(require_sandbox);
    if (!plan.sandbox)
      die("cannot enforce the requested plan sandbox");
  }
  if (mode == HELP) {
    help(*app);
    return 0;
  }
  if (mode == VERSION) {
    printf("%s %s\n", r.name, r.version);
    return 0;
  }
  if (mode == LIST) {
    distributions(&r);
    return 0;
  }
  if (mode == LICENSES) {
    puts(licenses);
    return 0;
  }
  if (plan.interactive)
    check_terminal(&plan);
  if (!transport_configure(proxy, no_proxy))
    die("invalid proxy options (use --proxy http[s]://host[:port] or "
        "--no-proxy)");
  bool readonly = mode == FILES || mode == VERIFY_ONLY;
  bool fast = avx2();
  Asset *compressed = NULL, *stored = NULL;
  bool tuned = false;
  for (unsigned i = 0; i < r.count; i++) {
    Asset *a = &r.assets[i];
    if (strcmp(os, a->os) || strcmp(arch, a->arch) ||
        strcmp(variant, a->flavor) || (!fast && strcmp(a->cpu, "base")))
      continue;
    bool optimized = !strcmp(a->cpu, "avx2");
    if (tuned && !optimized)
      continue;
    if (!tuned && optimized) {
      compressed = stored = NULL;
      tuned = true;
    }
    if (!strcmp(a->format, "store"))
      stored = a;
    else
      compressed = a;
  }
  Asset *best = compressed ? compressed : stored;
  if (compressed && stored) {
    signal(SIGPIPE, SIG_IGN);
    if (!mbps)
      mbps = (mode == PLAN || mode == PREVIEW || archive || plan.interactive)
                 ? 100
                 : sample_mbps(compressed);
    // Estimate sequential transfer + decode using conservative per-core MB/s.
    double deflate = compressed->size * (8.0 / mbps + 1.0 / (jobs * 100));
    double copy = stored->size * (8.0 / mbps + 1.0 / (jobs * 1500));
    if (copy < deflate)
      best = stored;
  }
  if (!best)
    die("unsupported host or variant (see --help)");
  bool native = native_asset(best);
  if (allow_native && !native)
    die("--allow-native requires a native distribution");
  if (native) {
    if (!app->signed_stage)
      die("native installers require a signed descriptor");
    if (prefix || plan.integration.add_path || plan.integration.reg ||
        plan.integration.shell || mode == FILES || mbps)
      die("ZIP options do not apply to native installers (see --help)");
    if (mode == INSTALL_MODE && !allow_native)
      die("review --plan first, then use --allow-native to open the graphical "
          "installer");
  }
  app->asset = best;
  app->jobs = jobs;
  app->preview = mode == PREVIEW;
  if (app->preview) {
    if (!ui_start(*app))
      printf("%s %s | %s-%s | simulated preview\n", r.name, r.version, os,
             arch);
    fflush(stdout);
    ui_preview(best->size);
    return 0;
  }
  bool animated = false;
  struct stat st;
  char dest[901];
  if (mode == INSTALL_MODE && (plan.report_success || plan.report_failure))
    fprintf(stderr,
            "Install reporting to %s includes result, version, OS and timings. "
            "Disable with --no-telemetry or INSTALLER_TELEMETRY=0.\n",
            r.endpoint);
  if (native && (mode == PLAN || mode == INSTALL_MODE)) {
    if (mode == PLAN) {
      describe(&plan, json);
      return 0;
    }
    if (plan.interactive) {
      if (!questions(&plan))
        return 0;
    } else
      describe(&plan, false);
    report_begin(&plan);
  }
  if (readonly || native) {
    watch_interrupts();
    const char *base = getenv("TMPDIR");
    if (!base || !*base)
      base = IsWindows() ? getenv("TEMP") : "/tmp";
    if (!base || !*base || (native && !absolute_temp(base)) ||
        (size_t)snprintf(tmp, sizeof tmp, "%s/install-XXXXXX", base) >=
            sizeof tmp ||
        !mkdtemp(tmp))
      die("cannot create private verification directory");
    if (native)
      snprintf(native_path, sizeof native_path, "%s/payload.%s", tmp,
               best->format);
    if (readonly)
      app->plain = true;
    ui_start(*app);
  } else {
    if (!prefix) {
      plan.home = getenv("HOME");
      if (!plan.home || !*plan.home)
        plan.home = getenv("USERPROFILE");
      if (!plan.home || !*plan.home ||
          (size_t)snprintf(dest, sizeof dest, "%s/.%s-%s-%s", plan.home, r.name,
                           r.version, variant) >= sizeof dest)
        die("specify --prefix");
      prefix = dest;
    }
    if (!*prefix || strlen(prefix) > 900)
      die("invalid prefix");
    for (const unsigned char *p = (const unsigned char *)prefix; *p; p++)
      if (*p < 32 || *p == 127)
        die("control character in prefix");
    plan.prefix = prefix;
    if (plan.interactive) {
      if (!questions(&plan))
        return 0;
      report_begin(&plan);
    } else {
      if (mode != PLAN)
        report_begin(&plan);
      if (!integration_plan(&plan.integration, prefix, r.name))
        return 1;
      if (mode == PLAN) {
        describe(&plan, json);
        return 0;
      }
    }
    if (!plan.interactive &&
        (plan.integration.reg || plan.integration.add_path))
      fprintf(stderr, "%s\n", plan.integration.summary);
    animated = ui_start(*app);
    if (!animated && !plan.interactive)
      describe(&plan, false);
    if (!lstat(prefix, &st) || errno != ENOENT)
      failure("destination must be new");
    watch_interrupts();
    snprintf(tmp, sizeof tmp, "%s.install-XXXXXX", prefix);
    if (!mkdtemp(tmp))
      failure("cannot stage beside destination");
  }
  atexit(cleanup);
  check_interrupt();
  char path[1100], root[1100];
  if (native)
    strcpy(path, native_path);
  else
    snprintf(path, sizeof path, "%s/payload", tmp);
  snprintf(root, sizeof root, "%s/tree", tmp);
  fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
  if (fd < 0 || ftruncate(fd, best->size))
    failure("cannot allocate payload");
  mapped = best->size;
  buf = mmap(NULL, best->size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (buf == MAP_FAILED)
    failure("cannot map payload");
  signal(SIGPIPE, SIG_IGN);
  report_phase(archive ? VERIFY_ERROR : DOWNLOAD_ERROR);
  ui_phase(archive ? READ_ARCHIVE : DOWNLOAD, best->size);
  check_interrupt();
  if (archive) {
    int src = open(archive, O_RDONLY);
    if (src < 0)
      failure("cannot open local archive");
    bool fifo = !IsWindows() && !fstat(src, &st) && S_ISFIFO(st.st_mode);
    for (size_t i = 0; i < best->size;) {
      size_t n = best->size - i;
      if (n > 1 << 20)
        n = 1 << 20;
      ssize_t got = read_archive_chunk(src, fifo, buf + i, n);
      if (got <= 0)
        failure("wrong archive length or read error");
      i += got;
      ui_update(i);
    }
    unsigned char extra;
    if (read_archive_chunk(src, fifo, &extra, 1) != 0)
      failure("wrong archive length or read error");
    close(src);
  } else if (!fetch(best, buf))
    failure("download failed");
  report_phase(VERIFY_ERROR);
  verify(best, buf);
#ifdef REQUIRE_SIGNATURE
  if (native)
    return handoff(best, readonly);
#endif
  if (readonly) {
    if (!unpack(buf, best->size, NULL, best, mode == FILES))
      failure("invalid archive or inventory mismatch");
    check_interrupt();
    fprintf(stderr, "SHA-256 and ZIP inventory verified\n");
    return fflush(stdout) || ferror(stdout) ? 1 : 0;
  }
  if (!animated) {
    puts("SHA-256 verified");
    fflush(stdout);
  }
  report_phase(EXTRACT_ERROR);
  if (mkdir(root, 0700) || !unpack(buf, best->size, root, best, false))
    failure("invalid archive or extraction error");
  report_phase(INSTALL_ERROR);
  if (!record_install(&plan, root))
    failure("cannot record installation");
  ui_phase(INSTALL, 1);
  // Once published, finish the requested integration steps as one operation.
  check_interrupt();
  if (!lstat(prefix, &st) || errno != ENOENT || rename(root, prefix))
    failure("cannot publish installation");
  ui_finish(true);
  if (animated)
    puts("SHA-256 verified");
  printf("Installed %s in %s\n", r.name, prefix);
  report_phase(INTEGRATION_ERROR);
  if (!integration_apply(&plan.integration) || !archive_previous(&plan)) {
    fprintf(stderr, "The installed files were kept in %s.\n", prefix);
    return 1;
  }
  report_phase(SUCCESS);
  return 0;
}
