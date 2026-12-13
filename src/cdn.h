#pragma once
#include "seal.h"

// Resolve descriptor asset locations before signing, or generate immutable
// launch scripts for the final (already authenticated) installer bytes.
void cdn_release(const char *base, const char *prefix, const Byte *, size_t,
                 const char *output);
void bootstrap(const char *base, const char *prefix, const Byte *, size_t,
               const char *directory);
