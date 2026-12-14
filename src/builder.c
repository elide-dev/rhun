#include "cdn.h"
#include "builder.h"
#include <spawn.h>
#include <sys/wait.h>
asm(".pushsection .rodata\n"
    "stage:\n.incbin \"build/stage.exe\"\nendstage:\n"
    "sealed:\n.incbin \"build/signed-stage.exe\"\nendsealed:\n.popsection");
extern const Byte stage[], endstage[], sealed[], endsealed[];
static Envelope envelope;
static Release release;
static Byte raw[SLOT];

static size_t readfile(const char *name, Byte *data, size_t cap) {
  FILE *f = name ? fopen(name, "rb") : stdin;
  if (!f)
    die("cannot open input");
  size_t n = fread(data, 1, cap, f);
  if (!n || fgetc(f) != EOF || ferror(f))
    die("empty, unreadable or oversized input");
  if (name)
    fclose(f);
  return n;
}
bool write_new(const char *name, const Byte *data, size_t len, int mode) {
  int fd = open(name, O_CREAT | O_EXCL | O_WRONLY, mode);
  if (fd < 0)
    return false;
  bool ok = write(fd, data, len) == (ssize_t)len;
  if (close(fd) || !ok) {
    unlink(name);
    return false;
  }
  return true;
}
static void save(const char *name, const Byte *data, size_t len, int mode) {
  if (!write_new(name, data, len, mode))
    die("cannot create output (already exists?)");
}
static Byte *personalize(Config *cfg, bool sign) {
  const Byte *base = sign ? sealed : stage;
  size_t len = cfg->length = sign ? endsealed - sealed : endstage - stage;
  Byte *out = malloc(len);
  if (!out)
    die("out of memory");
  memcpy(out, base, len);
  int patches = 0;
  for (size_t i = 0; i + sizeof *cfg <= len; i++) {
    if (!memcmp(base + i, STAMP, sizeof(STAMP))) {
      memcpy(out + i, cfg, sizeof *cfg);
      i += sizeof *cfg - 1;
      patches++;
    }
  }
  if (patches != 2)
    die("expected one key slot per architecture");
  return out;
}
// Buffer the complete signed image before the first executable byte reaches
// disk. The installer reopens itself to check its APE and ZIP directory.
static int run_verified(const Byte *data, size_t size, char **args) {
  const char *base = getenv("TMPDIR");
  if (!base || !*base)
    base = IsWindows() ? getenv("TEMP") : "/tmp";
  char dir[1024], path[1100];
  if (!base || !*base || (base[0] != '/' && !(IsWindows() && base[1] == ':')) ||
      (size_t)snprintf(dir, sizeof dir, "%s/rhun-run-XXXXXX", base) >= sizeof dir ||
      !mkdtemp(dir))
    die("cannot create a private launcher directory");
  snprintf(path, sizeof path, "%s/install.exe", dir);
  int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0700);
  int result = 1;
  bool saved = fd >= 0 && write(fd, data, size) == (ssize_t)size;
  if (fd >= 0 && close(fd))
    saved = false;
  if (saved) {
    // Reuse the consumed builder arguments as argv slots. Never interpolate
    // paths or arguments into shell source.
    *--args = path;
    if (!IsWindows())
      *--args = "/bin/sh";
    int status;
    pid_t child;
    fflush(NULL);
    if (!posix_spawn(&child, *args, NULL, NULL, args, environ)) {
      pid_t finished;
      do
        finished = waitpid(child, &status, 0);
      while (finished < 0 && errno == EINTR);
      if (finished == child)
        result =
            WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    } else
      fprintf(stderr, "rhun: could not launch verified installer\n");
  } else
    fprintf(stderr, "rhun: could not save verified installer\n");
  if ((fd >= 0 && unlink(path)) || rmdir(dir)) {
    fprintf(stderr, "rhun: temporary launcher cleanup failed in %s\n", dir);
    if (!result)
      result = 1;
  }
  return result;
}

// Recognize this builder's exact unsigned or signed stage prior to emitting
// launchers. Authenticating the publisher itself requires --verify with an
// independently supplied key. An embedded key alone cannot provide that.
static void check_installer(const Byte *data, size_t n) {
  Config cfg = {.stamp = STAMP};
  Byte *image = personalize(&cfg, false);
  if (n < cfg.length || memcmp(data, image, cfg.length)) {
    size_t length = endsealed - sealed;
    if (n < length)
      die("invalid installer size");
    size_t i = 0;
    while (i + sizeof cfg <= length && memcmp(sealed + i, STAMP, sizeof(STAMP)))
      i++;
    if (i + sizeof cfg > length)
      die("missing key slot");
    Config candidate;
    memcpy(&candidate, data + i, sizeof candidate);
    public_key(&cfg, candidate.key, sizeof candidate.key);
    free(image);
    image = personalize(&cfg, true);
    if (memcmp(data, image, cfg.length))
      die("installer differs from this builder's stage");
  }
  free(image);
  inspect(data, n, &cfg, &release);
}

