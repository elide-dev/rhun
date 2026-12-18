# The TLS fixture invokes this Makefile from a separate working directory.
PROJECT := $(dir $(firstword $(MAKEFILE_LIST)))
TOOLCHAIN := $(addprefix $(PROJECT),mise.toml mise.lock)
COSMO := $(shell cd "$(PROJECT)" && mise where github:jart/cosmopolitan)
.DELETE_ON_ERROR:
export PATH := $(COSMO)/bin:$(PATH)
CURL = build/curl-8.24.0
TLS = build/tls
XZ = $(PROJECT)build/xz
XZFLAGS = -isystem $(XZ)/linux/lib/xz
ZSTD = $(PROJECT)build/zstd
ZSTDFLAGS = -isystem $(ZSTD)/lib
DEFLATE = $(PROJECT)build/deflate
ZNG = $(PROJECT)build/zlib-ng
ZIPFLAGS = -O3 -fno-strict-aliasing -isystem $(DEFLATE)
HASH = $(PROJECT)build/hash
HASHFLAGS = -O3 -fno-strict-aliasing -isystem $(HASH) -isystem $(HASH)/blake3/c
KERNELS = sse2 sse41 avx2 avx512
HASHERS = build/artifact-hash.o $(addprefix build/blake3-,$(addsuffix .o,$(KERNELS)))
# Both stage variants and the builder must stay warning-clean on both CPUs.
WARN = -Wall -Wextra -Werror -Wformat=2 -Wshadow -Wstrict-prototypes -Wmissing-prototypes -Wvla -Wundef -Wcast-qual
# Cosmopolitan's PTHREAD_MUTEX_INITIALIZER omits the trailing fields.
FLAGS = $(WARN) -Wno-missing-field-initializers -Os -D_COSMO_SOURCE -I$(CURL)/include -I$(TLS)/include
LIBS = $(CURL)/lib/.libs/libcurl.a $(TLS)/library/libmbedtls.a $(TLS)/library/libmbedx509.a $(TLS)/library/libmbedcrypto.a

all: build/elide-install.exe

$(XZ)/.ready: $(PROJECT)scripts/xz.sh $(PROJECT)scripts/sources.sh
	cd "$(PROJECT)" && sh scripts/xz.sh

$(ZSTD)/.ready: $(PROJECT)scripts/zstd.sh $(PROJECT)scripts/sources.sh
	cd "$(PROJECT)" && sh scripts/zstd.sh

$(DEFLATE)/.ready: $(PROJECT)scripts/deflate.sh $(PROJECT)scripts/sources.sh
	cd "$(PROJECT)" && sh scripts/deflate.sh

$(HASH)/.ready: $(PROJECT)scripts/hash.sh $(PROJECT)scripts/sources.sh
	cd "$(PROJECT)" && sh scripts/hash.sh

build/blake3-%.o: $(HASH)/.ready $(TOOLCHAIN) $(firstword $(MAKEFILE_LIST))
	$(COSMO)/bin/cosmocc $(WARN) $(HASHFLAGS) -c $(HASH)/$*.c -o $@

HASH_SRC = src/artifact_hash.c src/artifact_hash.h $(HASH)/.ready $(TOOLCHAIN) $(firstword $(MAKEFILE_LIST))
# GCC 16 misdiagnoses the four-lane BLAKE3 parent reduction on ARM when
# inlining its two bounded memcpy calls. Keep those calls out of line.
build/artifact-hash.o: $(HASH_SRC) build/deps
	$(COSMO)/bin/cosmocc $(FLAGS) $(HASHFLAGS) -fno-builtin-memcpy -c $< -o $@

build/fast-zip.o: src/fast_zip.c $(DEFLATE)/.ready $(TOOLCHAIN) $(firstword $(MAKEFILE_LIST))
	$(COSMO)/bin/cosmocc $(WARN) $(ZIPFLAGS) -D_COSMO_SOURCE -c $< -o $@

build/deps: scripts/deps.sh scripts/configure.sh scripts/sources.sh $(TOOLCHAIN)
	sh scripts/deps.sh
	touch $@

