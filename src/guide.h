#pragma once
#include "integration.h"
#include "ui.h"

typedef struct {
  Presentation app;
  Integration integration;
  const char *prefix, *archive, *home, *sandbox;
  bool interactive, require_attestation;
  bool report_success, report_failure, ask_failure;
  char previous[1024];
  uint64_t device;
  uint64_t inode;
  const char *origin;
  bool parents, replaces;
  uint32_t owned;
  bool path_implied, path_declined;
  const char *host_libc;
  uint32_t host_glibc;
  bool auto_variant;
} Plan;

void help(Presentation);
void distributions(const Release *);
void describe(const Plan *, bool json);
void check_terminal(const Plan *);
bool prompt_supported(const Plan *);
bool report_consent(const Plan *, const char *category);
bool questions(Plan *);
bool record_install(const Plan *, const char *root);
bool archive_previous(const Plan *);
