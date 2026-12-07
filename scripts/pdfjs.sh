#!/usr/bin/env bash
# The PDF.js files in src/server/assets/pdfjs are copied unchanged from the
# pdfjs-dist package on npm. This compares them with the package, or copies
# the package's files over them.
#
#   scripts/pdfjs.sh           compare the vendored files with pdfjs-dist
#   scripts/pdfjs.sh update    replace them with pdfjs-dist's files
#
# The package must match the pinned SHA-512, the dist.integrity of
# https://registry.npmjs.org/pdfjs-dist/<version>. To move to another
# version, change version and integrity, then run with update. Needs curl,
# tar, openssl and git.
set -euo pipefail

version=6.5.438
integrity=sha512-vg8Pw1x+AFKy4AMDvhuWl5cOYV8d698UoEANoFFhc79hqXDnZQqnOXoxw3HG907WHOg1JYOvLhP756boddFxpA==
dest=src/server/assets/pdfjs

mode=${1:-check}
case $mode in
	check | update) ;;
	*) echo "usage: scripts/pdfjs.sh [update]" >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tgz=$work/pdfjs-dist-$version.tgz
curl -fsSL -o "$tgz" "https://registry.npmjs.org/pdfjs-dist/-/pdfjs-dist-$version.tgz"
got=sha512-$(openssl dgst -sha512 -binary "$tgz" | openssl base64 -A)
[ "$got" = "$integrity" ] || { echo "pdfjs-dist-$version.tgz has $got, not $integrity" >&2; exit 1; }
tar -xzf "$tgz" -C "$work"

# Where a vendored file is in the package.
upstream() {
	case $1 in
		pdf.min.mjs | pdf.worker.min.mjs) echo "$work/package/build/$1" ;;
		*) echo "$work/package/$1" ;;
	esac
}

status=0 n=0
while IFS= read -r f; do
	f=${f#"$dest/"}
	src=$(upstream "$f")
	n=$((n + 1))
	if [ ! -f "$src" ]; then
		echo "$dest/$f is not in pdfjs-dist $version" >&2
		status=1
	elif [ "$mode" = update ]; then
		cp "$src" "$dest/$f"
	elif ! cmp -s "$src" "$dest/$f"; then
		echo "$dest/$f differs from pdfjs-dist $version" >&2
		status=1
	fi
done < <(git ls-files -- "$dest")
[ "$n" -gt 0 ] || { echo "no files in $dest" >&2; exit 1; }
if [ "$status" = 0 ]; then
	case $mode in
		check) echo "$dest: $n files, the same as pdfjs-dist $version" ;;
		update) echo "$dest: $n files copied from pdfjs-dist $version" ;;
	esac
fi
exit "$status"
