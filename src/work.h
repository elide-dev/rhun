#pragma once
#include "ui.h"
#include <pthread.h>
#include <stdatomic.h>
#define MAX_JOBS 16
extern int jobs;
extern atomic_int interrupted;

bool parallel(void *(*)(void *), int);
bool fetch(const Asset *, unsigned char *);
bool unpack(unsigned char *, size_t, const char *, const Asset *, bool);
double sample_mbps(const Asset *);
int native_run(Asset *, char *path, bool verify_only);
