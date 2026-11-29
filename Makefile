CC = clang
PYTHON ?= python3
MACOS_MIN ?= 12.0
FRAMEWORKS = -framework CoreGraphics -framework AudioToolbox -Wl,-needed_framework,AppKit
LDFLAGS = -nostdlib -lSystem $(FRAMEWORKS) -Wl,-dead_strip,-dead_strip_dylibs,-no_exported_symbols,-no_function_starts,-S,-x,-no_data_const,-adhoc_codesign,-headerpad,20

HOST_ARCH := $(shell uname -m)
ifeq ($(HOST_ARCH),x86_64)
NATIVE_BINARY := nes-x86_64
else
NATIVE_BINARY := nes
endif

all: $(NATIVE_BINARY)

nes: nes.s Makefile
	$(CC) -arch arm64 -mmacosx-version-min=$(MACOS_MIN) $(ASFLAGS) $(LDFLAGS) $< -o $@

nes-x86_64: nes_x86_64.s Makefile
	$(CC) -arch x86_64 -mmacosx-version-min=$(MACOS_MIN) $(ASFLAGS) $(LDFLAGS) $< -o $@

nes_x86_64.s: nes.s scripts/translate_x86.py
	$(PYTHON) scripts/translate_x86.py $< > $@.tmp
	mv $@.tmp $@

x86: nes-x86_64

clean:
	rm -f nes nes-x86_64 nes_x86_64.s nes_x86_64.s.tmp *.o

size: $(NATIVE_BINARY)
	@wc -c $(NATIVE_BINARY)
	@size -m $(NATIVE_BINARY)

bench: nes
	@bash scripts/compare_smolnes.sh

test: $(NATIVE_BINARY)
	$(PYTHON) tests/run_tests.py --nes-bin ./$(NATIVE_BINARY) $(TEST_ARGS)

test-x86: nes-x86_64
	$(PYTHON) tests/run_tests.py --nes-bin ./nes-x86_64 $(TEST_ARGS)

test-parity: nes nes-x86_64
	$(PYTHON) tests/run_tests.py --nes-bin ./nes --compare-bin ./nes-x86_64 $(TEST_ARGS)

.DELETE_ON_ERROR:
.PHONY: all x86 clean size bench test test-x86 test-parity
