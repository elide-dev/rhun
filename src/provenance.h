#pragma once
#include "release.h"

// Consumes the final proof row. The release signature authenticates the keys.
bool verify_provenance(Release *);
