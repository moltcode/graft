INSTAR ?= ../instar/instar
INSTAR_DIR ?= ../instar
CC ?= cc
SDK := $(firstword $(wildcard /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk))
SYSROOT := $(if $(SDK),-isysroot $(SDK))
RT_SRCS := $(INSTAR_DIR)/runtime/rt.c $(sort $(wildcard $(INSTAR_DIR)/runtime/rt_*.c))
ARCH := $(shell uname -m)
ASM_SRC := $(if $(filter arm64 aarch64,$(ARCH)),$(INSTAR_DIR)/runtime/ctx_arm64.S,$(INSTAR_DIR)/runtime/ctx_x86_64.S)

.PHONY: all build check test test-unit test-asan test-e2e clean

all: build

bin:
	mkdir -p bin

check:
	$(INSTAR) check .

test-unit:
	$(INSTAR) test .

# Run the XDR and NFS decoders + runtime under AddressSanitizer + UBSan
test-asan: | bin
	sh tests/run_asan.sh $(INSTAR_DIR)

test-e2e: build
	sh tests/e2e_mount.sh ./bin/graft

test: test-unit test-asan test-e2e

build: | bin
	$(INSTAR) build . --release -o bin/graft

clean:
	rm -rf bin
