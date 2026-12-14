#pragma once
#include <stdbool.h>
#include <string.h>
#include <strings.h>

// File and relative link names share the same portable component policy.
static inline bool archive_path(const char *p) {
  if (!*p || strspn(p, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ012"
                       "3456789._-+ ()/") != strlen(p))
    return false;
  for (const char *q = p;;) {
    size_t n = strcspn(q, "/");
    if (!n || q[n - 1] == '.' || q[n - 1] == ' ')
      return false;
    size_t stem = strcspn(q, "./");
    if ((stem == 3 &&
         (!strncasecmp(q, "con", 3) || !strncasecmp(q, "aux", 3) ||
          !strncasecmp(q, "prn", 3) || !strncasecmp(q, "nul", 3))) ||
        (stem == 4 &&
         (!strncasecmp(q, "com", 3) || !strncasecmp(q, "lpt", 3)) &&
         q[3] >= '0' && q[3] <= '9'))
      return false;
    if (!q[n])
      return true;
    q += n + 1;
  }
}
