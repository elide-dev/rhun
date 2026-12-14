#include "payload.h"
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>

__attribute__((used,
               section("__DATA_CONST,__rhun"))) static const MacPayload slot = {
    .marker = MAC_SLOT};

const MacPayload *macos_payload(size_t *size) {
  return (const void *)getsectiondata(&_mh_execute_header, "__DATA_CONST",
                                       "__rhun", size);
}
bool macos_path(char *path, uint32_t n) {
  return !_NSGetExecutablePath(path, &n);
}
