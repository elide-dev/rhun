// Exercise all five slots with the same input, alternating algorithms.
#include "artifact_hash.h"
#include <stdio.h>
#include <string.h>

enum { MAX_INPUT = (1 << 20) + 73 };
static uint8_t buffer[MAX_INPUT + 1];

static bool check(const uint8_t *bytes, size_t length) {
  uint8_t single[2][32], split[32];
  for (unsigned i = 0; i < 5; ++i) {
    // Simulate cancellation and slot reuse with an unrelated algorithm.
    if (!artifact_init(i, !(i & 1)) || !artifact_update(i, bytes, 1) ||
        !artifact_init(i, i & 1) || !artifact_update(i, NULL, 0))
      return false;
  }
  if (!artifact_update(0, bytes, length) || !artifact_update(1, bytes, length) ||
      !artifact_update(4, bytes, length))
    return false;
  uint32_t seed = (uint32_t)length;
  for (size_t i = 0; i < length;) {
    seed = seed * 1664525u + 1013904223u;
    size_t chunk = 1 + (seed >> 20);
    if (chunk > length - i)
      chunk = length - i;
    if (!artifact_update(2, bytes + i, chunk) ||
        !artifact_update(3, bytes + i, chunk))
      return false;
    i += chunk;
  }
  for (unsigned i = 0; i < 2; ++i) {
    if (!artifact_final(i, single[i]) || !artifact_final(i + 2, split) ||
        memcmp(single[i], split, sizeof split) ||
        artifact_final(i, split) || artifact_update(i, bytes, 1))
      return false;
    if (!i && (!artifact_final(4, split) || memcmp(single[i], split, sizeof split)))
      return false;
    for (size_t j = 0; j < sizeof split; ++j)
      printf("%02x", single[i][j]);
    putchar(i ? '\n' : ' ');
  }
  return true;
}

int main(void) {
  if (artifact_init(5, false) || artifact_update(5, NULL, 0) ||
      artifact_final(5, buffer))
    return 1;
  printf("%s / %s\n", artifact_backend(false), artifact_backend(true));
  // The official BLAKE3 vectors repeat 0..250. Force unaligned block loads.
  for (size_t i = 0; i < MAX_INPUT; ++i)
    buffer[i + 1] = i % 251;
  size_t n;
  while (scanf("%zu", &n) == 1) {
    if (n > MAX_INPUT || !check(buffer + 1, n))
      return 1;
  }
  return ferror(stdin) || fflush(stdout);
}
