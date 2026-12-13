#pragma once
#include "guide.h"

enum Outcome {
  SETUP_ERROR,
  DOWNLOAD_ERROR,
  VERIFY_ERROR,
  EXTRACT_ERROR,
  INSTALL_ERROR,
  INTEGRATION_ERROR,
  CRASH,
  SUCCESS
};
void report_policy(Plan *p, bool allow, bool opt_out);
void report_begin(const Plan *p);
void report_phase(enum Outcome phase);
const char *failure_policy(const Plan *p);
