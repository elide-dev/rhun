// Compiled into the portable builder. No Xcode tools or external templates
// are needed to customize both slices. Only the final packaging needs a Mac.
#include "builder.h"
#include "macos/payload.h"
#include <spawn.h>
#include <sys/wait.h>
#include <third_party/zlib/zlib.h>

asm(".pushsection .rodata\n"
    "apple_template:\n.incbin \"build/macos-stage.z\"\napple_end:\n"
    "apple_sign:\n.incbin \"scripts/macos/sign.sh\"\n.byte 0\n.popsection");
extern const Byte apple_template[], apple_end[];
extern char apple_sign[];

static Byte *customize(const Config *cfg, const Byte *image, size_t n,
                       uLongf *length) {
  *length = MAX_IMAGE;
  Byte *out = malloc(*length);
  if (!out || uncompress(out, length, apple_template,
                         apple_end - apple_template) != Z_OK)
    die("cannot unpack macOS template");
  if (n > MAC_CAPACITY)
    die("signed release exceeds macOS slot");
  unsigned patches = 0;
  for (size_t i = 0; i + sizeof(MacPayload) <= *length; i++) {
    if (memcmp(out + i, MAC_SLOT, sizeof MAC_SLOT))
      continue;
    if (i % _Alignof(MacPayload))
      die("misaligned macOS slot");
    for (size_t j = sizeof MAC_SLOT; j < sizeof(MacPayload); j++)
      if (out[i + j])
        die("invalid macOS slot");
    MacPayload *slot = (MacPayload *)(out + i);
    slot->cfg = *cfg;
    slot->size = n;
    memcpy(slot->image, image, n);
    i += sizeof(MacPayload) - 1;
    patches++;
  }
  if (patches != 2)
    die("expected a Universal 2 installer");
  return out;
}

static int package_apple(char *input, char *output, char *id, char *identity,
                         char *profile) {
  char *args[] = {"/bin/sh", "-c", apple_sign, "installer", input,
                  output,    id,   identity,   profile,     NULL};
  char *env[8] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C"};
  const char *keep[] = {"HOME", "USER", "LOGNAME", "TMPDIR"};
  unsigned index = 2;
  for (unsigned i = 0; i < sizeof keep / sizeof *keep; i++) {
    const char *value = getenv(keep[i]);
    if (value && asprintf(&env[index++], "%s=%s", keep[i], value) < 0)
      return 1;
  }
  pid_t child;
  if (posix_spawn(&child, args[0], NULL, NULL, args, env))
    return 1;
  int status;
  pid_t done;
  do
    done = waitpid(child, &status, 0);
  while (done < 0 && errno == EINTR);
  return done == child && WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

int build_macos(int argc, char **argv, const Config *cfg, const Byte *image,
                size_t n, const Release *r) {
  char *output = argv[4];
  bool raw = argc == 6 && !strcmp(argv[5], "--unsigned");
  bool local = argc == 8 && !strcmp(argv[7], "--ad-hoc");
  bool production = argc == 11 && !strcmp(argv[7], "--identity") &&
                    !strcmp(argv[9], "--notary-profile") &&
                    strcmp(argv[8], "-") && strcmp(argv[10], "-");
  if (!raw && ((!local && !production) || strcmp(argv[5], "--id")))
    die("expected --unsigned or --id BUNDLE_ID followed by --ad-hoc or "
        "--identity NAME --notary-profile PROFILE");
  if (!raw && !IsXnu())
    die("macOS signing requires a Mac with Xcode");
  bool mac = false;
  for (unsigned i = 0; i < r->count; i++)
    if (!strcmp(r->assets[i].os, "macos"))
      mac = true;
  if (!mac)
    die("no macOS distribution in signed release");
  uLongf length;
  Byte *data = customize(cfg, image, n, &length);
  if (raw) {
    if (!write_new(output, data, length, 0600))
      die("cannot write unsigned Mach-O (already exists?)");
    puts("Unsigned Mach-O for signing only. Do not distribute.");
    return 0;
  }
  char dir[] = "/tmp/rhun-mac-XXXXXX", input[64];
  if (!mkdtemp(dir))
    die("cannot create private macOS staging directory");
  snprintf(input, sizeof input, "%s/Installer", dir);
  bool saved = write_new(input, data, length, 0600);
  free(data);
  int status =
      saved ? package_apple(input, output, argv[6], local ? "-" : argv[8],
                            local ? "-" : argv[10])
            : 1;
  bool clean = !saved || !unlink(input);
  if (rmdir(dir) || !clean)
    die("cannot clean up macOS staging directory");
  if (status)
    die("macOS packaging failed");
  printf("%s %s | %s | %s\n", r->name, r->version,
         local ? "ad hoc (local testing only)" : "Developer ID + notarized",
         output);
  return 0;
}
