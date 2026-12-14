// Native test driver for code shared by the builder and signed stage.
#include "seal.h"
#include "skin.h"
#include "work.h"
#include <assert.h>

int jobs = 4;
atomic_int interrupted;
static Release release;
static Byte input[1 << 20];

bool parallel(void *(*worker)(void *), int n) {
  pthread_t group[MAX_JOBS];
  assert(n > 0 && n <= MAX_JOBS);
  for (int i = 0; i < n; i++)
    assert(!pthread_create(group + i, NULL, worker, NULL));
  for (int i = 0; i < n; i++)
    assert(!pthread_join(group[i], NULL));
  return true;
}

static size_t load(const char *path, void *dst, size_t capacity) {
  FILE *file = path ? fopen(path, "rb") : stdin;
  assert(file);
  size_t n = fread(dst, 1, capacity, file);
  assert(n && fgetc(file) == EOF && !ferror(file));
  assert(!fclose(file));
  return n;
}

static void render(void) {
  Frame f = {.app = {.release = &release, .asset = release.assets, .jobs = jobs},
             .term = {.height = 24, .interactive = true},
             .done = 32, .total = 64, .elapsed = 1, .phase_time = 1};
  const char *skins[] = {"aurora", "ember", "tide"};
  int depths[] = {16, 256, 1 << 24};
  for (int i = 0; i < 3; i++) {
    f.app.skin = skins[i];
    f.skin = choose_skin(f.app);
    f.term.colors = depths[i];
    f.term.unicode = i > 0;
    f.term.emoji = i == 2;
    for (f.phase = DOWNLOAD; f.phase <= INSTALL; f.phase++) {
      f.term.width = 24;
      assert(paint(&f, 0) == 1);
      f.term.width = 120;
      assert(paint(&f, 1) == 7);
    }
  }
}

int main(int argc, char **argv) {
  // An empty ZIP serves as the stage. package() appends the real sealed
  // descriptor and canonical replacement directory without executable code.
  static const Byte stage[22] = "PK\005\006";
  Config cfg = {.length = sizeof stage};
  size_t n = load(NULL, input, sizeof input);
  assert(argc >= 2);
  if (!strcmp(argv[1], "extract")) {
    assert(argc == 5);
    char descriptor[SLOT] = {0};
    load(argv[2], descriptor, sizeof descriptor - 1);
    parse_checked(descriptor, &release);
    Asset *a = release.assets;
    if (!unpack(input, n, NULL, a, false) ||
        !unpack(input, n, argv[3], a, false) ||
        !unpack(input, n, argv[4], a, false))
      die("archive rejected");
    return 0;
  }
  assert(argc >= 3);
  Byte key[SLOT];
  size_t length = load(argv[2], key, sizeof key);
  public_key(&cfg, key, length);
  if (!strcmp(argv[1], "package")) {
    assert(argc == 4);
    Envelope e = {0};
    prepare(stage, &cfg, &e, input, n);
    e.s = load(argv[3], e.sig, sizeof e.sig);
    validate(stage, &cfg, &e, &release);
    Byte *image = package(stage, &cfg, &e, &length);
    assert(fwrite(image, 1, length, stdout) == length);
    free(image);
    return 0;
  }
  assert(!strcmp(argv[1], "inspect") && argc == 3);
  inspect(input, n, &cfg, &release);
  assert(release.attested);
  render();
  printf("%s %s\n", release.name, release.version);
}
