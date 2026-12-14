#include "transport.h"
#include "work.h"
#include <curl/curl.h>
#include <time.h>
#ifndef RHUN_MACOS
asm(".pushsection .rodata\nroots:\n.incbin \"build/ca.pem\"\n.byte "
    "0\nroots_end:\n.popsection");
#endif
extern char roots[], roots_end[];
typedef struct {
  const Asset *a;
  unsigned char *dst;
  size_t from, to, pos;
  bool full, range, ok;
} Part;
static Part parts[MAX_JOBS];
static atomic_size_t done;
static char problem[160];

// NULL leaves libcurl's per-destination environment routing in effect (also
// after redirects). An empty string disables proxies, including ALL_PROXY.
static const char *proxy_override;
static const char ciphers[] = "TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_"
                              "SHA256:TLS_AES_128_GCM_SHA256";

// Check the first applicable variable in libcurl's HTTPS precedence order.
// The endpoint is always HTTPS, but CONNECT itself could be in plaintext.
// Defer rejection until a transfer so offline commands remain usable.
static bool insecure_proxy_credentials(void) {
  static const char *const names[] = {"https_proxy", "HTTPS_PROXY", "all_proxy",
                                      "ALL_PROXY", NULL};
  for (int i = 0; names[i]; ++i) {
    const char *p = getenv(names[i]);
    if (p && *p)
      return strchr(p, '@') && strncasecmp(p, "https://", 8);
  }
  return false;
}

bool transport_configure(const char *proxy, bool no_proxy) {
  if (proxy) {
    // Keep credentials out of argv. Require a named scheme, an authority
    // and optionally a trailing slash, with no path, query or fragment.
    if (no_proxy ||
        (strncasecmp(proxy, "http://", 7) && strncasecmp(proxy, "https://", 8)))
      return false;
    const char *host = strstr(proxy, "://") + 3;
    const char *suffix = host + strcspn(host, "/?#@%\\ \t\r\n");
    if (suffix == host || suffix[-1] == ':' || (*suffix && strcmp(suffix, "/")))
      return false;
    if (curl_global_init(CURL_GLOBAL_DEFAULT))
      return false;
    CURLU *url = curl_url();
    char *port = NULL;
    bool valid = url &&
                 curl_url_set(url, CURLUPART_URL, proxy, CURLU_DISALLOW_USER) ==
                     CURLUE_OK &&
                 curl_url_get(url, CURLUPART_PORT, &port, CURLU_DEFAULT_PORT) ==
                     CURLUE_OK &&
                 atoi(port) != 0;
    curl_free(port);
    curl_url_cleanup(url);
    curl_global_cleanup();
    if (!valid)
      return false;
  }
  proxy_override = no_proxy ? "" : proxy;
  return true;
}

const char *transport_policy(void) {
  if (!proxy_override)
    return "Environment (HTTPS_PROXY, ALL_PROXY, NO_PROXY)";
  if (!*proxy_override)
    return "Direct (proxy disabled)";
  return !strncasecmp(proxy_override, "https://", 8)
             ? "Explicit HTTPS proxy (TLS 1.3)"
             : "Explicit HTTP CONNECT proxy";
}

