#include "guide.h"
#include "report.h"
#include "skin.h"
#include "tern.h"
#include "transport.h"

typedef struct {
  Terminal term;
  Skin skin;
  bool native;
} Page;

static void row(Page *p, const char *key, const char *detail) {
  if (p->native) {
    tern_option(key, detail);
    return;
  }
  bool heading = !*detail;
  if (heading)
    putchar('\n');
  else
    printf("  ");
  accent(stdout, p->term, p->skin.color[heading ? 1 : 2]);
  if (heading && p->term.unicode)
    printf("%s ", p->skin.symbol);
  fputs(key, stdout);
  if (p->term.colors)
    fputs("\033[0m", stdout);
  if (!heading) {
    int pad = 24 - (int)strlen(key);
    if (p->term.interactive &&
        (p->term.width < 27 + (int)strlen(detail) || pad <= 0))
      fputs("\n    ", stdout);
    else
      printf("%*s", pad > 0 ? pad : 1, "");
    fputs(detail, stdout);
  }
  putchar('\n');
}

void help(Presentation app) {
  const Release *r = app.release;
  bool native = false, zip = false;
  for (unsigned i = 0; i < r->count; i++) {
    if (native_asset(&r->assets[i]))
      native = true;
    else
      zip = true;
  }
  Page page = {.skin = choose_skin(app)}, *p = &page;
  if (!app.plain)
    p->term = terminal_detect(2);
  if (p->term.interactive && p->term.width >= 40)
    p->native = tern_help(r->name, r->version, p->skin.color);
  char title[128];
  snprintf(title, sizeof title, "%s %s  |  Installer", r->name, r->version);
  if (!p->native && p->term.emoji)
    printf("%s ", p->skin.emoji);
  if (p->native)
    tern_option(title, "");
  else {
    accent(stdout, p->term, p->skin.color[0]);
    fputs(title, stdout);
    puts(p->term.colors ? "\033[0m" : "");
  }
  row(p, "Usage", "installer [variant] [options]");
  if (zip)
    row(p, "ZIP default", "Install into a new directory under your home.");
  if (native)
    row(p, "Native installers",
        "Require explicit approval. Review --plan first.");
  row(p, "Inspect", "");
  row(p, "-h, --help", "Show this guide.");
#ifdef RHUN_MACOS
  row(p, "--gui", "Open the graphical installer. Use this option alone.");
#endif
  row(p, "--version", "Show product and version.");
  row(p, "--list", "List all builds for this release.");
  row(p, "--plan, --dry-run", "Show the selection and changes offline.");
  row(p, "--require-sandbox", "Require Landlock and seccomp for a Linux plan.");
  row(p, "--plan --json", "Write a machine-readable plan to stdout.");
  row(p, "--verify-only",
      native ? "Verify payload and any native publisher without launching."
             : "Fetch and check the ZIP without installing.");
  if (zip)
    row(p, "--list-files", "Verify the ZIP and list type, bytes and path.");
  row(p, "--licenses", "Print embedded dependency licenses.");
  row(p, "Release variants", "");
  for (unsigned i = 0; i < r->count; i++) {
    const char *name = r->assets[i].flavor;
    unsigned k = 0;
    while (k < i && strcmp(r->assets[k].flavor, name))
      k++;
    if (k == i) {
      char flag[40];
      snprintf(flag, sizeof flag, "--%s", name);
      row(p, flag,
          strcmp(name, "default") ? "Select this distribution."
                                  : "Selected unless overridden.");
    }
  }
  row(p, "Install", "");
  if (native)
    row(p, "--allow-native",
        "Open the verified GUI. Admin approval may follow.");
  row(p, "--archive FILE", "Use a local copy with the expected SHA-256.");
  row(p, "--require-attestation", "Require signed stage and upstream proof.");
  if (r->interactive)
    row(p, "--interactive", "Review choices and confirm in a human terminal.");
  if (zip) {
    if (native)
      row(p, "ZIP installs", "");
    row(p, "--prefix DIR", "Use a new directory. Existing paths are refused.");
    row(p, "--add-path", "Append bin to your user PATH.");
    row(p, "--shell SHELL", "With --add-path on Unix: bash, zsh, fish or sh.");
    row(p, "--register", "Register App Paths for this Windows user.");
  }
  row(p, "Network  /  TLS 1.3", "");
  row(p, "--jobs N", "Use 1 to 16 workers for transfers and extraction.");
  if (zip)
    row(p, "--mbps N", "Choose ZIP encoding for this link speed in Mb/s.");
  row(p, "--proxy URL", "Override environment routing with HTTP or HTTPS.");
  row(p, "--no-proxy", "Ignore HTTPS_PROXY, ALL_PROXY and NO_PROXY.");
  if (*r->endpoint) {
    row(p, "Install reporting", "");
    row(p, "--telemetry", "Share outcome, version, OS and coarse timings.");
    row(p, "--no-telemetry",
        "Disable reports and questions about sending them.");
    row(p, "INSTALLER_TELEMETRY=0", "Disable reporting for this process.");
    row(p, "Default",
        r->opt_out ? "On unless disabled. Review with --plan."
                   : "Off unless enabled. Review with --plan.");
  }
  row(p, "Display", "");
  row(p, "--preview", "Simulate progress offline without installing.");
  row(p, "--skin NAME", "Choose aurora, ember or tide.");
  row(p, "--plain", "Disable color, animation and native surfaces.");
  row(p, "Examples", "");
  row(p, "installer --plan", "Review the proposed action and trust checks.");
  if (native)
    row(p, "installer --verify-only",
        "Check the selected file before opening it.");
  if (zip)
    row(p, "installer --list-files",
        "Read the ZIP inventory before installing.");
  if (p->native)
    tern_end_help();
}
void distributions(const Release *r) {
  printf("%s %s | %u distributions\n", r->name, r->version, r->count);
  for (unsigned i = 0; i < r->count; i++) {
    const Asset *a = r->assets + i;
    printf("%s-%s %-4s  --%-12s %-5s %10llu bytes  %s\n", a->os, a->arch,
           a->cpu, a->flavor, a->format, a->size, a->url);
  }
}

