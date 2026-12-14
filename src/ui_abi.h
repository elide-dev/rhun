#pragma once
#include <stdbool.h>

// OS-defined types are not available to Zig's freestanding C backend.
bool ui_executable(const char *);
void *ui_opendir(const char *);
const char *ui_readdir(void *);
int ui_next_entry(void *, const char **);
void ui_closedir(void *);

bool ui_winsize(int, int *, int *);
bool ui_tty(bool);
bool ui_probe_begin(void);
bool ui_probe_end(void);
int ui_poll(int);
bool ui_spawn(void *(*)(void *));
void ui_join(void);
void ui_lock(void);
void ui_unlock(void);
