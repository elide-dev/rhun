#include "terminal.h"
#include <cosmo.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static const char *env(const char *name) {
  const char *s = getenv(name);
  return s ? s : "";
}

static bool is(const char *s, const char *value) {
  return !strcasecmp(s, value);
}

// Agents and CI can allocate real PTYs. Do not send them even a capability
// query. Avoid using generic editor markers shared by a human's terminal.
static bool automated(void) {
  static const char *const markers[] = {
      "CI",
      "GITHUB_ACTIONS",
      "GITLAB_CI",
      "BUILDKITE",
      "JENKINS_URL",
      "RHUN_AGENT",
      "ELIDE_AGENT",
      "AI_AGENT",
      "AGENT",
      "CLAUDECODE",
      "CLAUDE_CODE_ENTRYPOINT",
      "CODEX_CI",
      "CODEX_THREAD_ID",
      "CODEX_SESSION_ID",
      "CODEX_SANDBOX",
      "CODEX_SANDBOX_NETWORK_DISABLED",
      "CURSOR_AGENT",
      "GEMINI_CLI",
      "COPILOT_CLI",
      "OPENCODE",
      "CLINE_ACTIVE",
      "AMP_THREAD_ID",
  };
  for (size_t i = 0; i < sizeof markers / sizeof *markers; ++i) {
    const char *s = env(markers[i]);
    if (*s && !is(s, "0") && !is(s, "false") && !is(s, "off") && !is(s, "no"))
      return true;
  }
  return false;
}

static int dimension(const char *name, int fallback) {
  char *end;
  long n = strtol(env(name), &end, 10);
  return !*end && n > 0 && n <= 65535 ? (int)n : fallback;
}

Terminal terminal_detect(int fd) {
  Terminal t = {.width = 80, .height = 24};
  const char *term = env("TERM"), *color = env("RHUN_COLOR");
  if (is(env("RHUN_MOTION"), "off") || is(env("RHUN_MOTION"), "0") ||
      !isatty(fd) || !isatty(STDOUT_FILENO) || getenv("NO_COLOR") ||
      is(env("CLICOLOR"), "0") || is(env("FORCE_COLOR"), "0") ||
      is(color, "never") || is(term, "dumb") || is(term, "unknown") ||
      is(term, "vt100") || is(term, "vt220") || is(term, "vt52") ||
      strcasestr(term, "mono") || automated())
    return t;

  const char *program = env("TERM_PROGRAM"), *ct = env("COLORTERM");
  bool modern = is(program, "iTerm.app") || is(program, "WezTerm") ||
                is(program, "ghostty") || is(program, "tern") ||
                is(term, "xterm-ghostty") || is(term, "xterm-kitty") ||
                *env("WT_SESSION");
  bool mux = *env("TMUX") || *env("STY") || *env("ZELLIJ") ||
             !strncmp(term, "screen", 6) || !strncmp(term, "tmux", 4);
  if (is(color, "16"))
    t.colors = 16;
  else if (is(color, "256"))
    t.colors = 256;
  else if (is(color, "truecolor"))
    t.colors = 1 << 24;
  else if (!*color || is(color, "auto")) {
    if (is(term, "linux"))
      t.colors = 16;
    else if (is(ct, "truecolor") || is(ct, "24bit") ||
             strcasestr(term, "-direct") || (modern && !mux))
      t.colors = 1 << 24;
    else if (strcasestr(term, "256color"))
      t.colors = 256;
    else if (is(term, "ansi") || !strncmp(term, "xterm", 5) ||
             !strncmp(term, "rxvt", 4) || strcasestr(term, "color") ||
             is(term, "screen") || is(term, "tmux"))
      t.colors = 16;
  }
  if (!t.colors)
    return t;

  t.interactive = true;
  struct winsize size = {0};
  tcgetwinsize(fd, &size);
  t.width = size.ws_col ? size.ws_col : dimension("COLUMNS", 80);
  t.height = size.ws_row ? size.ws_row : dimension("LINES", 24);

  // Encoding and font coverage are independent of the color depth. An
  // explicit locale always outranks an implied UTF-8 Windows Terminal.
  const char *locale = env("LC_ALL");
  if (!*locale)
    locale = env("LC_CTYPE");
  if (!*locale)
    locale = env("LANG");
  const char *glyphs = env("RHUN_GLYPHS");
  if (!*glyphs || is(glyphs, "auto")) {
    t.unicode = !is(term, "linux") &&
                (strcasestr(locale, "utf-8") || strcasestr(locale, "utf8") ||
                 (!*locale && *env("WT_SESSION")));
    t.emoji = t.unicode && !mux && (modern || is(program, "Apple_Terminal"));
  } else {
    t.unicode = is(glyphs, "unicode") || is(glyphs, "emoji");
    t.emoji = is(glyphs, "emoji");
  }
  if (getenv("NO_EMOJI"))
    t.emoji = false;
  return t;
}
