COSMO := $(shell mise where github:jart/cosmopolitan)
.DELETE_ON_ERROR:
export PATH := $(COSMO)/bin:$(PATH)
CURL = build/curl-8.24.0
TLS = build/tls
FLAGS = -Os -D_COSMO_SOURCE -I$(CURL)/include -I$(TLS)/include
LIBS = $(CURL)/lib/.libs/libcurl.a $(TLS)/library/libmbedtls.a $(TLS)/library/libmbedx509.a $(TLS)/library/libmbedcrypto.a

all: build/elide-install.exe

build/deps: scripts/deps.sh scripts/configure.sh
	sh scripts/deps.sh
	touch $@

COMMON = scripts/ephemeral.py src/provenance.c src/provenance.h src/release.h src/seal.h src/seal.c build/deps
UI = src/report.h src/sandbox.h src/integration.h src/transport.h src/guide.h src/skin.h src/ui.h src/terminal.h src/tern.h
STAGE = src/report.c src/sandbox.c src/provenance.c src/integration.c src/guide.c src/questions.c src/stage.c src/skin.c src/ui.c src/terminal.c src/tern.c src/unpack.c src/fetch.c src/seal.c
CRYPTO = $(TLS)/library/libmbedcrypto.a

build/stage.exe: $(STAGE) $(UI) src/work.h $(COMMON)
	$(COSMO)/bin/cosmocc $(FLAGS) -o $@ $(STAGE) $(LIBS)
	python3 scripts/ephemeral.py $@

NATIVE = src/native.c scripts/native/macos.sh scripts/native/windows.ps1

build/signed-stage.exe: $(NATIVE) $(STAGE) $(UI) src/work.h $(COMMON) src/pgp.c
	$(COSMO)/bin/cosmocc $(FLAGS) -DREQUIRE_SIGNATURE -o $@ $(STAGE) src/pgp.c src/native.c $(LIBS)
	python3 scripts/ephemeral.py $@

build/rhun.exe: src/builder.c src/cdn.c src/cdn.h scripts/bootstrap/install.sh scripts/bootstrap/install.ps1 $(COMMON) src/pgp.c build/stage.exe build/signed-stage.exe
	$(COSMO)/bin/cosmocc $(FLAGS) -DBUILDER -o $@ src/builder.c src/cdn.c src/seal.c src/provenance.c src/pgp.c $(CRYPTO)
	python3 scripts/ephemeral.py $@

build/elide-install.exe: build/rhun.exe examples/elide.rhun
	rm -f $@.tmp
	sh build/rhun.exe examples/elide.rhun $@.tmp
	mv $@.tmp $@
