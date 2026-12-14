// Exercise the Windows branch using in-memory keys, including the plan/apply
// boundary. Never read or write the host registry, even on a Windows runner.
#include "integration.h"
#include "os_abi.h"
#include <assert.h>
#include <libc/nt/enum/keyaccess.h>
#include <libc/nt/enum/regtype.h>
#include <libc/nt/errors.h>
#include <libc/nt/registry.h>
#include <libc/x/x.h>
#include <stdlib.h>
#include <string.h>

#ifndef RHUN_REGISTRY_TEST
#error "Use the in-memory Windows test build"
#endif
#define APP_PATHS "Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\"
#define BIN "C:\\My Files\\Example\\bin"
#define APP BIN "\\example.exe"

static struct {
  int type;
  unsigned bytes;
  char16_t value[32767];
} keys[3];
static int creates, writes;

bool os_lstat(const char *path, struct os_stat *s) {
  assert(!strcasecmp(path, BIN) || !strcasecmp(path, APP));
  *s = (struct os_stat){.directory = !strcasecmp(path, BIN),
                        .regular = !strcasecmp(path, APP)};
  return true;
}

uint32_t GetFullPathName(const char16_t *, uint32_t, char16_t *, char16_t **);
uint32_t GetFullPathName(const char16_t *s, uint32_t count, char16_t *out,
                         char16_t **end) {
  assert(!end);
  uint32_t i = 0;
  while (*s) {
    assert(i + 1 < count);
    out[i++] = *s == '/' ? '\\' : *s;
    s++;
  }
  out[i] = 0;
  return i;
}

int RegOpenKeyEx(int64_t root, const char16_t *path, uint32_t opts, int rights,
                 int64_t *key) {
  assert(root == -2147483647 && !opts && rights == kNtKeyQueryValue);
  char *name = utf16to8(path, -1, NULL);
  assert(!strcmp(name, "Environment") ||
         !strcmp(name, APP_PATHS "example.exe"));
  *key = !strcmp(name, "Environment") ? 1 : 2;
  free(name);
  return 0;
}

int RegCreateKeyEx(int64_t root, const char16_t *path, uint32_t reserved,
                   int16_t *cls, uint32_t opts, int rights,
                   const struct NtSecurityAttributes *sec, int64_t *key,
                   uint32_t *disposition) {
  assert(!reserved && !cls && !opts && !sec && !disposition);
  assert(rights == (kNtKeyQueryValue | kNtKeySetValue));
  creates++;
  return RegOpenKeyEx(root, path, 0, kNtKeyQueryValue, key);
}

int RegQueryValueEx(int64_t key, const char16_t *name, uint32_t *reserved,
                    int *type, unsigned char *value, uint32_t *bytes) {
  assert(!reserved && (key == 1 || key == 2));
  assert(key == 1 ? !memcmp(name, u"Path", sizeof u"Path") : !*name);
  if (!keys[key].type)
    return kNtErrorFileNotFound;
  if (*bytes < keys[key].bytes)
    return kNtErrorMoreData;
  *type = keys[key].type;
  *bytes = keys[key].bytes;
  memcpy(value, keys[key].value, *bytes);
  return 0;
}

int RegSetValueEx(int64_t key, const char16_t *name, uint32_t reserved,
                  int type, const unsigned char *value, uint32_t bytes) {
  assert(!reserved && (key == 1 || key == 2));
  assert(key == 1 ? !memcmp(name, u"Path", sizeof u"Path") : !*name);
  assert(bytes <= sizeof keys[key].value);
  writes++;
  keys[key].type = type;
  keys[key].bytes = bytes;
  memcpy(keys[key].value, value, bytes);
  return 0;
}

int RegCloseKey(int64_t key) {
  assert(key == 1 || key == 2);
  return 0;
}

int main(void) {
  Integration opt = {.add_path = true, .reg = true};
  char16_t before[] = u"%USERPROFILE%\\bin;C:\\工具";
  keys[1].type = kNtRegExpandSz;
  keys[1].bytes = sizeof before;
  memcpy(keys[1].value, before, sizeof before);
  assert(!integration_plan(&opt, "C:\\test;injected", "Example"));
  assert(integration_plan(&opt, "/C/My Files/Example", "Example"));
  assert(!creates && !writes);
  assert(integration_apply(&opt));
  assert(creates == 2 && writes == 2);
  char16_t after[] = u"%USERPROFILE%\\bin;C:\\工具;C:\\My Files\\Example\\bin";
  assert(keys[1].type == kNtRegExpandSz && keys[1].bytes == sizeof after);
  assert(!memcmp(keys[1].value, after, sizeof after));
  char *app = utf16to8(keys[2].value, -1, NULL);
  assert(keys[2].type == kNtRegSz && !strcmp(app, APP));
  free(app);
  assert(integration_apply(&opt));
  assert(writes == 2);
  assert(!integration_plan(&opt, "C:\\Other", "Example"));
  opt.reg = false;
  keys[1].type = kNtRegSz;
  assert(integration_plan(&opt, "C:\\my files\\EXAMPLE", "Example"));
  assert(integration_apply(&opt));
  assert(writes == 2);
  keys[1].bytes--;
  assert(!integration_plan(&opt, "C:\\Other", "Example"));
  keys[1].bytes++;
  keys[1].value[2] = 0;
  assert(!integration_plan(&opt, "C:\\Other", "Example"));
  keys[1].type = kNtRegBinary;
  keys[1].bytes = sizeof before;
  memcpy(keys[1].value, before, sizeof before);
  assert(!integration_plan(&opt, "C:\\Other", "Example"));
  keys[1].type = kNtRegSz;
  keys[1].bytes = sizeof keys[1].value;
  for (size_t i = 0; i < 32767; i++)
    keys[1].value[i] = 'x';
  // Neither a full unterminated value nor a complete one that leaves no
  // room for the new entry may cause an out-of-bounds scan or a write.
  assert(!integration_plan(&opt, "C:\\Other", "Example"));
  keys[1].value[32766] = 0;
  assert(!integration_plan(&opt, "C:\\Other", "Example"));
  assert(writes == 2);
  return 0;
}
