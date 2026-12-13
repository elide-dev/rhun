#pragma once
#include "release.h"

typedef enum { DOWNLOAD, READ_ARCHIVE, VERIFY, EXTRACT, INSTALL } Phase;
typedef struct {
  const Release *release;
  const Asset *asset;
  const char *skin;
  int jobs;
  bool preview, plain, signed_stage;
} Presentation;

bool ui_start(Presentation);
void ui_phase(Phase, size_t total);
void ui_update(size_t done);
void ui_retry(void);
void ui_finish(bool success);
void ui_preview(size_t bytes);
