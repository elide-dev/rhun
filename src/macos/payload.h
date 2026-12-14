#pragma once
#include "../seal.h"
#include <stddef.h>

// The builder fills exactly one fixed-size section per Mach-O slice. Neither
// the verifier nor the installer executes the embedded APE or unpacks it to
// disk.
#define MAC_CAPACITY (5u << 20)
#define MAC_SLOT "Rhun-mac-v1-f372fcb7c9284b859aa3"
typedef struct {
  char marker[40];
  Config cfg;
  uint64_t size;
  Byte image[MAC_CAPACITY];
} MacPayload;
_Static_assert(offsetof(MacPayload, image) == 656, "unexpected payload layout");

void macos_inspect(Release *);
bool macos_bundle(void);
int macos_gui(const Release *);