int main(int argc, char **argv) {
  if (argc == 2 && (!strcmp(argv[1], "--help") || !strcmp(argv[1], "-h"))) {
    puts("Rhun  |  Build and verify standalone installers\n"
         "\n  rhun.exe RELEASE.rhun OUTPUT.exe           Unsigned development "
         "build\n"
         "  rhun.exe --prepare PUBLIC.gpg RELEASE.rhun elide.run\n"
         "  rhun.exe --seal PUBLIC.gpg elide.run elide.run.sig OUTPUT.exe\n"
         "  rhun.exe --verify PUBLIC.gpg INSTALLER.exe\n"
#ifdef WITH_MACOS
         "  rhun.exe --macos PUBLIC.gpg INSTALLER.exe OUTPUT --id BUNDLE_ID\n"
         "    --identity NAME --notary-profile PROFILE   Sign and notarize a CLI, .app or .dmg\n"
         "    --ad-hoc                                  Local tests only\n"
         "  rhun.exe --macos PUBLIC.gpg INSTALLER.exe FILE --unsigned   For later signing\n"
#endif
         "  rhun.exe --run-stdin PUBLIC.gpg -- [OPTIONS] < INSTALLER.exe\n"
         "  rhun.exe --cdn BASE_URL PREFIX RELEASE.rhun NEW.rhun\n"
         "  rhun.exe --bootstrap BASE_URL PREFIX INSTALLER.exe NEW_DIR\n"
         "Use - for an empty CDN prefix. Run --cdn before signing.\n"
         "\nUse a trusted copy of the matching builder and public key.\n"
         "Sign elide.run between --prepare and --seal with GnuPG RSA/SHA-256.\n"
         "MSI, EXE, PKG and DMG releases require a signed descriptor and a "
         "publisher pin.\n"
         "The generated installer supports --help, --plan and --verify-only.");
    return 0;
  }
  if (argc == 6 && !strcmp(argv[1], "--cdn")) {
    size_t n = readfile(argv[4], raw, sizeof raw - 1);
    cdn_release(argv[2], argv[3], raw, n, argv[5]);
    return 0;
  }
  if (argc == 6 && !strcmp(argv[1], "--bootstrap")) {
    Byte *data = malloc(MAX_IMAGE);
    if (!data)
      die("out of memory");
    size_t n = readfile(argv[4], data, MAX_IMAGE);
    check_installer(data, n);
    bootstrap(argv[2], argv[3], data, n, argv[5]);
    return 0;
  }
  bool prep = argc == 5 && !strcmp(argv[1], "--prepare");
  bool seal = argc == 6 && !strcmp(argv[1], "--seal");
  bool verify = argc == 4 && !strcmp(argv[1], "--verify");
  bool stream =
      argc >= 4 && !strcmp(argv[1], "--run-stdin") && !strcmp(argv[3], "--");
  bool mac = argc >= 6 && !strcmp(argv[1], "--macos");
#ifndef WITH_MACOS
  if (mac)
    die("this builder lacks the macOS template (use the release builder)");
#endif
  bool sign = prep || seal || verify || stream || mac;
  if (!sign && (argc != 3 || argv[1][0] == '-'))
    die("usage: rhun.exe RELEASE OUTPUT.exe\n"
        "  --prepare PUBLIC.gpg RELEASE elide.run\n"
        "  --seal PUBLIC.gpg elide.run elide.run.sig OUTPUT.exe\n"
        "  --verify PUBLIC.gpg INSTALLER.exe\n"
        "  --run-stdin PUBLIC.gpg -- [OPTIONS] < INSTALLER.exe");
  Config cfg = {.stamp = STAMP};
  if (sign) {
    Byte packet[sizeof cfg.key];
    FILE *f = fopen(argv[2], "rb");
    if (!f)
      die("cannot open public key");
    size_t n = fread(packet, 1, sizeof packet, f);
    fclose(f);
    public_key(&cfg, packet, n);
  }
  Byte *image = personalize(&cfg, sign);
  const char *output = argv[argc - 1];
  if (verify || stream || mac) {
    Byte *candidate = malloc(MAX_IMAGE);
    if (!candidate)
      die("out of memory");
    size_t n = readfile(stream ? NULL : argv[3], candidate, MAX_IMAGE);
    if (n < cfg.length || memcmp(candidate, image, cfg.length))
      die("installer differs from trusted stage or key");
    inspect(candidate, n, &cfg, &release);
#ifdef WITH_MACOS
    if (mac)
      return build_macos(argc, argv, &cfg, candidate, n, &release);
#endif
    if (stream)
      return run_verified(candidate, n, argv + 4);
    puts("Verified stage and OpenPGP signature");
    return 0;
  }
  if (seal) {
    envelope.n = readfile(argv[3], envelope.run, SLOT - 1);
    envelope.s = readfile(argv[4], envelope.sig, MAX_SIG);
  } else {
    size_t n = readfile(argv[prep ? 3 : 1], raw, sizeof raw - 1);
    prepare(image, &cfg, &envelope, raw, n);
    if (prep) {
      if (memchr(raw, 0, n))
        die("invalid release descriptor");
      parse_checked((char *)raw, &release);
      save(output, envelope.run, envelope.n, 0600);
      return 0;
    }
  }
  validate(image, &cfg, &envelope, &release);
  size_t len;
  Byte *out = package(image, &cfg, &envelope, &len);
  save(output, out, len, 0700);
  printf("%s %s | %u distributions | %s | %s\n", release.name, release.version,
         release.count, seal ? "signed" : "unsigned", output);
}
