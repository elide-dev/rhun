// Compare the same policy on both sides of the C ABI in one actual APE.
#include "archive_path.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern bool zig_archive_path(const unsigned char *, size_t);

static void check(const char *path, bool expected) {
  bool c = archive_path(path);
  bool zig = zig_archive_path((const unsigned char *)path, strlen(path));
  if (c != expected || zig != expected) {
    fprintf(stderr, "Path %s expected %d, C %d, Zig %d\n", path, expected, c,
            zig);
    exit(1);
  }
}

int main(void) {
  static const struct {
    const char *name;
    bool valid;
  } parts[] = {{"a", true},
               {"bin", true},
               {"doc.tar", true},
               {".file", true},
               {"New folder (2)", true},
               {"C++", true},
               {"com10", true},
               {"console", true},
               {"lptx.log", true},
               {"A_b-3", true},
               {"", false},
               {"nul", false},
               {"com0", false},
               {"AUX.x", false},
               {"pRn", false},
               {"cOn.txt", false},
               {"lPt9.log", false},
               {"..", false},
               {"end.", false},
               {"space ", false},
               {"x:y", false}};
  char path[513];
  memset(path, 'a', sizeof path - 1);
  path[512] = 0;
  check(path, true);
  unsigned n = sizeof parts / sizeof parts[0];
  for (unsigned i = 0; i < n; ++i)
    check(parts[i].name, parts[i].valid);
  uint32_t state = 2026;
  unsigned runs = 100000;
  for (unsigned i = 0; i < runs; ++i) {
    size_t used = 0;
    bool valid = true;
    for (unsigned j = 0; j <= i % 8; ++j) {
      state = state * 1664525u + 1013904223u;
      unsigned k = state % n;
      int len = snprintf(path + used, sizeof path - used, "%s%s", j ? "/" : "",
                         parts[k].name);
      if (len < 0 || (size_t)len >= sizeof path - used)
        return 2;
      used += (size_t)len;
      valid &= parts[k].valid;
    }
    check(path, valid);
  }
  printf("C and Zig agreed with %u path expectations\n", runs + n + 1);
}
