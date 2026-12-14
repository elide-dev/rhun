#pragma once
#include <stdbool.h>
#include <stddef.h>

// Zero initialize and set only the three option fields. Planning never writes.
typedef struct {
  bool add_path, reg;
  const char *shell;
  char summary[4096];
  char bin[2048], profile[1536], launcher[48];
  size_t home_len;
  bool path_explicit;
  const char *command;
  char target[2176];
} Integration;

bool integration_plan(Integration *, const char *prefix, const char *product);
bool integration_apply(const Integration *);
