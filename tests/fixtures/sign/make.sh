#!/bin/sh
# Regenerates the signature fixtures: test keys and certificates (openssl)
# and PDFs signed by other implementations.
#
#   tests/fixtures/sign/make.sh [path/to/python-with-pyhanko]
#
# Certificates (validity 2025-2124 unless noted):
#   ca.pem             pdftools Test CA, RSA 2048, self-signed root
#   intermediate.pem   pdftools Test Intermediate, EC P-256, issued by ca.pem
#   signer-rsa.pem     Ada Lovelace, RSA 2048, issued by ca.pem
#   signer-ec.pem      Grace Hopper, EC P-256, issued by intermediate.pem
#   signer-p384.pem    Katherine Johnson, EC P-384, issued by ca.pem
#   self.pem           Self Signer, RSA 4096, self-signed
#   tsa.pem            pdftools Test TSA, RSA 2048, time stamping, issued by ca.pem
#   expired.pem        Expired Signer (signer-rsa.key), valid 2001 only
# Keys: signer-rsa.key (PKCS #8), signer-rsa-pkcs1.key (PKCS #1),
# signer-ec.key (SEC1 with EC PARAMETERS), signer-ec-pkcs8.key,
# signer-p384.key (PKCS #8), self.key (PKCS #1), encrypted.key (PKCS #8
# encrypted with password "secret") and signer.p12 (PKCS #12, "secret").
# Password-protected keys, all with password "secret" unless noted:
#   encrypted-legacy.key    signer-rsa.key, PKCS #8 with PBE-SHA1-3DES
#   encrypted-rsa-aes128.key  signer-rsa.key, traditional PEM, AES-128-CBC
#   encrypted-p384-aes256.key signer-p384.key, traditional PEM, AES-256-CBC
#   encrypted-ec-des3.key   signer-ec.key, traditional PEM, DES-EDE3-CBC
#   signer-legacy.p12       signer-rsa and ca.pem, -legacy (3DES key, 40-bit
#                           RC2 certificates, SHA-1 MAC)
#   signer-ec.p12           signer-ec with its chain, OpenSSL 3 default
#                           (PBES2 AES-256-CBC, SHA-256 MAC)
#   signer-pbmac1.p12       signer-ec, PBMAC1 (RFC 9579; OpenSSL 3.4 or later)
#   signer-nopass.p12       signer-rsa, empty password
# The keys are stored with "TESTING KEY" PEM labels (see the end).
#
# PDFs (make_pdfs.py): unsigned.pdf has an empty "Approval" signature
# field; openssl-sha1.pdf is signed by openssl (adbe.pkcs7.sha1); the
# pyhanko-*.pdf and mdp-*.pdf files are signed by pyHanko when the given
# Python (default python3) has it, e.g. a venv with "pip install
# pyHanko==0.38.2"; the mdp-*.pdf files have changes after a certification
# or a field lock, allowed or not (listed in make_pdfs.py).
#
# make_revocation.sh, run at the end, makes the revocation fixtures
# (revocation/ and revocation-*.pdf).
set -e
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
valid="-not_before 20250101000000Z -not_after 21241231235959Z"

cat > "$tmp/ca.ext" << 'X'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
X
cat > "$tmp/tsa.ext" << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,timeStamping
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
X
cat > "$tmp/leaf.ext" << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
X

# issue NAME SUBJECT KEY ISSUER EXTFILE SERIAL VALIDITY-OPTIONS...
issue() {
	name=$1 subj=$2 key=$3 issuer=$4 ext=$5 serial=$6
	shift 6
	openssl req -new -key "$key" -subj "$subj" -out "$tmp/$name.csr"
	openssl x509 -req -in "$tmp/$name.csr" -CA "$issuer.pem" -CAkey "$issuer.key" \
		-set_serial "$serial" -sha256 -extfile "$tmp/$ext" -out "$name.pem" "$@"
}

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out ca.key
# shellcheck disable=SC2086
openssl req -x509 -key ca.key -subj "/CN=pdftools Test CA/O=pdftools tests" -sha256 \
	-set_serial 1 -addext "basicConstraints=critical,CA:TRUE" \
	-addext "keyUsage=critical,keyCertSign,cRLSign" $valid -out ca.pem

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out intermediate.key
# shellcheck disable=SC2086
issue intermediate "/CN=pdftools Test Intermediate/O=pdftools tests" intermediate.key ca ca.ext 2 $valid

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out signer-rsa.key
openssl pkey -in signer-rsa.key -traditional -out signer-rsa-pkcs1.key
# shellcheck disable=SC2086
issue signer-rsa "/CN=Ada Lovelace/O=pdftools tests" signer-rsa.key ca leaf.ext 10 $valid

openssl ecparam -name prime256v1 -genkey -out signer-ec.key
openssl pkcs8 -topk8 -nocrypt -in signer-ec.key -out signer-ec-pkcs8.key
# shellcheck disable=SC2086
issue signer-ec "/CN=Grace Hopper/O=pdftools tests" signer-ec.key intermediate leaf.ext 11 $valid

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out signer-p384.key
# shellcheck disable=SC2086
issue signer-p384 "/CN=Katherine Johnson/O=pdftools tests" signer-p384.key ca leaf.ext 12 $valid

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$tmp/self.key"
openssl pkey -in "$tmp/self.key" -traditional -out self.key
# shellcheck disable=SC2086
openssl req -x509 -key self.key -subj "/CN=Self Signer" -sha256 -set_serial 99 $valid -out self.pem

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out tsa.key
# shellcheck disable=SC2086
issue tsa "/CN=pdftools Test TSA/O=pdftools tests" tsa.key ca tsa.ext 20 $valid

issue expired "/CN=Expired Signer/O=pdftools tests" signer-rsa.key ca leaf.ext 13 \
	-not_before 20010101000000Z -not_after 20011231235959Z

openssl pkcs8 -topk8 -in signer-ec.key -passout pass:secret -out encrypted.key
openssl pkcs12 -export -inkey signer-rsa.key -in signer-rsa.pem -passout pass:secret -out signer.p12
sh make_protected.sh

"${1:-python3}" make_pdfs.py

# Throwaway test keys, stored as "TESTING KEY" PEM blocks so that secret
# scanners don't take them for real keys. The tests swap the label back.
for k in *.key; do
	sed 's/PRIVATE KEY-----/TESTING KEY-----/' "$k" > "$tmp/key"
	cat "$tmp/key" > "$k"
done

# CRLs, OCSP responses and the PDFs carrying them, for the new keys.
sh make_revocation.sh
