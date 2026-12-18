#pragma once
#include <cosmo.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define SLOT (256u << 10)
#define MAX_ASSETS 128
#define MAX_COMPONENTS 64
typedef struct {
  char os[16], arch[16], cpu[16], flavor[32], format[12];
  unsigned long long size;
  char sha[65], url[1024], github[1024];
  char publisher[65], member[256];
  unsigned entries;
  unsigned long long expanded;
  char roots[512], component[32], requirement[24];
  bool blake3, release_subject;
  uint16_t chunk_start;
} Asset;
enum Question { METHOD, PATH_CHANGE, CLEANUP, CONFIRM, REPORT, QUESTION_COUNT };
typedef struct {
  bool attested, interactive, opt_out;
  char endpoint[512], project[129];
  char *proof;
  char source[160], commit[41];
  char *release_bundle;
  char release_repository[160], release_tag[128], release_commit[41];
  char questions[QUESTION_COUNT][128];
  char name[32], version[48];
  unsigned color, count;
  char skin[12];
  unsigned rgb[3];
  bool palette;
  char directory[64], home_env[64], manifest[64], launcher[64];
  char publishing_ref[144];
  char rules[MAX_COMPONENTS][512];
  size_t rule_count;
  Asset assets[MAX_ASSETS];
  unsigned char chunks[2048][32];
} Release;

bool token(const char *);
bool valid_skin(const char *);
bool native_asset(const Asset *);
bool parse(char *, Release *);
_Noreturn void die(const char *);
