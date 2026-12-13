#pragma once
#include <stdbool.h>

typedef struct {
  int colors; // 0 (plain text), 16, 256, or 1 << 24
  bool unicode, emoji, interactive;
  int width, height;
} Terminal;

Terminal terminal_detect(int fd);
