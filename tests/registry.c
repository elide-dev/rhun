// Exercise the Windows branch using in-memory keys, including the plan/apply
// boundary. Never read or write the host registry, even on a Windows runner.
#include <assert.h>
#include <cosmo.h>
#include <sys/stat.h>

#undef IsWindows
#define IsWindows() true
#define GetFullPathName mockFullPath
#define RegCreateKeyEx mockCreate
#define RegOpenKeyEx mockOpen
#define RegQueryValueEx mockRead
#define RegSetValueEx mockWrite
#define RegCloseKey mockClose
static int mockStat(const char *, struct stat *);
#define lstat mockStat
#include "integration.c"

#define BIN "C:\\My Files\\Example\\bin"
#define APP BIN "\\example.exe"

static struct {
  int type;
  unsigned bytes;
  char16_t value[32767];
} keys[3];
static int creates, writes;

static int mockStat(const char *path, struct stat *s) {
  assert(!strcasecmp(path, BIN) || !strcasecmp(path, APP));
  s->st_mode = !strcasecmp(path, BIN) ? S_IFDIR : S_IFREG;
  return 0;
}
uint32_t mockFullPath(const char16_t *s, uint32_t count, char16_t *out,
                      char16_t **end) {
  uint32_t i = 0;
  while (*s) {
    assert(i + 1 < count);
    out[i++] = *s == '/' ? '\\' : *s;
    s++;
  }
  out[i] = 0;
  return i;
}

int mockOpen(int64_t root, const char16_t *path, uint32_t opts, int rights,
             int64_t *key) {
  assert(root == -2147483647 && rights == kNtKeyQueryValue);
  char *name = utf16to8(path, -1, NULL);
  assert(!strcmp(name, "Environment") ||
         !strcmp(name, APP_PATHS "example.exe"));
  *key = !strcmp(name, "Environment") ? 1 : 2;
  free(name);
  return 0;
}

int mockCreate(int64_t root, const char16_t *path, uint32_t reserved,
               int16_t *cls, uint32_t opts, int rights,
               const struct NtSecurityAttributes *sec, int64_t *key,
               uint32_t *disposition) {
  assert(rights == (kNtKeyQueryValue | kNtKeySetValue));
  creates++;
  return mockOpen(root, path, 0, kNtKeyQueryValue, key);
}

int mockRead(int64_t key, const char16_t *name, uint32_t *reserved, int *type,
             unsigned char *value, uint32_t *bytes) {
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

int mockWrite(int64_t key, const char16_t *name, uint32_t reserved, int type,
              const unsigned char *value, uint32_t bytes) {
  assert(key == 1 ? !memcmp(name, u"Path", sizeof u"Path") : !*name);
  assert(bytes <= sizeof keys[key].value);
  writes++;
  keys[key].type = type;
  keys[key].bytes = bytes;
  memcpy(keys[key].value, value, bytes);
  return 0;
}

int mockClose(int64_t key) { return 0; }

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
  assert(writes == 2);
  return 0;
}
