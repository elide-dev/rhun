#pragma once
#include <stdbool.h>
#include <stddef.h>

// One serialized, noninteractive TSP flow surface. The caller must first apply
// its ordinary output policy (plain text, agents, color, reduced motion).
bool tern_open(const char *name, const char *version, const unsigned rgb[3]);
void tern_progress(const char *phase, size_t done, size_t total);
void tern_close(bool success);
bool tern_help(const char *, const char *, const unsigned rgb[3]);
void tern_option(const char *, const char *);
void tern_end_help(void);
