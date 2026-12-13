#!/bin/sh
# Password-protected keys and PKCS #12 files made from the plain test keys
# (see make.sh, which runs this before relabeling the keys). Run on its
# own, it takes the keys as stored ("TESTING KEY" labels) and stores its
# output the same way.
set -e
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for k in signer-rsa signer-ec signer-p384; do
	sed 's/TESTING KEY-----/PRIVATE KEY-----/' "$k.key" > "$tmp/$k.key"
done
pw="-passout pass:secret"
# shellcheck disable=SC2086
openssl pkcs8 -topk8 -v1 PBE-SHA1-3DES -in "$tmp/signer-rsa.key" $pw -out encrypted-legacy.key
# shellcheck disable=SC2086
openssl rsa -in "$tmp/signer-rsa.key" -traditional -aes128 $pw -out encrypted-rsa-aes128.key
# shellcheck disable=SC2086
openssl ec -in "$tmp/signer-p384.key" -aes256 $pw -out encrypted-p384-aes256.key
# shellcheck disable=SC2086
openssl ec -in "$tmp/signer-ec.key" -des3 $pw -out encrypted-ec-des3.key
# shellcheck disable=SC2086
openssl pkcs12 -export -legacy -inkey "$tmp/signer-rsa.key" -in signer-rsa.pem -certfile ca.pem $pw -out signer-legacy.p12
cat intermediate.pem ca.pem > "$tmp/chain.pem"
# shellcheck disable=SC2086
openssl pkcs12 -export -inkey "$tmp/signer-ec.key" -in signer-ec.pem -certfile "$tmp/chain.pem" $pw -out signer-ec.p12
# shellcheck disable=SC2086
openssl pkcs12 -export -pbmac1_pbkdf2 -inkey "$tmp/signer-ec.key" -in signer-ec.pem $pw -out signer-pbmac1.p12
openssl pkcs12 -export -inkey "$tmp/signer-rsa.key" -in signer-rsa.pem -passout pass: -out signer-nopass.p12
for k in encrypted-legacy encrypted-rsa-aes128 encrypted-p384-aes256 encrypted-ec-des3; do
	sed 's/PRIVATE KEY-----/TESTING KEY-----/' "$k.key" > "$tmp/key"
	cat "$tmp/key" > "$k.key"
done
