# Common tasks. Each runs a zig build step or a script in scripts/, the way
# CI does; `make help` lists them. Plain POSIX make: GNU make and BSD make.

ZIG ?= zig
PYTHON ?= python3
PREFIX ?= /usr/local
BIN = zig-out/bin/pdftools
# make fuzz KIND=image CASES=500
KIND ?= pdf
CASES ?= 2000

.PHONY: all help build optimized test smoke lint check fmt compat release package fuzz serve install uninstall clean

all: build

help:
	@echo "make build      debug build: $(BIN)"
	@echo "make optimized  ReleaseSafe build: $(BIN)"
	@echo "make test       unit tests"
	@echo "make smoke      end-to-end checks of the optimized build"
	@echo "make lint       zig fmt, shellcheck, Python syntax, vendored PDF.js, editor scripts, workflows"
	@echo "make check      test, smoke and lint: what CI requires"
	@echo "make fmt        format the Zig sources"
	@echo "make compat     compare with pdftk, Ghostscript and pdftoppm (needs them)"
	@echo "make release    binaries for every platform in zig-out/release/"
	@echo "make package    release archives and packages in dist/ (needs nfpm, zip)"
	@echo "make fuzz       mutation fuzzing: KIND=pdf|content|image|data|script|xfa|acrojs|pem|keyfile|jpx|jbig2|revocation CASES=N"
	@echo "make serve      start the editor: ARGS='file.pdf ...'"
	@echo "make install    install the optimized build in PREFIX/bin ($(PREFIX))"
	@echo "make uninstall  remove it again"
	@echo "make clean      remove zig-out, .zig-cache and dist"

build:
	$(ZIG) build

optimized:
	$(ZIG) build -Doptimize=ReleaseSafe

test:
	$(ZIG) build test --summary all

smoke: optimized
	bash scripts/smoke.sh

lint:
	$(ZIG) fmt --check src build.zig
	shellcheck scripts/*.sh
	$(PYTHON) -m py_compile scripts/*.py
	bash scripts/pdfjs.sh
	@if command -v node > /dev/null; then node --test scripts/formevents_test.mjs scripts/xfaview_test.mjs; else echo "node is not installed: editor scripts not tested"; fi
	@if command -v actionlint > /dev/null; then actionlint; else echo "actionlint is not installed: workflows not checked"; fi

check: test smoke lint

fmt:
	$(ZIG) fmt src build.zig

compat: optimized
	bash scripts/compat.sh
	$(PYTHON) scripts/render-compare.py --thresholds tests/fixtures/render/thresholds.txt tests/fixtures/render

release:
	$(ZIG) build release

package: release
	bash scripts/package.sh

fuzz:
	$(ZIG) build -Doptimize=ReleaseSafe -p zig-out/fuzz
	$(PYTHON) scripts/fuzz.py --bin zig-out/fuzz/bin/pdftools --kind $(KIND) --cases $(CASES)

serve: build
	$(BIN) serve $(ARGS)

install: optimized
	install -d $(DESTDIR)$(PREFIX)/bin
	install -m 755 $(BIN) $(DESTDIR)$(PREFIX)/bin/pdftools

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/pdftools

clean:
	rm -rf zig-out .zig-cache dist
