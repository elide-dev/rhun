#include <stdbool.h>
#include <stddef.h>
#include <third_party/zlib/zlib.h>

asm(".pushsection .rodata\n"
    "stage:\n.incbin \"build/stage.exe\"\nendstage:\n"
    "sealed:\n.incbin \"build/signed-stage.exe\"\nendsealed:\n"
    ".globl shell_template, ps_template\n"
    "shell_template:\n.incbin \"scripts/bootstrap/install.sh\"\n.byte 0\n"
    "ps_template:\n.incbin \"scripts/bootstrap/install.ps1\"\n.byte 0\n"
    ".popsection");
extern const unsigned char stage[], endstage[], sealed[], endsealed[];
const unsigned char *rhun_template(bool, size_t *);
const unsigned char *rhun_template(bool sign, size_t *n) {
  *n = sign ? endsealed - sealed : endstage - stage;
  return sign ? sealed : stage;
}

#ifdef WITH_MACOS
asm(".pushsection .rodata\n"
    "apple_template:\n.incbin \"build/macos-stage.z\"\napple_end:\n"
    ".globl apple_sign\n"
    "apple_sign:\n.incbin \"scripts/macos/sign.sh\"\n.byte 0\n.popsection");
extern const unsigned char apple_template[], apple_end[];
bool rhun_apple_template(unsigned char *, size_t *);
bool rhun_apple_template(unsigned char *out, size_t *size) {
  uLongf len = *size;
  int status = uncompress(out, &len, apple_template, apple_end - apple_template);
  *size = len;
  return status == Z_OK;
}
#endif
