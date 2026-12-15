// Drive the real terminal painter with a simulated signed preview. No package
// is downloaded and no signature or attestation is verified by this fixture.
#include "skin.h"

// Only paint() writes to this stream. Leave diagnostics on the real stderr.
FILE *rhun_stderr(void);
FILE *rhun_stderr(void) { return stdout; }

static Release release;
static char descriptor[SLOT];

static const Asset *example(void) {
  size_t n = fread(descriptor, 1, sizeof descriptor, stdin);
  if (ferror(stdin) || n == sizeof descriptor || memchr(descriptor, 0, n) ||
      !parse(descriptor, &release) || !release.proof)
    return NULL;
  for (unsigned i = 0; i < release.count; ++i) {
    const Asset *a = &release.assets[i];
    if (!a->component[0] && !strcmp(a->os, "macos") &&
        !strcmp(a->arch, "arm64") && !strcmp(a->flavor, "default") &&
        !strcmp(a->format, "txz") && a->entries)
      return a;
  }
  return NULL;
}

static void capture(const Asset *asset, const char *skin) {
  Frame frame = {
      .app = {.release = &release,
              .asset = asset,
              .skin = skin,
              .jobs = 8,
              .preview = true,
              .signed_stage = true},
      .term = {.colors = 1 << 24,
               .interactive = true,
               .unicode = true,
               .width = 80,
               .height = 24},
  };
  frame.skin = choose_skin(frame.app);
  puts(frame.skin.name);
  const struct {
    Phase phase;
    unsigned ticks;
    size_t total;
  } phases[] = {
      {DOWNLOAD, 36, asset->size},
      {VERIFY, 10, asset->size},
      {EXTRACT, 16, asset->entries},
      {INSTALL, 10, 1},
  };
  unsigned tick = 0;
  for (size_t i = 0; i < sizeof phases / sizeof *phases; ++i) {
    frame.phase = phases[i].phase;
    frame.total = phases[i].total;
    for (unsigned j = 0; j < phases[i].ticks; ++j, ++tick) {
      // Exactly 16 fps. A small binary offset keeps %.1f away from ties.
      frame.elapsed = tick / 16.0 + 1.0 / 1024;
      frame.phase_time = j / 16.0;
      frame.complete = frame.phase == INSTALL && j >= phases[i].ticks / 2;
      frame.done = frame.phase == INSTALL
                       ? frame.complete
                       : frame.total * j / (phases[i].ticks - 1);
      if (tick)
        putchar('\f');
      paint(&frame, 0);
    }
  }
}

int main(int argc, char **argv) {
  const Asset *asset = example();
  if (!asset) {
    fputs("Missing Elide macOS arm64 TXZ example or provenance\n", stderr);
    return 1;
  }
  release.attested = true;
  // The first capture uses the descriptor's default skin and RGB palette.
  capture(asset, NULL);
  for (int i = 1; i < argc; ++i) {
    putchar(0);
    capture(asset, argv[i]);
  }
  return fflush(stdout) || ferror(stdout);
}
