#!/usr/bin/env bash
# Checks that `pdftools serve --open` runs the browser opener, in a Termux
# test environment: it replaces termux-open-url with a stub that writes the
# URL to a file, and puts a stub xdg-open first on PATH.
#
#   scripts/open-test.sh PDFTOOLS PORT
set -euo pipefail

bin=$1
port=$2
prefix=${PREFIX:-/data/data/com.termux/files/usr}
stub=$(mktemp -d)
trap 'rm -rf "$stub"' EXIT
opened=$stub/opened

# Started by the kernel, pdftools looks up xdg-open, then termux-open-url, on
# PATH; started through the system linker, it runs termux-open-url directly.
for opener in "$stub/xdg-open" "$prefix/bin/termux-open-url"; do
  # shellcheck disable=SC2016 # $1 belongs to the stub
  printf '#!%s/bin/sh\necho "$1" > %s\n' "$prefix" "$opened" > "$opener"
  chmod +x "$opener"
done

PATH="$stub:$PATH" "$bin" serve --port "$port" --open > /dev/null &
pid=$!
for _ in $(seq 100); do [ -s "$opened" ] && break; sleep 0.1; done
if ! kill "$pid" 2> /dev/null; then
  status=0
  wait "$pid" || status=$?
  echo "FAIL serve --open: pdftools exited with status $status"
  exit 1
fi
wait "$pid" 2> /dev/null || true
grep -q ":$port" "$opened" || { echo "FAIL serve --open: no opener ran"; exit 1; }
echo "ok   serve --open"
