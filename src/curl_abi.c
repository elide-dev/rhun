// libcurl exposes variadic option APIs. Bind each argument with its actual
// native type, leaving the choice of values to the Zig client.
#include <curl/curl.h>
#ifndef RHUN_MACOS
asm(".pushsection .rodata\nroots:\n.incbin \"build/ca.pem\"\n.byte "
    "0\nroots_end:\n.popsection");
#endif
extern char roots[], roots_end[];

const long rhun_curl_global_default = CURL_GLOBAL_DEFAULT;
const long rhun_curl_tls13_min = CURL_SSLVERSION_TLSv1_3;
const long rhun_curl_tls13_max = CURL_SSLVERSION_MAX_TLSv1_3;
const long rhun_curl_header_separate = CURLHEADER_SEPARATE;
const unsigned rhun_curl_disallow_user = CURLU_DISALLOW_USER;
const unsigned rhun_curl_default_port = CURLU_DEFAULT_PORT;
const int rhun_curl_peer_failed = CURLE_PEER_FAILED_VERIFICATION;
const int rhun_curl_tls_failed = CURLE_SSL_CONNECT_ERROR;
const int rhun_curl_write_failed = CURLE_WRITE_ERROR;

int rhun_curl_url(CURLU *, const char *, unsigned);
int rhun_curl_port(CURLU *, char **, unsigned);
int rhun_curl_status(CURL *, long *);
int rhun_curl_resolved(CURLU *, char **);
struct curl_blob rhun_curl_roots(void);

int rhun_curl_url(CURLU *url, const char *text, unsigned flags) {
  return curl_url_set(url, CURLUPART_URL, text, flags);
}
int rhun_curl_port(CURLU *url, char **port, unsigned flags) {
  return curl_url_get(url, CURLUPART_PORT, port, flags);
}
int rhun_curl_status(CURL *handle, long *status) {
  return curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, status);
}
int rhun_curl_resolved(CURLU *url, char **target) {
  return curl_url_get(url, CURLUPART_URL, target, 0);
}
struct curl_blob rhun_curl_roots(void) {
  return (struct curl_blob){roots, roots_end - roots, CURL_BLOB_NOCOPY};
}

#define BIND(name, type)                                                       \
  int rhun_curl_##name(CURL *, type);                                          \
  int rhun_curl_##name(CURL *handle, type value) {                             \
    return curl_easy_setopt(handle, CURLOPT_##name, value);                    \
  }
BIND(PROTOCOLS_STR, const char *)
BIND(REDIR_PROTOCOLS_STR, const char *)
BIND(DISALLOW_USERNAME_IN_URL, long)
BIND(SSLVERSION, long)
BIND(TLS13_CIPHERS, const char *)
BIND(SSL_VERIFYHOST, long)
BIND(SSL_VERIFYPEER, long)
BIND(CAINFO_BLOB, struct curl_blob *)
BIND(PROXY_SSLVERSION, long)
BIND(PROXY_TLS13_CIPHERS, const char *)
BIND(PROXY_SSL_VERIFYHOST, long)
BIND(PROXY_SSL_VERIFYPEER, long)
BIND(PROXY_CAINFO_BLOB, struct curl_blob *)
BIND(SUPPRESS_CONNECT_HEADERS, long)
BIND(HEADEROPT, long)
BIND(PROXY, const char *)
BIND(NOPROXY, const char *)
BIND(NOSIGNAL, long)
BIND(URL, const char *)
BIND(FOLLOWLOCATION, long)
BIND(TIMEOUT_MS, long)
BIND(HTTPHEADER, struct curl_slist *)
BIND(POSTFIELDSIZE, long)
BIND(POSTFIELDS, const char *)
BIND(WRITEFUNCTION, curl_write_callback)
BIND(WRITEDATA, void *)
BIND(XFERINFOFUNCTION, curl_xferinfo_callback)
BIND(NOPROGRESS, long)
BIND(MAXREDIRS, long)
BIND(CONNECTTIMEOUT, long)
BIND(LOW_SPEED_LIMIT, long)
BIND(LOW_SPEED_TIME, long)
BIND(FAILONERROR, long)
BIND(USERAGENT, const char *)
BIND(HEADERFUNCTION, curl_write_callback)
BIND(HEADERDATA, void *)
BIND(RANGE, const char *)
