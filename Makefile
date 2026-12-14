COSMO := $(shell mise where github:jart/cosmopolitan)
.DELETE_ON_ERROR:
export PATH := $(COSMO)/bin:$(PATH)
CURL = build/curl-8.24.0
TLS = build/tls
# Both stage variants and the builder must stay warning-clean on both CPUs.
WARN = -Wall -Wextra -Werror -Wformat=2 -Wshadow -Wstrict-prototypes -Wmissing-prototypes -Wvla -Wundef -Wcast-qual
# Cosmopolitan 5.0.0's PTHREAD_MUTEX_INITIALIZER omits the trailing fields.
FLAGS = $(WARN) -Wno-missing-field-initializers -Os -D_COSMO_SOURCE -I$(CURL)/include -I$(TLS)/include
LIBS = $(CURL)/lib/.libs/libcurl.a $(TLS)/library/libmbedtls.a $(TLS)/library/libmbedx509.a $(TLS)/library/libmbedcrypto.a

all: build/elide-install.exe

build/deps: scripts/deps.sh scripts/configure.sh scripts/sources.sh
	sh scripts/deps.sh
	touch $@

COMMON = scripts/ephemeral.py src/provenance.c src/provenance.h src/release.h src/seal.h src/seal.c build/deps
UI = src/report.h src/sandbox.h src/integration.h src/transport.h src/guide.h src/skin.h src/ui.h src/terminal.h src/tern.h
STAGE = src/report.c src/sandbox.c src/provenance.c src/integration.c src/guide.c src/questions.c src/stage.c src/skin.c src/ui.c src/terminal.c src/tern.c src/unpack.c src/fetch.c src/seal.c
CRYPTO = $(TLS)/library/libmbedcrypto.a

build/stage.exe: $(STAGE) $(UI) src/archive_path.h src/work.h $(firstword $(MAKEFILE_LIST)) $(COMMON)
	$(COSMO)/bin/cosmocc $(FLAGS) -o $@ $(STAGE) $(LIBS)
	python3 scripts/ephemeral.py $@

NATIVE = src/native.c scripts/native/macos.sh scripts/native/windows.ps1

build/signed-stage.exe: $(NATIVE) $(STAGE) $(UI) src/archive_path.h src/work.h $(firstword $(MAKEFILE_LIST)) $(COMMON) src/pgp.c
	$(COSMO)/bin/cosmocc $(FLAGS) -DREQUIRE_SIGNATURE -o $@ $(STAGE) src/pgp.c src/native.c $(LIBS)
	python3 scripts/ephemeral.py $@

# A Mac can compile the Apple SDK template locally. Linux CI takes the
# digest-checked result from the same checkout and assembles the final APE.
MACOS ?= $(if $(filter Darwin,$(shell uname -s)),1,$(if $(wildcard build/macos-stage.z),1,0))
MACDEPS = build/macos/deps
MACSRC = $(filter-out src/sandbox.c,$(STAGE)) src/pgp.c src/native.c src/macos/platform.c src/macos/gui.m src/macos/resources.S
ifeq ($(shell uname -s),Darwin)
$(MACDEPS)/.ready: scripts/macos/deps.sh scripts/sources.sh scripts/configure.sh
	sh scripts/macos/deps.sh

build/macos-stage.z: $(MACSRC) $(UI) src/archive_path.h src/work.h src/release.h src/seal.h src/provenance.h src/macos/payload.h src/macos/include/cosmo.h scripts/native/macos.sh $(MACDEPS)/.ready $(firstword $(MAKEFILE_LIST))
	mkdir -p build/macos/include/libc
	cp "$(COSMO)/include/libc/zip.h" build/macos/include/libc/
	PATH=/usr/bin:/bin:/usr/sbin:/sbin clang $(WARN) -Os -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -fobjc-arc \
	  -DRHUN_MACOS -DREQUIRE_SIGNATURE -Isrc -Isrc/macos/include -isystem build/macos/include -isystem $(MACDEPS)/include \
	  $(MACSRC) $(MACDEPS)/lib/*.a -lz -framework AppKit -framework CoreFoundation -framework SystemConfiguration \
	  -Wl,-no_adhoc_codesign -Wl,-dead_strip -o build/macos/Installer
	/usr/bin/lipo -archs build/macos/Installer
	python3 -c 'import pathlib, zlib; p = pathlib.Path("build/macos/Installer").read_bytes(); assert p.count(b"Rhun-mac-v1-") == 2; pathlib.Path("$@").write_bytes(zlib.compress(p, 9))'
endif

ifeq ($(MACOS),1)
APPLE = src/apple.c
APPLE_DEPS = src/macos/payload.h scripts/macos/sign.sh build/macos-stage.z
APPLE_FLAGS = -DWITH_MACOS
endif

# Rebuild if a publisher toggles template inclusion in an existing tree.
build/mode-$(MACOS):
	mkdir -p build
	rm -f build/mode-0 build/mode-1
	touch $@

build/rhun.exe: build/mode-$(MACOS) $(firstword $(MAKEFILE_LIST)) $(APPLE) $(APPLE_DEPS) src/builder.h src/builder.c src/cdn.c src/cdn.h scripts/bootstrap/install.sh scripts/bootstrap/install.ps1 $(COMMON) src/pgp.c build/stage.exe build/signed-stage.exe
	$(COSMO)/bin/cosmocc $(FLAGS) -DBUILDER $(APPLE_FLAGS) -o $@ src/builder.c $(APPLE) src/cdn.c src/seal.c src/provenance.c src/pgp.c $(CRYPTO)
	python3 scripts/ephemeral.py $@

build/elide-install.exe: build/rhun.exe examples/elide.rhun
	rm -f $@.tmp
	sh build/rhun.exe examples/elide.rhun $@.tmp
	mv $@.tmp $@
