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

#define SLOT 32768
typedef struct {
  char os[16], arch[16], cpu[16], flavor[32], format[12];
  unsigned long long size;
  char sha[65], url[1024];
  char publisher[65], member[256];
  unsigned entries;
  unsigned long long expanded;
  char roots[512];
  char libc[8];
  unsigned glibc;
} Asset;
enum Question { METHOD, PATH_CHANGE, CLEANUP, CONFIRM, REPORT, QUESTION_COUNT };
typedef struct {
  bool attested, interactive, opt_out;
  char endpoint[512], project[129];
  char *proof;
  char source[160], commit[41];
  char questions[QUESTION_COUNT][128];
  char name[32], version[48];
  unsigned color, count;
  char skin[12];
  unsigned rgb[3];
  bool palette;
  unsigned char dest_scope;
  char dest_name[64], dest_env[64];
  bool upgrade, path_default;
  char manifest[64];
  Asset assets[64];
} Release;

bool token(const char *);
bool valid_skin(const char *);
bool native_asset(const Asset *);
bool parse(char *, Release *);
_Noreturn void die(const char *);
