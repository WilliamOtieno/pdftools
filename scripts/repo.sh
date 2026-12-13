#!/usr/bin/env bash
# Builds signed package repositories as a static site (GitHub Pages): apt
# for Debian and Ubuntu, dnf for Fedora and RHEL, apt for Termux on Android
# and pkg for FreeBSD. The .rpm files must already be signed
# (scripts/package.sh with RPM_SIGNING_KEY). Needs dpkg-scanpackages,
# createrepo_c, FreeBSD's pkg, python3, openssl and gpg with the signing key.
#
#   scripts/repo.sh site-dir site-url [package-dir...]
#
# A package-dir holds what scripts/package.sh makes: .deb, .rpm and FreeBSD
# .tar.gz files. It defaults to dist; give several to keep older versions.
# The FreeBSD repositories hold the newest version only.
# SIGNING_KEY is the id or fingerprint of the gpg signing key. Its RSA key
# also signs the FreeBSD repositories.
#
# The apt Release files are valid for 30 days (Valid-Until), so a mirror or
# attacker can't keep serving old ones for longer. The release workflow signs
# them again every week.
set -euo pipefail

site=$1
url=${2%/}
shift 2
[ $# -gt 0 ] || set -- dist
key=${SIGNING_KEY:?set SIGNING_KEY to the signing key id}
gpg_sign() { gpg --batch --yes --digest-algo SHA512 --local-user "$key" "$@"; }
freebsd_majors=(14 15)
apt_valid_days=30
now=$(date -u +%s)
rfc_date() { LC_ALL=C date -u -d "@$1" '+%a, %d %b %Y %H:%M:%S +0000'; } # epoch

rm -rf "$site"
mkdir -p "$site/deb/pool/main" "$site/termux/pool/main" "$site/rpm" "$site/freebsd"
debs=0 termux=0 rpms=0 freebsd=()
for d in "$@"; do
	for f in "$d"/*.deb; do
		[ -e "$f" ] || continue
		case ${f##*/} in
			*-termux-*) cp "$f" "$site/termux/pool/main/" && termux=$((termux + 1)) ;;
			*) cp "$f" "$site/deb/pool/main/" && debs=$((debs + 1)) ;;
		esac
	done
	for f in "$d"/*.rpm; do [ -e "$f" ] && cp "$f" "$site/rpm/" && rpms=$((rpms + 1)); done
	for f in "$d"/pdftools-*-freebsd-*.tar.gz; do [ -e "$f" ] && freebsd+=("$f"); done
done
[ "$debs" -gt 0 ] && [ "$termux" -gt 0 ] && [ "$rpms" -gt 0 ] && [ "${#freebsd[@]}" -gt 0 ] ||
	{ echo "need .deb, Termux .deb, .rpm and FreeBSD .tar.gz files in $*" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Public key, armored for dnf and binary for apt's signed-by.
gpg --batch --armor --export "$key" > "$site/pdftools.asc"
gpg --batch --export "$key" > "$site/pdftools.gpg"
[ -s "$site/pdftools.gpg" ] || { echo "no public key to export" >&2; exit 1; }
fingerprint=$(gpg --batch --with-colons --fingerprint "$key" | awk -F: '$1 == "fpr" { print $10; exit }')

# apt: one suite, "stable", with a main component per architecture.
apt_repo() { # dir description arch...
	local dir=$1 description=$2 arch p f
	shift 2
	local dists=$dir/dists/stable
	# dpkg-scanpackages --arch knows only Debian's architectures, so the
	# index is split by the Architecture field instead.
	(cd "$dir" && dpkg-scanpackages --multiversion pool 2> /dev/null) > "$work/Packages"
	for arch in "$@"; do
		mkdir -p "$dists/main/binary-$arch"
		awk -v RS= -v ORS='\n\n' -v arch="$arch" 'index("\n" $0 "\n", "\nArchitecture: " arch "\n")' \
			"$work/Packages" > "$dists/main/binary-$arch/Packages"
		[ -s "$dists/main/binary-$arch/Packages" ] || { echo "no $arch packages in $dir" >&2; exit 1; }
		gzip -9nk "$dists/main/binary-$arch/Packages"
	done
	{
		echo "Origin: pdftools"
		echo "Label: pdftools"
		echo "Suite: stable"
		echo "Codename: stable"
		echo "Date: $(rfc_date "$now")"
		echo "Valid-Until: $(rfc_date $((now + apt_valid_days * 86400)))"
		echo "Architectures: $*"
		echo "Components: main"
		echo "Description: $description"
		echo "SHA256:"
		for arch in "$@"; do
			for f in Packages Packages.gz; do
				p=main/binary-$arch/$f
				printf ' %s %d %s\n' "$(sha256sum < "$dists/$p" | cut -d' ' -f1)" "$(wc -c < "$dists/$p")" "$p"
			done
		done
	} > "$dists/Release"
	gpg_sign --clearsign -o "$dists/InRelease" "$dists/Release"
	gpg_sign --armor --detach-sign -o "$dists/Release.gpg" "$dists/Release"
}
apt_repo "$site/deb" "pdftools packages" amd64 arm64
# Termux names its architectures aarch64 and x86_64.
apt_repo "$site/termux" "pdftools packages for Termux" aarch64 x86_64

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

# FreeBSD: a pkg repository per release and architecture, freebsd/<major>/<arch>,
# with the same binary in each, signed with the RSA key of the gpg key.
gpg --batch --export-secret-keys "$key" | python3 scripts/pgp-rsa-key.py > "$work/key.pem"
openssl pkey -in "$work/key.pem" -pubout -out "$site/pdftools.pub"
version=$(printf '%s\n' "${freebsd[@]##*/}" | sed -n 's/^pdftools-\(.*\)-freebsd-[^-]*\.tar\.gz$/\1/p' | sort -uV | tail -1)
summary=$(awk '/^description: \|-$/ { getline; sub(/^  /, ""); print; exit }' packaging/nfpm.yaml)
description=$(awk '/^description: \|-$/ { getline; on = 1; next } on && /^  / { sub(/^  /, ""); print; next } on { exit }' packaging/nfpm.yaml)
maintainer=$(sed -n 's/^maintainer: .*<\(.*\)>$/\1/p' packaging/nfpm.yaml)
for platform in freebsd-x86_64 freebsd-aarch64; do
	case $platform in
		freebsd-x86_64) arch=amd64 ;;
		freebsd-aarch64) arch=aarch64 ;;
	esac
	archive=
	for f in "${freebsd[@]}"; do [ "${f##*/}" = "pdftools-$version-$platform.tar.gz" ] && archive=$f; done
	[ -n "$archive" ] || { echo "no $platform archive of $version" >&2; exit 1; }
	tar -xzf "$archive" -C "$work"
	src=$work/pdftools-$version-$platform
	root=$work/root-$arch
	install -D -m 755 "$src/pdftools" "$root/usr/local/bin/pdftools"
	for f in LICENSE README.md THIRD_PARTY_LICENSES; do
		install -D -m 644 "$src/$f" "$root/usr/local/share/doc/pdftools/$f"
	done
	for major in "${freebsd_majors[@]}"; do
		abi=FreeBSD:$major:$arch
		cat > "$work/manifest" <<-EOF
			name: pdftools
			origin: print/pdftools
			version: "$version"
			comment: "$summary"
			maintainer: "$maintainer"
			www: "https://github.com/WilliamOtieno/pdftools"
			abi: "$abi"
			prefix: "/usr/local"
			licenselogic: "single"
			licenses: ["MIT"]
			categories: ["print"]
			desc: <<EOD
			$description
			EOD
			files: {
			  "/usr/local/bin/pdftools": { uname: "root", gname: "wheel", perm: "0755" },
			  "/usr/local/share/doc/pdftools/LICENSE": { uname: "root", gname: "wheel", perm: "0644" },
			  "/usr/local/share/doc/pdftools/README.md": { uname: "root", gname: "wheel", perm: "0644" },
			  "/usr/local/share/doc/pdftools/THIRD_PARTY_LICENSES": { uname: "root", gname: "wheel", perm: "0644" }
			}
		EOF
		SOURCE_DATE_EPOCH=$(stat -c %Y "$src/pdftools") pkg create -q -M "$work/manifest" -r "$root" -o "$site/freebsd/$major/$arch/All"
		pkg repo -q -t rsa -k "$work/key.pem" "$site/freebsd/$major/$arch"
	done
