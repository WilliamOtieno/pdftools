#!/usr/bin/env bash
# Downloads a Zig release from ziglang.org and unpacks it once the tarball
# has the given SHA-256 and a valid minisign signature, for its file name,
# by the signer below. Nothing is unpacked or run before both checks pass.
# Needs curl, sha256sum, OpenSSL 3 (Ed25519 and BLAKE2b-512), base64, od and
# tar with xz.
#
#   scripts/get-zig.sh tarball sha256 dir
#
# tarball is a file name in https://ziglang.org/download/index.json, such as
# zig-x86_64-linux-0.17.1.tar.xz, and sha256 its shasum there. dir must not
# exist; the compiler is unpacked into it, as dir/zig.
set -euo pipefail

[ $# -eq 3 ] || { echo "usage: $0 tarball sha256 dir" >&2; exit 2; }
tarball=$1 sha256=$2 dir=$3
# Zig's release signer, as https://ziglang.org/download/ publishes it.
signer=RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U

fail() { echo "$tarball: $*" >&2; exit 1; }
[[ $tarball =~ ^zig-[a-z0-9_]+-[a-z0-9_]+-([0-9]+\.[0-9]+\.[0-9]+)\.tar\.xz$ ]] || fail "not a Zig release tarball"
version=${BASH_REMATCH[1]}
[[ $sha256 =~ ^[0-9a-f]{64}$ ]] || fail "the SHA-256 is not 64 lowercase hex digits"
[ ! -e "$dir" ] || fail "$dir exists"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
url=https://ziglang.org/download/$version/$tarball
curl -fsSL --retry 3 -o "$work/tarball" "$url"
curl -fsSL --retry 3 -o "$work/minisig" "$url.minisig"

actual=$(sha256sum "$work/tarball" | cut -d' ' -f1)
[ "$actual" = "$sha256" ] || fail "SHA-256 $actual, expected $sha256"

# minisign: the signer is "Ed", a key id (8 bytes) and an Ed25519 public key.
# Line 2 of the signature is "ED", the key id and an Ed25519 signature of the
# file's BLAKE2b-512 hash; line 3 the trusted comment; line 4 a signature of
# line 2's signature followed by the trusted comment.
hex() { od -An -v -tx1 | tr -d ' \n'; }
printf '%s' "$signer" | base64 -d > "$work/signer"
sed -n 2p "$work/minisig" | base64 -d > "$work/sig"
sed -n 4p "$work/minisig" | base64 -d > "$work/comment.sig"
signer_hex=$(hex < "$work/signer")
sig_hex=$(hex < "$work/sig")
comment_sig_hex=$(hex < "$work/comment.sig")
[ "${#signer_hex}" -eq 84 ] && [ "${signer_hex:0:4}" = 4564 ] || fail "the signer is not a minisign Ed25519 public key"
[ "${#sig_hex}" -eq 148 ] && [ "${sig_hex:0:4}" = 4544 ] || fail "not a prehashed (ED) minisign signature"
[ "${sig_hex:4:16}" = "${signer_hex:4:16}" ] || fail "signed by key id ${sig_hex:4:16}, not ${signer_hex:4:16}"
[ "${#comment_sig_hex}" -eq 128 ] || fail "no signature of the trusted comment"
comment=$(sed -n '3s/^trusted comment: //p' "$work/minisig")
[ -n "$comment" ] || fail "no trusted comment"

# OpenSSL takes the public key as DER (SubjectPublicKeyInfo).
{ printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; tail -c 32 "$work/signer"; } > "$work/signer.der"
verify() { # message-file signature-file
	openssl pkeyutl -verify -pubin -keyform DER -inkey "$work/signer.der" -rawin -in "$1" -sigfile "$2" > /dev/null
}
tail -c 64 "$work/sig" > "$work/file.sig"
openssl dgst -blake2b512 -binary "$work/tarball" > "$work/blake2b"
verify "$work/blake2b" "$work/file.sig" || fail "bad signature"
{ cat "$work/file.sig"; printf '%s' "$comment"; } > "$work/comment"
verify "$work/comment" "$work/comment.sig" || fail "bad signature of the trusted comment"
# The signature is for this file, not another signed tarball under its name.
if ! [[ $comment =~ ^timestamp:[0-9]+[[:space:]]+file:([^[:space:]]+)[[:space:]]+hashed$ ]] ||
	[ "${BASH_REMATCH[1]}" != "$tarball" ]; then
	fail "the signature is not for $tarball: $comment"
fi

mkdir -p "$dir"
tar -xJf "$work/tarball" -C "$dir" --strip-components=1
[ "$("$dir/zig" version)" = "$version" ] || fail "$dir/zig is not version $version"
echo "Zig $version in $dir, with its SHA-256 and signature checked"
