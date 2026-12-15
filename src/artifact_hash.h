#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Each worker owns its slot until the foreground thread has joined it.
bool artifact_init(unsigned slot, bool blake3);
bool artifact_update(unsigned slot, const uint8_t *data, size_t n);
bool artifact_final(unsigned slot, uint8_t out[32]);
const char *artifact_backend(bool blake3);
