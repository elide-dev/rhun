#pragma once
#include "seal.h"

bool write_new(const char *, const Byte *, size_t, int);
int build_macos(int, char **, const Config *, const Byte *, size_t,
                const Release *);
