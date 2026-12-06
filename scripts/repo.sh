#!/usr/bin/env bash
# Builds signed apt and dnf repositories as a static site (GitHub Pages)
# from .deb and .rpm packages. The .rpm files must already be signed
# (scripts/package.sh with RPM_SIGNING_KEY). Needs dpkg-scanpackages,
# createrepo_c and gpg with the signing key.
#
#   scripts/repo.sh site-dir site-url [package-dir...]
#
# package-dir defaults to dist; give several to keep older versions.
# SIGNING_KEY is the id or fingerprint of the gpg signing key.
set -euo pipefail

site=$1
url=${2%/}
shift 2
[ $# -gt 0 ] || set -- dist
key=${SIGNING_KEY:?set SIGNING_KEY to the signing key id}
gpg_sign() { gpg --batch --yes --digest-algo SHA512 --local-user "$key" "$@"; }

rm -rf "$site"
mkdir -p "$site/deb/pool/main" "$site/rpm"
debs=0 rpms=0
for d in "$@"; do
	for f in "$d"/*.deb; do [ -e "$f" ] && cp "$f" "$site/deb/pool/main/" && debs=$((debs + 1)); done
	for f in "$d"/*.rpm; do [ -e "$f" ] && cp "$f" "$site/rpm/" && rpms=$((rpms + 1)); done
done
[ "$debs" -gt 0 ] && [ "$rpms" -gt 0 ] || { echo "no .deb or no .rpm packages in $*" >&2; exit 1; }

# Public key, armored for dnf and binary for apt's signed-by.
gpg --batch --armor --export "$key" > "$site/pdftools.asc"
gpg --batch --export "$key" > "$site/pdftools.gpg"
[ -s "$site/pdftools.gpg" ] || { echo "no public key to export" >&2; exit 1; }

# apt: one suite, "stable", with a main component per architecture.
dists=$site/deb/dists/stable
archs=(amd64 arm64)
for arch in "${archs[@]}"; do
	mkdir -p "$dists/main/binary-$arch"
	(cd "$site/deb" && dpkg-scanpackages --arch "$arch" --multiversion pool 2> /dev/null) > "$dists/main/binary-$arch/Packages"
	gzip -9nk "$dists/main/binary-$arch/Packages"
done
{
	echo "Origin: pdftools"
	echo "Label: pdftools"
	echo "Suite: stable"
	echo "Codename: stable"
	echo "Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
	echo "Architectures: ${archs[*]}"
	echo "Components: main"
	echo "Description: pdftools packages"
	echo "SHA256:"
	for arch in "${archs[@]}"; do
		for f in Packages Packages.gz; do
			p=main/binary-$arch/$f
			printf ' %s %d %s\n' "$(sha256sum < "$dists/$p" | cut -d' ' -f1)" "$(wc -c < "$dists/$p")" "$p"
		done
	done
} > "$dists/Release"
gpg_sign --clearsign -o "$dists/InRelease" "$dists/Release"
gpg_sign --armor --detach-sign -o "$dists/Release.gpg" "$dists/Release"

# dnf: repodata with a signed repomd.xml; gz for older dnf versions.
createrepo_c --quiet --general-compress-type gz "$site/rpm"
gpg_sign --armor --detach-sign -o "$site/rpm/repodata/repomd.xml.asc" "$site/rpm/repodata/repomd.xml"
cat > "$site/pdftools.repo" <<EOF
[pdftools]
name=pdftools
baseurl=$url/rpm
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=$url/pdftools.asc
EOF

cat > "$site/index.html" <<EOF
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>pdftools packages</title>
<style>
  body { font: 16px/1.5 system-ui, sans-serif; max-width: 46rem; margin: 2rem auto; padding: 0 1rem; color: #1f2328; }
  pre { background: #f6f8fa; padding: .75rem 1rem; border-radius: 6px; overflow-x: auto; }
  @media (prefers-color-scheme: dark) { body { background: #0d1117; color: #e6edf3; } pre { background: #161b22; } a { color: #4493f8; } }
</style>
<h1>pdftools packages</h1>
<p>Signed package repositories for <a href="https://github.com/WilliamOtieno/pdftools">pdftools</a>.</p>
<h2>Debian and Ubuntu (amd64, arm64)</h2>
<pre>curl -fsSL $url/pdftools.gpg | sudo tee /usr/share/keyrings/pdftools.gpg &gt; /dev/null
echo "deb [signed-by=/usr/share/keyrings/pdftools.gpg] $url/deb stable main" | sudo tee /etc/apt/sources.list.d/pdftools.list
sudo apt update &amp;&amp; sudo apt install pdftools</pre>
<h2>Fedora, RHEL and derivatives (x86_64, aarch64)</h2>
<pre>sudo curl -fsSL -o /etc/yum.repos.d/pdftools.repo $url/pdftools.repo
sudo dnf install pdftools</pre>
<h2>Signing key</h2>
<p><a href="pdftools.asc">pdftools.asc</a>, fingerprint <code>$(gpg --batch --with-colons --fingerprint "$key" | awk -F: '$1 == "fpr" { print $10; exit }')</code></p>
</html>
EOF

echo "$site: $debs .deb, $rpms .rpm"
