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
  dev_t device;
  ino_t inode;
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

static inline const char *native_action(const Asset *a) {
  if (!strcmp(a->format, "msi"))
    return "Open Windows Installer with automatic restart disabled";
  if (!strcmp(a->format, "exe"))
    return "Run the signed Windows installer without arguments";
  if (!strcmp(a->format, "pkg"))
    return "Open the package in macOS Installer";
  return "Mount read-only, verify and open the named installer, then eject";
}

static inline const char *publisher_type(const Asset *a) {
  return !strcmp(a->os, "windows") ? "Authenticode certificate SHA-256"
                                   : "Apple Team ID";
}