static void string(const char *s) {
  if (!s) {
    fputs("null", stdout);
    return;
  }
  putchar('"');
  for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
    if (*p < 32)
      printf("\\u%04x", *p);
    else {
      if (*p == '"' || *p == '\\')
        putchar('\\');
      putchar(*p);
    }
  }
  putchar('"');
}
static const char *boolean(bool value) { return value ? "true" : "false"; }
void describe(const Plan *plan, bool json) {
  const Presentation *p = &plan->app;
  const Release *r = p->release;
  const Asset *a = p->asset;
  const Integration *i = &plan->integration;
  bool native = native_asset(a);
  const char *route = plan->archive ? "Offline archive" : transport_policy();
  if (json) {
    if ((plan->prefix && !isutf8(plan->prefix, strlen(plan->prefix))) ||
        !isutf8(i->summary, strlen(i->summary)) ||
        (plan->archive && !isutf8(plan->archive, strlen(plan->archive))))
      die("JSON plans require UTF-8 paths");
    printf(
        "{\"name\":\"%s\",\"version\":\"%s\",\"os\":\"%s\",\"arch\":\"%s\","
        "\"cpu\":\"%s\","
        "\"variant\":\"%s\",\"format\":\"%s\",\"jobs\":%d,\"bytes\":%llu,"
        "\"sha256\":\"%s\","
        "\"signed\":%s,\"attested\":%s,\"trusted_attestation\":%s,\"source\":",
        r->name, r->version, a->os, a->arch, a->cpu, a->flavor, a->format,
        p->jobs, a->size, a->sha, boolean(p->signed_stage),
        boolean(r->attested), boolean(p->signed_stage && r->attested));
    string(r->attested ? r->source : NULL);
    printf(",\"commit\":");
    string(r->attested ? r->commit : NULL);
    printf(",\"url\":");
    string(a->url);
    printf(",\"archive\":");
    string(plan->archive);
    printf(",\"destination\":");
    string(plan->prefix);
    printf(",\"sandbox\":");
    string(plan->sandbox);
    printf(",\"transport\":");
    string(route);
    printf(",\"add_path\":%s,\"register\":%s,\"integration\":",
           boolean(i->add_path), boolean(i->reg));
    string(native ? NULL : i->summary);
    if (native) {
      printf(",\"native\":{\"action\":");
      string(native_action(a));
      printf(",\"publisher_type\":");
      string(publisher_type(a));
      printf(",\"publisher\":");
      string(a->publisher);
      printf(",\"member\":");
      string(*a->member ? a->member : NULL);
      printf(",\"requires_flag\":\"--allow-native\",\"may_request_elevation\":"
             "true}");
    }
    printf(",\"telemetry\":");
    if (!*r->endpoint)
      printf("null");
    else {
      printf("{\"mode\":\"%s\",\"success\":%s,\"failure\":\"%s\",\"endpoint\":",
             r->opt_out ? "opt-out" : "opt-in", boolean(plan->report_success),
             failure_policy(plan));
      string(r->endpoint);
      putchar('}');
    }
    printf(",\"inventory\":");
    if (!a->entries)
      printf("null");
    else {
      printf("{\"entries\":%u,\"expanded_bytes\":%llu,\"roots\":[", a->entries,
             a->expanded);
      char names[sizeof a->roots], *s = names, *name;
      strcpy(names, a->roots);
      while ((name = strsep(&s, ",")))
        printf("\"%s\"%s", name, s ? "," : "");
      printf("]}");
    }
    puts("}");
    return;
  }
  printf("%s %s | %s-%s %s | %s %s | %d workers\n", r->name, r->version, a->os,
         a->arch, a->cpu, a->flavor, a->format, p->jobs);
  printf("%s\n%llu bytes | SHA-256 %s\n", a->url, a->size, a->sha);
  if (plan->archive)
    printf("Local %s: %s\n", native ? a->format : "ZIP", plan->archive);
  else
    printf("TLS 1.3 | %s\n", route);
  if (plan->sandbox)
    printf("Plan sandbox: %s\n", plan->sandbox);
  printf("Installer: %s\n", p->signed_stage ? "OpenPGP signature verified"
                                            : "unsigned development build");
  if (r->attested)
    printf("GitHub provenance: %s @ %s%s\n", r->source, r->commit,
           p->signed_stage ? "" : " (untrusted keys)");
  else
    puts("Upstream provenance: absent");
  if (native) {
    printf("Required %s: %s\n", publisher_type(a), a->publisher);
    printf("Native handoff: %s\n", native_action(a));
    if (*a->member)
      printf("Installer in image: %s\n", a->member);
    puts("Requires --allow-native. The graphical installer chooses the "
         "destination"
         " and may request administrator approval.");
  } else if (a->entries)
    printf("Contents: %u entries, %llu bytes expanded\nTop level: %s\n",
           a->entries, a->expanded, a->roots);
  else
    puts("Contents: use --list-files to inspect the verified ZIP");
  if (*r->endpoint)
    printf("Reporting: %s | success %s | failure %s | %s\n",
           r->opt_out ? "opt-out" : "opt-in",
           plan->report_success ? "send" : "off", failure_policy(plan),
           r->endpoint);
  if (!native)
    printf("Destination: %s\n%s\n", plan->prefix, i->summary);
  fflush(stdout);
}
