// Both helpers are part of the signed stage. No downloaded script, shell
// expansion, or publisher-supplied command line participates in dispatch.
#include "work.h"
#include <ctype.h>
#ifndef RHUN_MACOS
#include <libc/nt/accounting.h>
#include <libc/nt/enum/processcreationflags.h>
#include <libc/nt/enum/startf.h>
#include <libc/nt/enum/wait.h>
#include <libc/nt/runtime.h>
#include <libc/nt/synchronization.h>
#include <libc/nt/systeminfo.h>
#include <libc/proc/ntspawn.h>
#include <libc/x/x.h>
#include <net/http/escape.h>
#endif
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>

#ifndef RHUN_MACOS
asm(".pushsection .rodata\n"
    "mac_adapter:\n.incbin \"scripts/native/macos.sh\"\n.byte 0\n"
    "win_adapter:\n.incbin \"scripts/native/windows.ps1\"\n.byte 0\n"
    ".popsection");
extern char win_adapter[];
#endif
extern char mac_adapter[];

// Keep shell startup hooks, inherited interpreter options and third-party
// module directories out of the trust check. Only copy named user settings.
static void inherit(char **env, const char **names) {
  while (*names) {
    const char *value = getenv(*names);
    if (value) {
      if (asprintf(env, "%s=%s", *names, value) < 0)
        die("cannot prepare native environment");
      env++;
    }
    names++;
  }
  *env = NULL;
}

static int run_mac(char **argv, char **env) {
  pid_t pid;
  if (interrupted)
    return 3;
  fflush(NULL);
  if (posix_spawn(&pid, argv[0], NULL, NULL, argv, env))
    return -1;
  // Never remove a payload under a running installer. Forward cancellation
  // while verifying. Once a GUI owns the transaction it must finish or cancel
  // through its own UI. In particular, never force a detach.
  bool sent = false;
  int status;
  for (;;) {
    int rc = waitpid(pid, &status, WNOHANG);
    if (rc == pid)
      return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    if (rc < 0 && errno != EINTR)
      return -1;
    if (interrupted && !sent) {
      kill(pid, SIGTERM);
      sent = true;
    }
    usleep(50000);
  }
}

#if defined(__x86_64__) && !defined(RHUN_MACOS)
// Give PowerShell its own console process group so Ctrl-C in the calling
// console cannot abort the helper while it holds the payload lock. While
// checking trust it honors the cancellation marker before either launch.
static int run_windows(char **argv, char **env, const char *path,
                       const char16_t *cwd) {
  struct NtProcessInformation process;
  struct NtStartupInfo startup = {
      .dwFlags = kNtStartfUsestdhandles,
      .hStdInput = GetStdHandle(kNtStdInputHandle),
      .hStdOutput = GetStdHandle(kNtStdOutputHandle),
      .hStdError = GetStdHandle(kNtStdErrorHandle),
  };
  struct NtSpawnArgs args = {.prog = argv[0],
                             .argv = argv,
                             .envp = env,
                             .dwCreationFlags = kNtCreateNewProcessGroup,
                             .opt_lpCurrentDirectory = cwd,
                             .lpStartupInfo = &startup,
                             .opt_out_lpProcessInformation = &process};
  if (interrupted)
    return 3;
  fflush(NULL);
  if (ntspawn(&args))
    return -1;
  CloseHandle(process.hThread);
  bool sent = false;
  uint32_t status, code;
  while ((status = WaitForSingleObject(process.hProcess, 50)) ==
         kNtWaitTimeout) {
    if (interrupted && !sent) {
      char *cancel = xstrcat(path, ".cancel");
      int fd = open(cancel, O_CREAT | O_EXCL | O_WRONLY, 0600);
      if (fd >= 0) {
        close(fd);
        sent = true;
      }
      free(cancel);
    }
  }
  bool ok = !status && GetExitCodeProcess(process.hProcess, &code);
  CloseHandle(process.hProcess);
  return ok && code <= 5 ? (int)code : -1;
}

static int windows(Asset *a, char *path, const char *mode) {
  char16_t system[512], windows[512];
  unsigned n = GetSystemDirectory(system, 512),
           m = GetWindowsDirectory(windows, 512);
  if (!n || n >= 512 || !m || m >= 512)
    return -1;
  char *dir = utf16to8(system, n, NULL), *root = utf16to8(windows, m, NULL);
  // Cosmopolitan also copies SYSTEMROOT from the process environment.
  if (!dir || !root || setenv("SYSTEMROOT", root, 1))
    return -1;
  if (path[0] == '/' && isalpha((unsigned char)path[1]) && path[2] == '/') {
    path[0] = path[1];
    path[1] = ':';
  }
  for (char *p = path; *p; p++)
    if (*p == '/')
      *p = '\\';
  char *shell = xstrcat(dir, "\\WindowsPowerShell\\v1.0");
  size_t units;
  char16_t *script = utf8to16(win_adapter, -1, &units);
  if (!script || !units || units > 11000)
    return -1;
  char *command = EncodeBase64(script, 2 * units, NULL);
  free(script);
  if (!command)
    return -1;
  char *argv[] = {xstrcat(shell, "\\powershell.exe"),
                  "-NoLogo",
                  "-NoProfile",
                  "-NonInteractive",
                  "-OutputFormat",
                  "Text",
                  "-EncodedCommand",
                  command,
                  NULL};
  char *env[32] = {xstrcat("RHUN_NATIVE_PATH=", path),
                   xstrcat("RHUN_NATIVE_FORMAT=", a->format),
                   xstrcat("RHUN_NATIVE_PUBLISHER=", a->publisher),
                   xstrcat("RHUN_NATIVE_SHA256=", a->sha),
                   xstrcat("RHUN_NATIVE_MODE=", mode),
                   xstrcat("WINDIR=", root),
                   xstrcat("PATH=", dir, ";", root, ";", shell),
                   xstrcat("PSModulePath=", shell, "\\Modules"),
                   xstrcat("ComSpec=", dir, "\\cmd.exe")};
  const char *keep[] = {"TEMP",
                        "TMP",
                        "USERPROFILE",
                        "USERNAME",
                        "USERDOMAIN",
                        "APPDATA",
                        "LOCALAPPDATA",
                        "PROGRAMDATA",
                        "PROGRAMFILES",
                        "PROGRAMFILES(X86)",
                        "PROGRAMW6432",
                        "SYSTEMDRIVE",
                        "PUBLIC",
                        "COMPUTERNAME",
                        "PROCESSOR_ARCHITECTURE",
                        NULL};
  inherit(env + 9, keep);
  int result = run_windows(argv, env, path, system);
  for (int i = 0; env[i]; i++)
    free(env[i]);
  free(argv[0]);
  free(command);
  free(dir);
  free(root);
  free(shell);
  return result;
}
#endif

int native_run(Asset *a, char *path, bool verify_only) {
  char *mode = verify_only ? "verify" : "launch";
#if defined(__x86_64__) && !defined(RHUN_MACOS)
  if (IsWindows())
    return windows(a, path, mode);
#endif
  if (!IsXnu() || chdir("/"))
    return -1;
  char *argv[] = {"/bin/sh", "-c",      mac_adapter,  "installer",
                  path,      a->format, a->publisher, a->member,
                  mode,      a->sha,    NULL};
  char *env[8] = {"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C"};
  const char *keep[] = {"HOME", "USER", "LOGNAME", "TMPDIR", NULL};
  inherit(env + 2, keep);
  int result = run_mac(argv, env);
  for (int i = 2; env[i]; i++)
    free(env[i]);
  return result;
}
