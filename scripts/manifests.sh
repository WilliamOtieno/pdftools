#!/usr/bin/env bash
# Writes the Homebrew formula, Scoop manifest, winget manifests and AUR
# PKGBUILD for the archives in dist/ (run scripts/package.sh first).
#
#   scripts/manifests.sh [base-url [out-dir]]
#
# base-url is where the archives are downloaded from, by default the GitHub
# release of the version in build.zig.zon; out-dir defaults to
# dist/manifests.
set -euo pipefail

repo=WilliamOtieno/pdftools
homepage=https://github.com/$repo
maintainer='williamotieno <jimmywilliamotieno@gmail.com>'
summary='PDF toolkit that replaces pdftk, pdfjam and ImageMagick convert'
version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",.*/\1/p' build.zig.zon)
release_url=$homepage/releases/download/v$version
base=${1:-$release_url}
dist=dist
out=${2:-$dist/manifests}

[ -f "$dist/SHA256SUMS" ] || { echo "no $dist/SHA256SUMS: run scripts/package.sh first" >&2; exit 1; }
sha() {
	local h
	h=$(awk -v f="$1" '$2 == f { print $1 }' "$dist/SHA256SUMS")
	[ -n "$h" ] || { echo "$1 is not in SHA256SUMS" >&2; exit 1; }
	echo "$h"
}
archive() { # platform -> file name
	case $1 in
		windows-*) echo "pdftools-$version-$1.zip" ;;
		*) echo "pdftools-$version-$1.tar.gz" ;;
	esac
}

rm -rf "$out"
mkdir -p "$out/homebrew" "$out/scoop" "$out/winget" "$out/aur"

# Homebrew
brew_block() { # platform
	local f
	f=$(archive "$1")
	printf '      url "%s/%s"\n      sha256 "%s"\n' "$base" "$f" "$(sha "$f")"
}
# Homebrew reads the version from GitHub release URLs; elsewhere it is stated.
brew_version=
[ "$base" = "$release_url" ] || brew_version="  version \"$version\"
"
cat > "$out/homebrew/pdftools.rb" <<EOF
class Pdftools < Formula
  desc "$summary"
  homepage "$homepage"
${brew_version}  license "MIT"

  on_macos do
    on_arm do
$(brew_block macos-aarch64)
    end
    on_intel do
$(brew_block macos-x86_64)
    end
  end

  on_linux do
    on_arm do
$(brew_block linux-aarch64)
    end
    on_intel do
$(brew_block linux-x86_64)
    end
  end

  def install
    bin.install "pdftools"
  end

  test do
    assert_match "pdftools #{version}", shell_output("#{bin}/pdftools version")
    png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    (testpath/"dot.png").binwrite(png.unpack1("m"))
    system bin/"pdftools", "convert", "dot.png", "-o", "dot.pdf"
    assert_match "Pages: 1", shell_output("#{bin}/pdftools info dot.pdf")
  end
end
EOF

# Scoop
scoop_arch() { # platform
	local f
	f=$(archive "$1")
	printf '"url": "%s/%s",\n            "hash": "%s",\n            "extract_dir": "pdftools-%s-%s"' \
		"$base" "$f" "$(sha "$f")" "$version" "$1"
}
cat > "$out/scoop/pdftools.json" <<EOF
{
    "version": "$version",
    "description": "$summary",
    "homepage": "$homepage",
    "license": "MIT",
    "architecture": {
        "64bit": {
            $(scoop_arch windows-x86_64)
        },
        "arm64": {
            $(scoop_arch windows-aarch64)
        }
    },
    "bin": "pdftools.exe",
    "checkver": "github",
    "autoupdate": {
        "architecture": {
            "64bit": {
                "url": "$homepage/releases/download/v\$version/pdftools-\$version-windows-x86_64.zip",
                "extract_dir": "pdftools-\$version-windows-x86_64"
            },
            "arm64": {
                "url": "$homepage/releases/download/v\$version/pdftools-\$version-windows-aarch64.zip",
                "extract_dir": "pdftools-\$version-windows-aarch64"
            }
        },
        "hash": {
            "url": "\$baseurl/SHA256SUMS"
        }
    }
}
EOF