static size_t header(char *p, size_t size, size_t n, void *ctx) {
  Part *s = ctx;
  size_t len = size * n;
  if (len >= 5 && !memcmp(p, "HTTP/", 5))
    s->range = false;
  if (len > 14 && !strncasecmp(p, "Content-Range:", 14)) {
    char expected[128];
    int bytes = snprintf(expected, sizeof expected,
                         "Content-Range: bytes %zu-%zu/%llu\r\n", s->from,
                         s->to - 1, s->a->size);
    s->range = bytes > 0 && (size_t)bytes < sizeof expected &&
               len == (size_t)bytes && !strncasecmp(p, expected, len);
  }
  return len;
}
static size_t receive(char *p, size_t size, size_t n, void *ctx) {
  Part *s = ctx;
  size_t len = size * n;
  if (len > s->to - s->pos || (!s->full && !s->range))
    return 0;
  memcpy(s->dst + s->pos, p, len);
  s->pos += len;
  size_t old = atomic_fetch_add(&done, len);
  if (old >> 16 != (old + len) >> 16 || old + len == s->a->size)
    ui_update(old + len);
  return len;
}
// Return a fixed option name on failure, without exposing any values.
static const char *configure_https(CURL *c) {
  struct curl_blob ca = {roots, roots_end - roots, CURL_BLOB_NOCOPY};
#define SET(k, v)                                                              \
  do {                                                                         \
    if (curl_easy_setopt(c, CURLOPT_##k, v) != CURLE_OK)                       \
      return #k;                                                               \
  } while (0)
  SET(PROTOCOLS_STR, "https");
  SET(REDIR_PROTOCOLS_STR, "https");
  SET(DISALLOW_USERNAME_IN_URL, 1L);
  // Both the origin and an HTTPS proxy must validate against the embedded
  // roots. Probes, range workers, fallback GETs and OTLP share this policy.
  const long tls13 = CURL_SSLVERSION_TLSv1_3 | CURL_SSLVERSION_MAX_TLSv1_3;
  SET(SSLVERSION, tls13);
  SET(TLS13_CIPHERS, ciphers);
  SET(SSL_VERIFYHOST, 2L);
  SET(SSL_VERIFYPEER, 1L);
  SET(CAINFO_BLOB, &ca);
  SET(PROXY_SSLVERSION, tls13);
  SET(PROXY_TLS13_CIPHERS, ciphers);
  SET(PROXY_SSL_VERIFYHOST, 2L);
  SET(PROXY_SSL_VERIFYPEER, 1L);
  SET(PROXY_CAINFO_BLOB, &ca);
  SET(SUPPRESS_CONNECT_HEADERS, 1L);
  // Never include origin headers (especially Authorization) in proxy CONNECT.
  SET(HEADEROPT, CURLHEADER_SEPARATE);
  if (proxy_override) {
    SET(PROXY, proxy_override);
    // Explicit --proxy must never silently route around the requested proxy.
    if (*proxy_override)
      SET(NOPROXY, "");
  }
  SET(NOSIGNAL, 1L);
#undef SET
  return NULL;
}

// Reports are one-shot. Ignore the server's body and stop oversized responses.
static size_t discard(char *data, size_t size, size_t n, void *ctx) {
  (void)data;
  size_t *remaining = ctx;
  if (!size || n > *remaining / size)
    return 0;
  *remaining -= n * size;
  return n * size;
}

bool transport_post(const char *url, const char *public_token,
                    const char *json) {
  if (!url || !public_token || !json || !*json || strncmp(url, "https://", 8) ||
      strpbrk(url, " \r\n\t@#\\") || strnlen(url, 2049) > 2048 ||
      strnlen(json, 16385) > 16384 || strnlen(public_token, 513) > 512 ||
      strspn(public_token, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxy"
                           "z0123456789-._~+/=") != strlen(public_token) ||
      (!proxy_override && insecure_proxy_credentials()) ||
      curl_global_init(CURL_GLOBAL_DEFAULT))
    return false;

  bool ok = false;
  long status = 0;
  size_t remaining = 16384;
  CURL *c = curl_easy_init();
  struct curl_slist *headers =
      curl_slist_append(NULL, "Content-Type: application/json");
  if (!c || !headers || configure_https(c))
    goto finish;
  if (*public_token) {
    char auth[544];
    snprintf(auth, sizeof auth, "Authorization: Bearer %s", public_token);
    struct curl_slist *next = curl_slist_append(headers, auth);
    if (!next)
      goto finish;
    headers = next;
  }
#define SET(k, v)                                                              \
  do {                                                                         \
    if (curl_easy_setopt(c, CURLOPT_##k, v) != CURLE_OK)                       \
      goto finish;                                                             \
  } while (0)
  SET(URL, url);
  SET(FOLLOWLOCATION, 0L);
  // The embedded resolver is synchronous. With NOSIGNAL, libcurl's deadline
  // cannot interrupt a blocking system DNS lookup.
  SET(TIMEOUT_MS, 2000L);
  SET(HTTPHEADER, headers);
  SET(POSTFIELDSIZE, (long)strlen(json));
  SET(POSTFIELDS, json);
  SET(WRITEFUNCTION, discard);
  SET(WRITEDATA, &remaining);
#undef SET
  ok = curl_easy_perform(c) == CURLE_OK &&
       curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &status) == CURLE_OK &&
       status == 200;
finish:
  curl_easy_cleanup(c);
  curl_slist_free_all(headers);
  curl_global_cleanup();
  return ok;
}

static int progress(void *ctx, curl_off_t total, curl_off_t now,
                    curl_off_t upload, curl_off_t sent) {
  (void)ctx;
  (void)total;
  (void)now;
  (void)upload;
  (void)sent;
  return interrupted != 0;
}
static void *transfer(void *idx) {
  Part *s = &parts[(intptr_t)idx];
  if (!proxy_override && insecure_proxy_credentials()) {
    if (s->full)
      snprintf(problem, sizeof problem,
               "proxy credentials require an HTTPS proxy or use --no-proxy");
    return NULL;
  }
  CURL *c = curl_easy_init();
  if (!c)
    return NULL;
  char range[64];
  snprintf(range, sizeof range, "%zu-%zu", s->from, s->to - 1);
#define SET(k, v)                                                              \
  do {                                                                         \
    if (curl_easy_setopt(c, CURLOPT_##k, v) != CURLE_OK) {                     \
      if (s->full)                                                             \
        snprintf(problem, sizeof problem, "HTTPS configuration failed (%s)",   \
                 #k);                                                          \
      goto finish;                                                             \
    }                                                                          \
  } while (0)
  const char *failed = configure_https(c);
  if (failed) {
    if (s->full)
      snprintf(problem, sizeof problem, "HTTPS configuration failed (%s)",
               failed);
    goto finish;
  }
  SET(URL, s->a->url);
  SET(XFERINFOFUNCTION, progress);
  SET(NOPROGRESS, 0L);
  SET(FOLLOWLOCATION, 1L);
  SET(MAXREDIRS, 5L);
  SET(CONNECTTIMEOUT, 30L);
  SET(LOW_SPEED_LIMIT, 1024L);
  SET(LOW_SPEED_TIME, 60L);
  SET(FAILONERROR, 1L);
  SET(USERAGENT, "Installer/1");
  SET(HEADERFUNCTION, header);
  SET(HEADERDATA, s);
  SET(WRITEFUNCTION, receive);
  SET(WRITEDATA, s);
  if (!s->full) {
    SET(RANGE, range);
  }
#undef SET
  CURLcode rc = curl_easy_perform(c);
  long code = 0;
  curl_easy_getinfo(c, CURLINFO_RESPONSE_CODE, &code);
  s->ok = !rc && code == (s->full ? 200 : 206) && s->pos == s->to;
  if (!s->ok && s->full) {
    // curl_easy_strerror reports a fixed diagnostic without URLs or secrets.
    const char *why = rc == CURLE_PEER_FAILED_VERIFICATION
                          ? "certificate or hostname verification failed"
                      : rc == CURLE_SSL_CONNECT_ERROR
                          ? "TLS handshake failed (TLS 1.3 required)"
                      : rc ? curl_easy_strerror(rc)
                           : "unexpected status or body length";
    if (code)
      snprintf(problem, sizeof problem, "HTTPS %ld: %s", code, why);
    else
      snprintf(problem, sizeof problem, "HTTPS: %s", why);
  }
finish:
  curl_easy_cleanup(c);
  return NULL;
}
bool fetch(const Asset *a, unsigned char *dst) {
  problem[0] = 0;
  if (curl_global_init(CURL_GLOBAL_DEFAULT))
    return false;
  int count = a->size >= (unsigned)jobs * 65536u ? jobs : 1;
  bool ok = false;
  for (;;) {
    done = 0;
    for (int i = 0; i < count; i++) {
      size_t start = a->size * i / count;
      parts[i] = (Part){.a = a,
                        .dst = dst,
                        .from = start,
                        .to = a->size * (i + 1) / count,
                        .pos = start,
                        .full = count == 1};
    }
    ok = parallel(transfer, count);
    for (int i = 0; i < count; i++)
      ok &= parts[i].ok;
    if (ok || count == 1 || interrupted)
      break;
    ui_retry();
    count = 1;
  }
  curl_global_cleanup();
  if (!ok && *problem && !interrupted) {
    ui_finish(false);
    fprintf(stderr, "%s\n", problem);
  }
  return ok;
}

// A probe is a timing hint only. Its bytes are never installed.
double sample_mbps(const Asset *a) {
  size_t n = a->size < 1048576 ? a->size : 1048576;
  unsigned char *data = malloc(n);
  if (!data)
    return 100;
  if (curl_global_init(CURL_GLOBAL_DEFAULT)) {
    free(data);
    return 100;
  }
  parts[0] = (Part){.a = a, .dst = data, .to = n};
  struct timespec begin, end;
  clock_gettime(CLOCK_MONOTONIC, &begin);
  transfer(NULL);
  clock_gettime(CLOCK_MONOTONIC, &end);
  curl_global_cleanup();
  free(data);
  double seconds =
      end.tv_sec - begin.tv_sec + (end.tv_nsec - begin.tv_nsec) * 1e-9;
  return parts[0].ok && seconds > 0 ? n * 8e-6 / seconds : 100;
}
