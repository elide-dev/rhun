#pragma once
#include "terminal.h"
#include "ui.h"

typedef struct {
  const char *name, *symbol, *emoji;
  unsigned color[3];
} Skin;

typedef struct {
  Presentation app;
  Terminal term;
  Skin skin;
  Phase phase;
  size_t done, total;
  double elapsed, phase_time;
  bool retry, complete, local;
} Frame;

Skin choose_skin(Presentation);
int paint(const Frame *, int previous_lines);
void accent(FILE *, Terminal, unsigned rgb);
