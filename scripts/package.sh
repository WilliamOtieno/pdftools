#!/usr/bin/env bash
# Packages the binaries of `zig build release` into dist/: a .tar.gz (Linux,
# macOS, FreeBSD) or .zip (Windows) per platform, .deb and .rpm packages for
# Linux, .deb packages for Termux on Android, and SHA256SUMS. Needs nfpm, zip
# and tar.
#
#   scripts/package.sh
#
# The version comes from build.zig.zon. RPM_SIGNING_KEY, the path of an
# armored private key, signs the .rpm packages (NFPM_RPM_PASSPHRASE if the
# key has one).
set -euo pipefail

version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",.*/\1/p' build.zig.zon)
[ -n "$version" ] || { echo "no version in build.zig.zon" >&2; exit 1; }
release=zig-out/release
dist=dist
stage=$dist/stage
targets=(linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64 windows-x86_64 windows-aarch64 freebsd-x86_64 freebsd-aarch64)

for t in "${targets[@]}"; do
	exe=pdftools
	[[ $t == windows-* ]] && exe=pdftools.exe
	[ -f "$release/$t/$exe" ] || { echo "missing $release/$t/$exe: run zig build release" >&2; exit 1; }
done

rm -rf "$dist"
mkdir -p "$stage"

# The binary embeds PDF.js, its standard fonts, tables derived from Adobe's
# CJK CMaps and barcode tables after pdf417gen and libzint; their licenses
# ship with it.
pdfjs=src/server/assets/pdfjs
{
	echo "pdftools includes the following third-party code."
	for f in "$pdfjs/LICENSE" "$pdfjs/standard_fonts/LICENSE_FOXIT" "$pdfjs/standard_fonts/LICENSE_LIBERATION" src/pdf/cjk/LICENSE src/pdf/barcode/LICENSE; do
		case $f in
			*/pdfjs/LICENSE) title="PDF.js (Mozilla Foundation), Apache License 2.0" ;;
			*FOXIT) title="Foxit fonts from PDFium, BSD-style license" ;;
			*/cjk/LICENSE) title="CJK tables from Adobe's cmap-resources and mapping-resources-pdf, BSD 3-Clause License" ;;
			*/barcode/LICENSE) title="Barcode tables after pdf417gen (MIT License) and libzint (BSD 3-Clause License)" ;;
			*LIBERATION) title="Liberation fonts 1.07, GNU General Public License v2 with font exceptions" ;;
			*) title=$f ;;
		esac
		printf '\n\n==== %s ====\n\n' "$title"
		cat "$f"
	done
} > "$stage/THIRD_PARTY_LICENSES"
cat LICENSE "$stage/THIRD_PARTY_LICENSES" > "$stage/copyright"

# Archives hold one directory, pdftools-<version>-<platform>/, owned by root.
if grep -q 'GNU tar' <<< "$(tar --version 2> /dev/null)"; then
	tar_owner=(--owner=0 --group=0 --numeric-owner)
else
	tar_owner=(--uid 0 --gid 0)
fi
for t in "${targets[@]}"; do
	name=pdftools-$version-$t
	dir=$stage/$name
	mkdir -p "$dir"
	cp LICENSE README.md "$stage/THIRD_PARTY_LICENSES" "$dir/"
	# install, not cp: binaries from a workflow artifact have lost their mode.
	if [[ $t == windows-* ]]; then
		install -m 755 "$release/$t/pdftools.exe" "$dir/pdftools.exe"
		(cd "$stage" && zip -qrX "../$name.zip" "$name")
	else
		install -m 755 "$release/$t/pdftools" "$dir/pdftools"
		tar -C "$stage" "${tar_owner[@]}" -czf "$dist/$name.tar.gz" "$name"
	fi
done

nfpm_config() { # arch deb-arch prefix binary: prints the path of an nfpm config
	# nfpm expands variables in only some fields, so fill them all in here.
	sed -e "s|\${VERSION}|$version|g" -e "s|\${ARCH}|$1|g" -e "s|\${DEB_ARCH}|$2|g" \
		-e "s|\${PREFIX}|$3|g" -e "s|\${BINARY}|$4|g" -e "s|\${STAGE}|$stage|g" \
		-e "s|\${RPM_SIGNING_KEY}|${RPM_SIGNING_KEY:-}|g" packaging/nfpm.yaml > "$stage/nfpm-$2.yaml"
	echo "$stage/nfpm-$2.yaml"
}
for t in linux-x86_64 linux-aarch64; do
	case $t in
		linux-x86_64) arch=amd64 ;;
		linux-aarch64) arch=arm64 ;;
	esac
	config=$(nfpm_config "$arch" "$arch" /usr "$release/$t/pdftools")
	for packager in deb rpm; do
		nfpm package --config "$config" --packager "$packager" --target "$dist/" > /dev/null
	done
	# Termux runs the same static binary under its own prefix. Its package
	# architectures are aarch64 and x86_64.
	config=$(nfpm_config "$arch" "${t#linux-}" /data/data/com.termux/files/usr "$release/$t/pdftools")
	nfpm package --config "$config" --packager deb --target "$dist/pdftools-$version-termux-${t#linux-}.deb" > /dev/null
done

rm -rf "$stage"
(cd "$dist" && sha256sum -- *.tar.gz *.zip *.deb *.rpm > SHA256SUMS)
ls -1 "$dist"
