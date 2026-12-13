// Disposable Linux-only fixture. The only transport is a captured stdout
// record.
#include "report.h"
#include "transport.h"
#include <signal.h>

const char *transport_policy(void) { return "fixture"; }
bool transport_post(const char *url, const char *token, const char *json) {
  putchar('\n');
  puts(json);
  fflush(stdout);
  return true;
}

int main(void) {
  static Release r = {.name = "Demo",
                      .version = "1.0",
                      .interactive = true,
                      .endpoint = "https://logs.example.invalid/v1/logs",
                      .questions = {[REPORT] = "Share failure?"}};
  strcpy(r.assets[0].os, "linux");
  Plan p = {.app = {.release = &r, .asset = r.assets}};
  report_policy(&p, false, false);
  if (!p.ask_failure || !IsLinux())
    return 2;
  report_begin(&p);
  signal(SIGABRT, SIG_DFL);
  raise(SIGABRT);
  return 3;
}
