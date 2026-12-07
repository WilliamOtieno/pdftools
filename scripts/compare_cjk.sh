#!/usr/bin/env bash
# Compares `pdftools text` on the CJK fixtures (tests/fixtures/cjk) with the
# expected text and with poppler's pdftotext. Blank lines are ignored, and
# a difference that disappears under Unicode NFKC normalisation (a
# half-width or vertical presentation form against its base character) is
# reported as such. Needs pdftotext and python3.
#
#   scripts/compare_cjk.sh [path/to/pdftools]
set -euo pipefail

bin=${1:-zig-out/bin/pdftools}
fx=tests/fixtures/cjk
out=zig-out/compare-cjk
mkdir -p "$out"
status=0
for pdf in "$fx"/*.pdf; do
	name=$(basename "$pdf" .pdf)
	"$bin" text "$pdf" > "$out/$name.ours.txt"
	pdftotext -q "$pdf" "$out/$name.poppler.txt"
	if cmp -s "$out/$name.ours.txt" "$fx/$name.txt"; then
		echo "ok   $name: matches the expected text"
	else
		echo "FAIL $name: differs from the expected text"
		status=1
	fi
	python3 - "$out/$name.ours.txt" "$out/$name.poppler.txt" "$name" << 'PY'
import sys, unicodedata

def lines(path):
    pages = open(path, encoding="utf-8").read().split("\f")
    return [[l for l in p.split("\n") if l.strip()] for p in pages if p.strip()]

ours, pop, name = lines(sys.argv[1]), lines(sys.argv[2]), sys.argv[3]
same = nfkc = 0
diffs = []
for pi, (po, pp) in enumerate(zip(ours, pop)):
    for li in range(max(len(po), len(pp))):
        a = po[li] if li < len(po) else ""
        b = pp[li] if li < len(pp) else ""
        if a == b:
            same += 1
        elif unicodedata.normalize("NFKC", a) == unicodedata.normalize("NFKC", b):
            nfkc += 1
            diffs.append("     page %d line %d (NFKC-equal): ours %r, pdftotext %r" % (pi + 1, li + 1, a, b))
        else:
            diffs.append("     page %d line %d: ours %r, pdftotext %r" % (pi + 1, li + 1, a, b))
if len(ours) != len(pop):
    diffs.append("     %d pages, pdftotext %d" % (len(ours), len(pop)))
total = sum(max(len(a), len(b)) for a, b in zip(ours, pop))
print("     pdftotext: %d of %d lines identical, %d more equal under NFKC" % (same, total, nfkc))
for d in diffs:
    print(d)
PY
done
exit "$status"
