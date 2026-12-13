#pragma once
#include "release.h"

// The builder patches this record in each architecture before hashing the APE.
#define STAMP "Rhun-v1-keyslot-19e72d642e5b4eea"
typedef unsigned char Byte;
typedef struct {
  char stamp[40];
  uint64_t length;
  Byte key[560];
} Config;
#define MAX_SIG 2048
#define MAX_IMAGE (64u << 20)
typedef struct {
  Byte run[SLOT], sig[MAX_SIG];
  size_t n, s;
} Envelope;
void public_key(Config *, const Byte *, size_t);
void check_signature(const Config *, const Envelope *);
void prepare(const Byte *, const Config *, Envelope *, const Byte *, size_t);
void parse_checked(char *, Release *);
void validate(const Byte *, const Config *, const Envelope *, Release *);
Byte *package(const Byte *, const Config *, const Envelope *, size_t *);
void inspect(const Byte *, size_t, const Config *, Release *);