# winget: version, installer and default locale manifests
id=WilliamOtieno.pdftools
wv=1.10.0
winget_installer() { # platform winget-arch
	local f
	f=$(archive "$1")
	cat <<EOF
  - Architecture: $2
    InstallerUrl: $base/$f
    InstallerSha256: $(sha "$f" | tr '[:lower:]' '[:upper:]')
    NestedInstallerFiles:
      - RelativeFilePath: pdftools-$version-$1\\pdftools.exe
        PortableCommandAlias: pdftools
EOF
}
cat > "$out/winget/$id.yaml" <<EOF
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.version.$wv.schema.json
PackageIdentifier: $id
PackageVersion: $version
DefaultLocale: en-US
ManifestType: version
ManifestVersion: $wv
EOF
cat > "$out/winget/$id.installer.yaml" <<EOF
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.installer.$wv.schema.json
PackageIdentifier: $id
PackageVersion: $version
InstallerType: zip
NestedInstallerType: portable
Installers:
$(winget_installer windows-x86_64 x64)
$(winget_installer windows-aarch64 arm64)
ManifestType: installer
ManifestVersion: $wv
EOF
cat > "$out/winget/$id.locale.en-US.yaml" <<EOF
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.defaultLocale.$wv.schema.json
PackageIdentifier: $id
PackageVersion: $version
PackageLocale: en-US
Publisher: williamotieno
PublisherUrl: https://github.com/WilliamOtieno
PackageName: pdftools
PackageUrl: $homepage
License: MIT
LicenseUrl: $homepage/blob/master/LICENSE
ShortDescription: $summary
Description: Merges, splits, rotates and stamps pages, fills and flattens forms (FDF, XFDF, JSON), extracts text, encrypts and decrypts, turns PNG and JPEG images into PDFs, and serves a browser-based PDF editor. pdftk, pdfjam and convert command lines work unchanged with pdftools as the program.
Moniker: pdftools
Tags:
  - pdf
  - pdftk
  - pdfjam
  - pdf-forms
  - pdf-editor
ManifestType: defaultLocale
ManifestVersion: $wv
EOF

# AUR (pdftools-bin) and its .SRCINFO
x86=$(archive linux-x86_64)
arm=$(archive linux-aarch64)
cat > "$out/aur/PKGBUILD" <<EOF
# Maintainer: $maintainer
pkgname=pdftools-bin
pkgver=$version
pkgrel=1
pkgdesc="$summary"
arch=('x86_64' 'aarch64')
url="$homepage"
license=('MIT')
provides=('pdftools')
conflicts=('pdftools')
options=('!debug' '!strip')
source_x86_64=("$base/$x86")
source_aarch64=("$base/$arm")
sha256sums_x86_64=('$(sha "$x86")')
sha256sums_aarch64=('$(sha "$arm")')

package() {
  cd "pdftools-\$pkgver-linux-\$CARCH"
  install -Dm755 pdftools "\$pkgdir/usr/bin/pdftools"
  install -Dm644 LICENSE "\$pkgdir/usr/share/licenses/\$pkgname/LICENSE"
  install -Dm644 THIRD_PARTY_LICENSES "\$pkgdir/usr/share/licenses/\$pkgname/THIRD_PARTY_LICENSES"
  install -Dm644 README.md "\$pkgdir/usr/share/doc/\$pkgname/README.md"
}
EOF
cat > "$out/aur/.SRCINFO" <<EOF
pkgbase = pdftools-bin
	pkgdesc = $summary
	pkgver = $version
	pkgrel = 1
	url = $homepage
	arch = x86_64
	arch = aarch64
	license = MIT
	provides = pdftools
	conflicts = pdftools
	options = !debug
	options = !strip
	source_x86_64 = $base/$x86
	sha256sums_x86_64 = $(sha "$x86")
	source_aarch64 = $base/$arm
	sha256sums_aarch64 = $(sha "$arm")

pkgname = pdftools-bin
EOF

find "$out" -type f | sort
