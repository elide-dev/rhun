#pragma once
#include <stdbool.h>

// Call once on the single-threaded plan path, before probing the environment.
// Returns the enforced mode. NULL means fail closed and do not print the plan.
const char *sandbox_plan(bool require);
