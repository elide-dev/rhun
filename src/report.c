// Send at most one aggregate record, never persist consent, identifiers or
// retries. Keep all network calls and terminal I/O outside signal handlers.
#include "report.h"
#include "transport.h"
#include <signal.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>

static bool yes(const char *v) {
  return v && (!strcmp(v, "1") || !strcasecmp(v, "on") ||
               !strcasecmp(v, "true") || !strcasecmp(v, "yes"));
}
static bool veto(const char *v) {
  return v && *v && strcmp(v, "0") && strcasecmp(v, "off") &&
         strcasecmp(v, "no") && strcasecmp(v, "false");
}
void report_policy(Plan *p, bool allow, bool opt_out) {
  const Release *r = p->app.release;
  const char *pref = getenv("INSTALLER_TELEMETRY"),
             *legacy = getenv("RHUN_TELEMETRY");
  if (opt_out || veto(getenv("DO_NOT_TRACK")) ||
      veto(getenv("OTEL_SDK_DISABLED")) || (pref && *pref && !yes(pref)) ||
      (legacy && *legacy && !yes(legacy)))
    return;
  if (!*r->endpoint) {
    if (allow)
      die("this installer was built without telemetry");
    return;
  }
  allow |= yes(pref) || yes(legacy);
  if (p->archive && !allow)
    return;
  p->report_success = allow || r->opt_out;
  bool terminal = isatty(2) && isatty(1);
  p->ask_failure =
      r->interactive && *r->questions[REPORT] && prompt_supported(p);
  // A person at a terminal never implicitly consents to sending failures.
  p->report_failure =
      p->report_success && !p->ask_failure && (!terminal || allow);
}
const char *failure_policy(const Plan *p) {
  return p->ask_failure ? "ask" : p->report_failure ? "send" : "off";
}

static long long millis(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return 1000LL * t.tv_sec + t.tv_nsec / 1000000;
}

typedef struct {
  enum Outcome outcome;
  long long download_ms;
} Result;

static int channel = -1;
static Result result;
static long long transfer_start;
void report_phase(enum Outcome outcome) {
  if (channel < 0)
    return;
  if (result.outcome == DOWNLOAD_ERROR)
    result.download_ms = millis() - transfer_start;
  if (outcome == DOWNLOAD_ERROR)
    transfer_start = millis();
  result.outcome = outcome;
}
static void finish(void) {
  if (channel < 0)
    return;
  if (result.outcome == DOWNLOAD_ERROR)
    result.download_ms = millis() - transfer_start;
  ssize_t n;
  do
    n = write(channel, &result, sizeof result);
  while (n < 0 && errno == EINTR);
  close(channel);
}
static long long bucket(long long ms) {
  if (ms <= 0)
    return 0;
  if (ms > 3600000)
    return 3600000;
  return ((ms + 99) / 100) * 100;
}

