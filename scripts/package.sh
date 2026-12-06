#!/usr/bin/env bash
# Packages the binaries of `zig build release` into dist/: a .tar.gz (Linux,
# macOS) or .zip (Windows) per platform, .deb and .rpm packages for Linux,
# and SHA256SUMS. Needs nfpm, zip and tar.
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
targets=(linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64 windows-x86_64 windows-aarch64)

for t in "${targets[@]}"; do
	exe=pdftools
	[[ $t == windows-* ]] && exe=pdftools.exe
	[ -f "$release/$t/$exe" ] || { echo "missing $release/$t/$exe: run zig build release" >&2; exit 1; }
done

rm -rf "$dist"
mkdir -p "$stage"

# The binary embeds PDF.js and its standard fonts; their licenses ship with it.
pdfjs=src/server/assets/pdfjs
{
	echo "pdftools includes the following third-party code."
	for f in "$pdfjs/LICENSE" "$pdfjs/standard_fonts/LICENSE_FOXIT" "$pdfjs/standard_fonts/LICENSE_LIBERATION"; do
		case $f in
			*/pdfjs/LICENSE) title="PDF.js (Mozilla Foundation), Apache License 2.0" ;;
			*FOXIT) title="Foxit fonts from PDFium, BSD-style license" ;;
			*) title="Liberation fonts, SIL Open Font License 1.1" ;;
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
	if [[ $t == windows-* ]]; then
		cp "$release/$t/pdftools.exe" "$dir/"
		(cd "$stage" && zip -qrX "../$name.zip" "$name")
	else
		install -m 755 "$release/$t/pdftools" "$dir/pdftools"
		tar -C "$stage" "${tar_owner[@]}" -czf "$dist/$name.tar.gz" "$name"
	fi
done

for t in linux-x86_64 linux-aarch64; do
	case $t in
		linux-x86_64) arch=amd64 ;;
		linux-aarch64) arch=arm64 ;;
	esac
	# nfpm expands variables in only some fields, so fill them all in here.
	sed -e "s|\${VERSION}|$version|g" -e "s|\${ARCH}|$arch|g" \
		-e "s|\${BINARY}|$release/$t/pdftools|g" -e "s|\${STAGE}|$stage|g" \
		-e "s|\${RPM_SIGNING_KEY}|${RPM_SIGNING_KEY:-}|g" packaging/nfpm.yaml > "$stage/nfpm-$arch.yaml"
	for packager in deb rpm; do
		nfpm package --config "$stage/nfpm-$arch.yaml" --packager "$packager" --target "$dist/" > /dev/null
	done
done

rm -rf "$stage"
(cd "$dist" && sha256sum -- *.tar.gz *.zip *.deb *.rpm > SHA256SUMS)
ls -1 "$dist"