ZIG = $(wildcard src/*.zig) src/zig-include/stdarg.h scripts/compile.sh scripts/emit.sh $(firstword $(MAKEFILE_LIST)) $(TOOLCHAIN)
HEADERS = $(wildcard src/*.h)
ABI = src/runtime_abi.c src/os_abi.c src/crypto_abi.c
STAGE = $(ABI) src/stage_abi.c src/ui_abi.c src/curl_abi.c
CRYPTO = $(TLS)/library/libmbedcrypto.a
APE_SOURCE = $(COSMO)/bin/ape-m1.c
APE_LOADER = $(PROJECT)build/ape-m1
COMMON = $(HEADERS) scripts/ephemeral.py $(APE_LOADER) build/deps
NATIVE = scripts/native/macos.sh scripts/native/windows.ps1

# Cross-compile the pinned Apple silicon loader once, including on Linux.
# This is independent of the optional Universal 2 installer template.
$(APE_LOADER): $(APE_SOURCE) $(PROJECT)scripts/loader.py $(TOOLCHAIN)
	python3 $(PROJECT)scripts/loader.py $< $@

# Generate once per feature set. Only the target ABI adapters receive the
# SDK headers and the strict hand-written C warning policy.
# Changing or removing a custom renderer must invalidate embedded stages.
export TUI
.PHONY: check-tui
build/zig/tui-config: check-tui
	@mkdir -p build/zig
	@printf '%s\n' "$$TUI" > $@.tmp
	@cmp -s $@.tmp $@ || mv $@.tmp $@
	@rm -f $@.tmp

build/zig/%.o: $(ZIG) build/zig/tui-config $(TUI)
	COSMO="$(COSMO)" sh scripts/compile.sh $* $@

# Optimize the decoder loops independently of the size-optimized launcher.
$(ZNG)/.ready: $(PROJECT)scripts/zlib-ng.sh $(PROJECT)scripts/sources.sh
	cd "$(PROJECT)" && sh scripts/zlib-ng.sh

build/inflate-ng.o: src/inflate_ng.c $(ZNG)/.ready $(TOOLCHAIN) $(firstword $(MAKEFILE_LIST))
	$(COSMO)/bin/cosmocc $(WARN) -O3 -fno-strict-aliasing -isystem $(ZNG) -c $< -o $@

DECODERS = build/fast-zip.o build/archive.o build/inflate-ng.o
ARCHIVE = src/archive_abi.c src/xz_block.h $(XZ)/.ready $(ZSTD)/.ready $(firstword $(MAKEFILE_LIST))
ARCHIVEFLAGS = -O3 -fno-strict-aliasing $(XZFLAGS) $(ZSTDFLAGS)
build/archive.o: $(ARCHIVE) $(TOOLCHAIN) $(ZNG)/.ready
	$(COSMO)/bin/cosmocc $(WARN) -Wno-missing-field-initializers -D_COSMO_SOURCE -isystem $(ZNG) $(ARCHIVEFLAGS) -c $< -o $@

build/stage.exe: build/zig/stage.o $(STAGE) $(COMMON) $(DECODERS) $(HASHERS)
	$(COSMO)/bin/cosmocc $(FLAGS) -o $@ $< $(STAGE) $(DECODERS) $(HASHERS) $(LIBS)
	python3 scripts/ephemeral.py $@ $(APE_SOURCE) $(APE_LOADER)

build/signed-stage.exe: build/zig/signed.o $(NATIVE) $(STAGE) $(COMMON) $(DECODERS) $(HASHERS)
	$(COSMO)/bin/cosmocc $(FLAGS) -DREQUIRE_SIGNATURE -o $@ $< $(STAGE) $(DECODERS) $(HASHERS) $(LIBS)
	python3 scripts/ephemeral.py $@ $(APE_SOURCE) $(APE_LOADER)

# Run the same known answers against the actual installer objects and a
# separate build with both algorithms forced down their portable paths.
.PHONY: test-hash
test-hash: $(HASHERS) tests/hash_backend.c $(APE_LOADER)
	$(COSMO)/bin/cosmocc $(FLAGS) -Isrc -o build/hash-test.exe tests/hash_backend.c $(HASHERS) $(CRYPTO)
	$(COSMO)/bin/cosmocc $(FLAGS) $(HASHFLAGS) -Isrc -DRHUN_HASH_PORTABLE -o build/hash-portable-test.exe tests/hash_backend.c src/artifact_hash.c $(CRYPTO)
	python3 scripts/ephemeral.py build/hash-test.exe $(APE_SOURCE) $(APE_LOADER)
	python3 scripts/ephemeral.py build/hash-portable-test.exe $(APE_SOURCE) $(APE_LOADER)
	python3 tests/hash_backend.py build/hash-test.exe build/hash-portable-test.exe

# A Mac can compile the Apple SDK template locally. Linux CI takes the
# digest-checked result from the same checkout and assembles the final APE.
MACOS ?= $(if $(filter Darwin,$(shell uname -s)),1,$(if $(wildcard build/macos-stage.z),1,0))
MACDEPS = build/macos/deps
MAC_HASHERS = build/apple-artifact-hash.o $(addprefix build/apple-blake3-,$(addsuffix .o,$(KERNELS)))
MACSRC = $(STAGE) src/macos/platform.c src/macos/gui.m src/macos/resources.S build/fast-zip-macos.o build/archive-macos.o $(MAC_HASHERS)
ifeq ($(shell uname -s),Darwin)
MAC_HASH_CC = PATH=/usr/bin:/bin:/usr/sbin:/sbin clang $(WARN) $(HASHFLAGS) -arch arm64 -arch x86_64 -mmacosx-version-min=12.0
build/apple-blake3-%.o: $(HASH)/.ready $(firstword $(MAKEFILE_LIST))
	$(MAC_HASH_CC) -c $(HASH)/$*.c -o $@

build/apple-artifact-hash.o: $(HASH_SRC) $(MACDEPS)/.ready
	$(MAC_HASH_CC) -isystem $(MACDEPS)/include -c $< -o $@

.PHONY: test-hash-macos
test-hash-macos: $(MAC_HASHERS) tests/hash_backend.c
	$(MAC_HASH_CC) -Isrc -o build/hash-test-macos tests/hash_backend.c $(MAC_HASHERS) $(MACDEPS)/lib/libmbedcrypto.a
	$(MAC_HASH_CC) -Isrc -isystem $(MACDEPS)/include -DRHUN_HASH_PORTABLE -o build/hash-portable-test-macos tests/hash_backend.c src/artifact_hash.c $(MACDEPS)/lib/libmbedcrypto.a
	python3 tests/hash_backend.py build/hash-test-macos build/hash-portable-test-macos

build/archive-macos.o: $(ARCHIVE) src/macos/include/cosmo.h
	PATH=/usr/bin:/bin:/usr/sbin:/sbin clang $(WARN) $(ARCHIVEFLAGS) -DRHUN_MACOS -Isrc/macos/include -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -c $< -o $@

build/fast-zip-macos.o: src/fast_zip.c $(DEFLATE)/.ready $(firstword $(MAKEFILE_LIST))
	PATH=/usr/bin:/bin:/usr/sbin:/sbin clang $(WARN) $(ZIPFLAGS) -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -c $< -o $@

$(MACDEPS)/.ready: scripts/macos/deps.sh scripts/sources.sh scripts/configure.sh
	sh scripts/macos/deps.sh

build/macos-stage.z: build/zig/macos.o $(MACSRC) $(HEADERS) src/macos/payload.h src/macos/include/cosmo.h scripts/native/macos.sh $(MACDEPS)/.ready $(firstword $(MAKEFILE_LIST))
	PATH=/usr/bin:/bin:/usr/sbin:/sbin clang $(WARN) -Os -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -fobjc-arc \
	  -DRHUN_MACOS -DREQUIRE_SIGNATURE -Isrc -Isrc/macos/include -isystem $(MACDEPS)/include \
	  $< $(MACSRC) $(MACDEPS)/lib/*.a -lz -framework AppKit -framework CoreFoundation -framework SystemConfiguration \
	  -Wl,-no_adhoc_codesign -Wl,-dead_strip -o build/macos/Installer
	/usr/bin/lipo -archs build/macos/Installer
	python3 -c 'import pathlib, zlib; p = pathlib.Path("build/macos/Installer").read_bytes(); assert p.count(b"Rhun-mac-v1-") == 2; pathlib.Path("$@").write_bytes(zlib.compress(p, 9))'
endif

ifeq ($(MACOS),1)
APPLE = -mac
APPLE_DEPS = src/macos/payload.h scripts/macos/sign.sh build/macos-stage.z
APPLE_FLAGS = -DWITH_MACOS
endif

# Rebuild if a publisher toggles template inclusion in an existing tree.
build/mode-$(MACOS):
	mkdir -p build
	rm -f build/mode-0 build/mode-1
	touch $@

build/rhun.exe: build/zig/builder$(APPLE).o build/mode-$(MACOS) $(APPLE_DEPS) $(STAGE) $(DECODERS) $(HASHERS) src/builder_abi.c scripts/bootstrap/install.sh scripts/bootstrap/install.ps1 $(COMMON) build/stage.exe build/signed-stage.exe
	$(COSMO)/bin/cosmocc $(FLAGS) -DBUILDER $(APPLE_FLAGS) -o $@ $< $(STAGE) src/builder_abi.c $(DECODERS) $(HASHERS) $(LIBS)
	python3 scripts/ephemeral.py $@ $(APE_SOURCE) $(APE_LOADER)

build/elide-install.exe: build/rhun.exe examples/elide.rhun
	rm -f $@.tmp
	sh build/rhun.exe examples/elide.rhun $@.tmp
	mv $@.tmp $@
