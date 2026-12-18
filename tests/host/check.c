// Native test driver for code shared by the builder and signed stage.
#include "guide.h"
#include "seal.h"
#include "skin.h"
#include "work.h"
#include <assert.h>
#include <stddef.h>
#include <stdlib.h>

int jobs = 4;
static int peak_workers;
int rhun_interrupted(void);
int rhun_interrupted(void) { return 0; }
static Release release;
static Byte input[3 << 20];

bool parallel(void *(*worker)(void *), int n) {
  pthread_t group[MAX_JOBS];
  assert(n > 0 && n <= jobs && n <= MAX_JOBS);
  if (n > peak_workers)
    peak_workers = n;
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
  Frame f = {
      .app = {.release = &release, .asset = release.assets, .jobs = jobs},
      .term = {.height = 24, .interactive = true},
      .done = 32,
      .total = 64,
      .elapsed = 1,
      .phase_time = 1};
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
      assert(paint(&f, 1) == 6);
    }
  }
}

// A generated case carries an independent inventory from Python's zipfile.
// Reuse the same process across successful and rejected plans. Inspect only.
static int generated(void) {
  unsigned count = 0, seed;
  size_t length, bytes, malformed, offset;
  char text[SLOT], copy[SLOT];
  while (scanf("%u %zu %zu %zu %zu", &seed, &length, &bytes, &malformed,
               &offset) == 5) {
    assert(getchar() == '\n' && length && length < sizeof text && bytes &&
           bytes <= sizeof input && malformed && malformed < sizeof text &&
           offset < bytes);
    assert(fread(text, 1, length, stdin) == length);
    assert(fread(input, 1, bytes, stdin) == bytes);
    text[length] = 0;
    memcpy(copy, text, length + 1);
    memset(&release, 0, sizeof release);
    assert(parse(text, &release) && release.count == 1);
    Asset *asset = release.assets;
    assert(asset->size == bytes);
    if (!unpack(input, bytes, NULL, asset, false)) {
      fprintf(stderr, "Unexpected rejection for seed %u\n", seed);
      return 1;
    }
    asset->expanded++;
    assert(!unpack(input, bytes, NULL, asset, false));
    asset->expanded--;
    input[offset] ^= 1;
    assert(!unpack(input, bytes, NULL, asset, false));
    input[offset] ^= 1;
    assert(unpack(input, bytes, NULL, asset, false));

    char *row = strchr(copy, '\n');
    assert(row && row[1]);
    row++;
    size_t row_len = strcspn(row, "\r\n");
    assert(row_len < sizeof copy - length);
    memcpy(copy + length, row, row_len);
    copy[length + row_len] = 0;
    assert(!parse(copy, &release));
    assert(fread(text, 1, malformed, stdin) == malformed);
    text[malformed] = 0;
    assert(!parse(text, &release));
    count++;
  }
  assert(feof(stdin));
  printf("%u\n", count);
  return 0;
}

bool rhun_layout_matches(const size_t *, size_t);
int main(int argc, char **argv) {
  const size_t layout[] = {sizeof(Config),
                           offsetof(Config, key),
                           sizeof(Envelope),
                           sizeof(Release),
                           offsetof(Release, assets),
                           sizeof(Asset),
                           offsetof(Asset, size),
                           offsetof(Asset, expanded),
                           sizeof(Presentation),
                           sizeof(Skin),
                           sizeof(Terminal),
                           sizeof(Frame),
                           offsetof(Frame, elapsed),
                           sizeof(Plan),
                           offsetof(Plan, previous),
                           offsetof(Plan, device),
                           sizeof(Integration)};
  assert(rhun_layout_matches(layout, sizeof layout / sizeof *layout));
  if (argc == 2 && !strcmp(argv[1], "generated"))
    return generated();
  // An empty ZIP serves as the stage. package() appends the real sealed
  // descriptor and canonical replacement directory without executable code.
  static const Byte stage[22] = "PK\005\006";
  Config cfg = {.length = sizeof stage};
  size_t n = load(NULL, input, sizeof input);
  assert(argc >= 2);
  if (!strcmp(argv[1], "extract")) {
    assert(argc >= 5 && argc <= 7);
    if (argc >= 6)
      jobs = atoi(argv[5]);
    char descriptor[SLOT] = {0};
    load(argv[2], descriptor, sizeof descriptor - 1);
    parse_checked(descriptor, &release);
    Asset *a = release.assets;
    if (!unpack(input, n, NULL, a, false) ||
        !unpack(input, n, argv[3], a, false) ||
        !unpack(input, n, argv[4], a, false))
      die("archive rejected");
    if (argc == 7)
      assert(peak_workers == atoi(argv[6]));
    else if (argc == 6)
      assert(peak_workers == (jobs == 1 ? 0 : jobs));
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