// Only validated release tokens, system-wide major.minor numbers, fixed
// categories and rounded times can reach this encoder. Never serialize argv,
// environment, paths, error strings, stack traces or a full uname result.
static void send_report(const Plan *p, Result final, long long elapsed) {
  const Release *r = p->app.release;
  static const char *categories[] = {"setup",   "download", "verify",
                                     "extract", "install",  "integration",
                                     "crash"};
  bool ok = final.outcome == SUCCESS;
  if (ok && !p->report_success)
    return;
  if (!ok) {
    if ((unsigned) final.outcome >= sizeof categories / sizeof *categories)
      return;
    if (p->ask_failure) {
      if (!report_consent(p, categories[final.outcome]))
        return;
    } else if (!p->report_failure)
      return;
  }
  char version[32] = "unknown", error[100] = "", json[2048];
  struct utsname uts;
  unsigned major_version, minor_version;
  if (!uname(&uts) &&
      sscanf(uts.release, "%4u.%4u", &major_version, &minor_version) == 2 &&
      major_version < 10000 && minor_version < 10000)
    snprintf(version, sizeof version, "%u.%u", major_version, minor_version);
  if (!ok)
    snprintf(error, sizeof error,
             ",{\"key\":\"error.type\",\"value\":{\"stringValue\":\"%s\"}}",
             categories[final.outcome]);
  // A GUI handoff cannot establish what the user ultimately installed.
  const char *event = native_asset(p->app.asset) ? "handoff" : "install";
  int n = snprintf(
      json, sizeof json,
      "{\"resourceLogs\":[{\"resource\":{\"attributes\":["
      "{\"key\":\"service.name\",\"value\":{\"stringValue\":\"%s\"}},"
      "{\"key\":\"service.version\",\"value\":{\"stringValue\":\"%s\"}},"
      "{\"key\":\"os.type\",\"value\":{\"stringValue\":\"%s\"}},"
      "{\"key\":\"os.version\",\"value\":{\"stringValue\":\"%s\"}}]},"
      "\"scopeLogs\":[{\"scope\":{\"name\":\"installer\"},\"logRecords\":[{"
      "\"timeUnixNano\":\"%lld000000000\",\"severityNumber\":%d,"
      "\"severityText\":\"%s\","
      "\"body\":{\"stringValue\":\"%s.%s\"},\"attributes\":["
      "{\"key\":\"%s.success\",\"value\":{\"boolValue\":%s}},"
      "{\"key\":\"%s.duration_ms\",\"value\":{\"intValue\":\"%lld\"}},"
      "{\"key\":\"download.duration_ms\",\"value\":{\"intValue\":\"%lld\"}}%s]}"
      "]}]}]}",
      r->name, r->version, p->app.asset->os, version,
      (long long)time(NULL) / 60 * 60, ok ? 9 : 17, ok ? "INFO" : "ERROR",
      event, ok ? "success" : "failure", event, ok ? "true" : "false", event,
      bucket(elapsed), bucket(final.download_ms), error);
  if (n > 0 && (size_t)n < sizeof json)
    transport_post(r->endpoint, r->project, json);
}

// A launcher waits on this process. Keep it alive until the worker releases
// any open installer or mounted image. Windows console interrupts already
// reach the worker, and kill() there can terminate it without cleanup.
static volatile sig_atomic_t worker;
static void forward(int sig) {
  if (worker > 0 && !IsWindows())
    kill(worker, sig);
}

// Only a configured, eligible install needs a supervisor. An exit callback
// transfers a small fixed record. If the worker faults, the parent can still
// ask for consent without relying on possibly corrupted process state.
void report_begin(const Plan *p) {
  if (!p->report_success && !p->report_failure && !p->ask_failure)
    return;
  int fds[2];
#ifdef RHUN_MACOS
  if (pipe(fds))
    return;
  if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) ||
      fcntl(fds[1], F_SETFD, FD_CLOEXEC)) {
    close(fds[0]);
    close(fds[1]);
    return;
  }
#else
  if (pipe2(fds, O_CLOEXEC))
    return;
#endif
  fflush(NULL);
  signal(SIGPIPE, SIG_IGN);
  long long start = millis();
  pid_t child = fork();
  if (!child) {
    close(fds[0]);
    channel = fds[1];
    atexit(finish);
    return;
  }
  close(fds[1]);
  if (child < 0) {
    close(fds[0]);
    return;
  }
  if (IsXnu() || native_asset(p->app.asset)) {
    worker = child;
    struct sigaction sa = {.sa_handler = forward};
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
  }
  int status;
  pid_t done;
  do
    done = waitpid(child, &status, 0);
  while (done < 0 && errno == EINTR);
  worker = 0;
  if (done != child)
    _Exit(1);
  Result final = {0};
  ssize_t size = read(fds[0], &final, sizeof final);
  close(fds[0]);
  if (WIFSIGNALED(status)) {
    int sig = WTERMSIG(status);
    if (sig == SIGSEGV || sig == SIGABRT || sig == SIGILL || sig == SIGFPE ||
        sig == SIGBUS) {
      fprintf(stderr, "Installer process crashed.\n");
      send_report(p, (Result){.outcome = CRASH}, millis() - start);
    }
    _Exit(128 + sig);
  }
  int code = WEXITSTATUS(status);
  // A user interrupt exits with 128 + signal. It isn't a reportable failure.
  if (code < 128 && size == sizeof final &&
      ((final.outcome == SUCCESS) == (code == 0)))
    send_report(p, final, millis() - start);
  _Exit(code);
}
