#pragma once
#include <stdbool.h>

// Call once after flag parsing and before the first sample or download.
// The proxy pointer, if supplied, must remain valid through the transfer.
bool transport_configure(const char *proxy, bool no_proxy);
const char *transport_policy(void);

// Best-effort single HTTPS POST, no redirects, no response output.
// Empty public_token omits the bearer header.
bool transport_post(const char *url, const char *public_token,
                    const char *json);
