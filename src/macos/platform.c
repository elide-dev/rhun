#include "payload.h"
#include "sandbox.h"
#include <CoreFoundation/CoreFoundation.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>

__attribute__((used,
               section("__DATA_CONST,__rhun"))) static const MacPayload slot = {
    .marker = MAC_SLOT};

void macos_inspect(Release *release) {
  unsigned long len = 0;
  const MacPayload *p = (const void *)getsectiondata(
      &_mh_execute_header, "__DATA_CONST", "__rhun", &len);
  if (!p || len != sizeof *p || p->size > sizeof p->image || !p->cfg.key[0] ||
      memcmp(p->cfg.stamp, STAMP, sizeof STAMP))
    die("missing or invalid signed macOS release");
  inspect(p->image, p->size, &p->cfg, release);
}

bool macos_bundle(void) {
  char path[PATH_MAX];
  uint32_t n = sizeof path;
  if (_NSGetExecutablePath(path, &n))
    die("cannot identify installer path");
  return strstr(path, ".app/Contents/MacOS/") != NULL;
}

bool isutf8(const char *s, size_t size) {
  CFStringRef str = CFStringCreateWithBytes(NULL, (const UInt8 *)s, size,
                                            kCFStringEncodingUTF8, false);
  if (!str)
    return false;
  CFRelease(str);
  return true;
}

const char *sandbox_plan(bool require) {
  return require ? NULL : "unavailable";
}
