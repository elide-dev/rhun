#include "cdn.h"
#include <mbedtls/sha256.h>

asm(".pushsection .rodata\n"
    "shell_template:\n.incbin \"scripts/bootstrap/install.sh\"\n.byte 0\n"
    "ps_template:\n.incbin \"scripts/bootstrap/install.ps1\"\n.byte "
    "0\n.popsection");
extern const char shell_template[], ps_template[];

static bool component(const char *s) {
  return token(s) && strcmp(s, ".") && strcmp(s, "..");
}

// URL fragments go in single-quoted literals in both templates. Accept only
// a DNS host, optional port, and portable path components in the public tree.
static void location(char out[1024], const char *base, const char *prefix) {
  char temp[1024];
  if (strncmp(base, "https://", 8) || strlen(base) >= sizeof temp)
    die("expected an HTTPS CDN base");
  strcpy(temp, base + 8);
  char *path = temp, *host = strsep(&path, "/"), *port = strchr(host, ':');
  if (port) {
    *port++ = 0;
    if (!*port || strlen(port) > 5 ||
        strspn(port, "0123456789") != strlen(port) || atoi(port) < 1 ||
        atoi(port) > 65535)
      die("invalid CDN port");
  }
  if (!*host ||
      strspn(
          host,
          "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-") !=
          strlen(host))
    die("invalid CDN host");
  if (!strcmp(prefix, "-"))
    prefix = "";
  while (*prefix == '/')
    prefix++;
  size_t n = strlen(base);
  if (base[n - 1] == '/')
    n--;
  int written =
      snprintf(out, 1024, "%.*s%s%s", (int)n, base, *prefix ? "/" : "", prefix);
  if (written < 0 || written > 990)
    die("CDN path too long");
  if (out[written - 1] == '/')
    out[--written] = 0;
  const char *slash = strchr(out + 8, '/');
  if (!slash)
    return;
  strcpy(temp, slash + 1);
  path = temp;
  char *part;
  while ((part = strsep(&path, "/")))
    if (!component(part))
      die("invalid CDN path component");
}

static FILE *create(const char *path) {
  FILE *f = fopen(path, "wbx");
  if (!f)
    die("cannot create new release file");
  return f;
}
static void finish(FILE *f) {
  bool ok = !ferror(f);
  if (fclose(f) || !ok)
    die("failed to write release file");
}

void cdn_release(const char *base, const char *prefix, const Byte *data,
                 size_t n, const char *output) {
  static Release r, check;
  char root[1024], text[SLOT], result[SLOT] = {0};
  location(root, base, prefix);
  if (n >= SLOT || memchr(data, 0, n))
    die("invalid descriptor");
  memcpy(text, data, n);
  text[n] = 0;
  parse_checked(text, &r);
  // Keep directive and proof bytes intact. Only replace the URL field of
  // each validated distribution. Revalidate the new proof/subject binding.
  memcpy(text, data, n);
  text[n] = 0;
  char *line, *save;
  unsigned index = 0;
  size_t used = 0;
  for (line = strtok_r(text, "\n", &save); line;
       line = strtok_r(NULL, "\n", &save)) {
    int len;
    if (!strncmp(line, "linux ", 6) || !strncmp(line, "macos ", 6) ||
        !strncmp(line, "windows ", 8)) {
      if (index == r.count)
        die("unexpected distribution");
      const Asset *a = r.assets + index++;
      const char *name = strrchr(a->url, '/') + 1;
      if (!component(name))
        die("CDN assets require portable filenames");
      for (unsigned i = 0; i + 1 < index; i++) {
        Asset *prior = r.assets + i;
        if (!strcmp(name, strrchr(prior->url, '/') + 1) &&
            (a->size != prior->size || strcmp(a->sha, prior->sha)))
          die("conflicting CDN asset filenames");
      }
      len = snprintf(result + used, sizeof result - used,
                     "%s %s %s %s %s %llu %s %s/assets/%s\n", a->os, a->arch,
                     a->cpu, a->flavor, a->format, a->size, a->sha, root, name);
    } else
      len = snprintf(result + used, sizeof result - used, "%s\n", line);
    if (len < 0 || (size_t)len >= sizeof result - used)
      die("CDN descriptor too long");
    used += len;
  }
  if (index != r.count)
    die("use space-separated distribution rows");
  memcpy(text, result, used + 1);
  parse_checked(text, &check);
  FILE *out = create(output);
  fwrite(result, 1, used, out);
  finish(out);
}

static void render(const char *dir, const char *name, const char *src,
                   const char *root, const char *digest) {
  char path[1200];
  snprintf(path, sizeof path, "%s/%s", dir, name);
  FILE *f = create(path);
  const char *url = strstr(src, "@RHUN_URL@"),
             *hash = strstr(src, "@RHUN_SHA256@");
  if (!url || !hash || url >= hash)
    die("invalid launcher template");
  fwrite(src, 1, url - src, f);
  fprintf(f, "%s/installer.exe", root);
  src = url + strlen("@RHUN_URL@");
  fwrite(src, 1, hash - src, f);
  fputs(digest, f);
  fputs(hash + strlen("@RHUN_SHA256@"), f);
  finish(f);
}

void bootstrap(const char *base, const char *prefix, const Byte *data, size_t n,
               const char *dir) {
  char root[1024], hex[65], path[1200];
  Byte sha[32];
  location(root, base, prefix);
  if (mbedtls_sha256(data, n, sha, 0))
    die("SHA-256 failed");
  for (int i = 0; i < 32; i++)
    snprintf(hex + 2 * i, 3, "%02x", sha[i]);
  if (strlen(dir) > 1100 || mkdir(dir, 0700))
    die("choose a new launcher output directory");
  snprintf(path, sizeof path, "%s/installer.exe", dir);
  FILE *binary = create(path);
  fwrite(data, 1, n, binary);
  finish(binary);
  if (chmod(path, 0700) && !IsWindows())
    die("cannot mark installer executable");
  render(dir, "install.sh", shell_template, root, hex);
  render(dir, "install.ps1", ps_template, root, hex);
  printf("Installer SHA-256 %s\n%s/install.sh\n%s/install.ps1\n", hex, root,
         root);
}
