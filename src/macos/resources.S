.section __TEXT,__const
.globl _licenses, _roots, _roots_end, _mac_adapter
_licenses:
.incbin "build/macos/deps/curl.COPYING"
.incbin "build/macos/deps/mbedtls.LICENSE"
.incbin "build/hash/LICENSE"
.incbin "build/deflate/COPYING"
.incbin "build/zstd/LICENSE"
.incbin "build/xz/COPYING"
.byte 0
_roots:
.incbin "build/macos/deps/ca.pem"
.byte 0
_roots_end:
_mac_adapter:
.incbin "scripts/native/macos.sh"
.byte 0