done
cat > "$site/pdftools.conf" <<EOF
pdftools: {
  url: "$url/freebsd/\${VERSION_MAJOR}/\${ARCH}",
  signature_type: "pubkey",
  pubkey: "/usr/local/etc/pkg/keys/pdftools.pub",
  enabled: yes
}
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
<h2>FreeBSD ${freebsd_majors[*]:0:${#freebsd_majors[@]}-1} and ${freebsd_majors[${#freebsd_majors[@]}-1]} (amd64, aarch64)</h2>
<p>As root:</p>
<pre>mkdir -p /usr/local/etc/pkg/keys /usr/local/etc/pkg/repos
fetch -o /usr/local/etc/pkg/keys/pdftools.pub $url/pdftools.pub
fetch -o /usr/local/etc/pkg/repos/pdftools.conf $url/pdftools.conf
pkg install pdftools</pre>
<h2>Termux on Android 11 or later (aarch64, x86_64)</h2>
<pre>mkdir -p \$PREFIX/etc/apt/keyrings \$PREFIX/etc/apt/sources.list.d
curl -fsSL -o \$PREFIX/etc/apt/keyrings/pdftools.gpg $url/pdftools.gpg
echo "deb [signed-by=\$PREFIX/etc/apt/keyrings/pdftools.gpg] $url/termux stable main" &gt; \$PREFIX/etc/apt/sources.list.d/pdftools.list
pkg install pdftools</pre>
<h2>Signing key</h2>
<p><a href="pdftools.asc">pdftools.asc</a>, fingerprint <code>$fingerprint</code>.
The FreeBSD repositories are signed with the same RSA key: <a href="pdftools.pub">pdftools.pub</a>.</p>
</html>
EOF

echo "$site: $debs .deb, $termux Termux .deb, $rpms .rpm, FreeBSD $version for ${freebsd_majors[*]}"
