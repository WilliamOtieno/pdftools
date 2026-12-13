#!/bin/sh
# Certificates and PDFs of attack/: forged or misused signatures that the
# verifier must not call valid. Runs on its own, from the stored test CA
# and keys (make.sh's), and leaves those alone. The certificates reuse the
# stored keys; the weak RSA keys (1024 and 512 bits) are made in a
# temporary directory for the occasion and not kept. Then
# `make_pdfs.py --attacks` writes the PDFs (see there), and
# make_policies.sh the chains with certificate policies.
set -e
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p attack
valid="-not_before 20250101000000Z -not_after 21241231235959Z"
for k in ca intermediate signer-rsa tsa; do
	sed 's/TESTING KEY-----/PRIVATE KEY-----/' "$k.key" > "$tmp/$k.key"
done
cp ca.pem "$tmp/ca.pem"

ext() {
	cat > "$tmp/$1.ext"
}
ext leaf << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
X
ext tls << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=DNS:payments.example.com
X
ext docsign << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,nonRepudiation
extendedKeyUsage=1.3.6.1.5.5.7.3.36
X
ext encipher << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,keyEncipherment
X
ext critical << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
1.3.6.1.4.1.55555.1=critical,ASN1:NULL
X
ext tls-ca << 'X'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
extendedKeyUsage=serverAuth
X
ext pathlen0 << 'X'
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
X
ext sub-ca << 'X'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
X
ext nc-ca << 'X'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
nameConstraints=critical,permitted;email:example.org,permitted;DNS:example.org,permitted;dirName:nc_dir
[nc_dir]
O=pdftools tests
X
ext nc-ok << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
subjectAltName=email:ada@example.org
X
ext nc-email << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
subjectAltName=email:mallory@evil.test
X

ext ssrf << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
authorityInfoAccess=OCSP;URI:http://127.0.0.1:18081/ocsp-probe,caIssuers;URI:http://127.0.0.1:18081/issuer-probe
crlDistributionPoints=URI:http://localhost:18081/crl-probe
X

# issue NAME SUBJECT KEY ISSUER-CERT ISSUER-KEY EXT SERIAL
issue() {
	openssl req -new -key "$3" -subj "$2" -out "$tmp/$1.csr"
	# shellcheck disable=SC2086
	openssl x509 -req -in "$tmp/$1.csr" -CA "$4" -CAkey "$5" -set_serial "$7" -sha256 \
		-extfile "$tmp/$6.ext" $valid -out "attack/$1.pem"
}
ca="$tmp/ca.pem $tmp/ca.key"
rsa="$tmp/signer-rsa.key"
# shellcheck disable=SC2086
{
	issue tls-server "/CN=payments.example.com/O=pdftools tests" "$rsa" $ca tls 30
	issue doc-signing "/CN=Document Signer/O=pdftools tests" "$rsa" $ca docsign 31
	issue no-signing-ku "/CN=Encryption Only/O=pdftools tests" "$rsa" $ca encipher 32
	issue unknown-critical "/CN=Unknown Critical/O=pdftools tests" "$rsa" $ca critical 33
	issue tls-ca "/CN=pdftools Web CA/O=pdftools tests" "$tmp/intermediate.key" $ca tls-ca 34
	issue tls-ca-leaf "/CN=Through the Web CA/O=pdftools tests" "$rsa" attack/tls-ca.pem "$tmp/intermediate.key" leaf 35
	issue pathlen0-ca "/CN=pdftools Path Length 0 CA/O=pdftools tests" "$tmp/intermediate.key" $ca pathlen0 36
	issue sub-ca "/CN=pdftools Sub CA/O=pdftools tests" "$tmp/tsa.key" attack/pathlen0-ca.pem "$tmp/intermediate.key" sub-ca 37
	issue pathlen-leaf "/CN=Too Deep/O=pdftools tests" "$rsa" attack/sub-ca.pem "$tmp/tsa.key" leaf 38
	issue nc-ca "/CN=pdftools Constrained CA/O=pdftools tests" "$tmp/intermediate.key" $ca nc-ca 39
	issue nc-ok "/O=pdftools tests/CN=Ada at example.org" "$rsa" attack/nc-ca.pem "$tmp/intermediate.key" nc-ok 40
	issue nc-email "/O=pdftools tests/CN=Mallory" "$rsa" attack/nc-ca.pem "$tmp/intermediate.key" nc-email 41
	issue nc-dir "/O=Evil Corp/CN=Ada at example.org" "$rsa" attack/nc-ca.pem "$tmp/intermediate.key" nc-ok 42
	issue ssrf "/CN=Local Addresses/O=pdftools tests" "$rsa" $ca ssrf 43
}

for bits in 1024 512; do
	openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:$bits -out "$tmp/weak-rsa$bits.key" 2> /dev/null
	# shellcheck disable=SC2086
	issue weak-rsa$bits "/CN=Weak RSA $bits/O=pdftools tests" "$tmp/weak-rsa$bits.key" $ca leaf $((50 + bits / 512))
done

"${1:-python3}" make_pdfs.py --attacks "$tmp"
sh make_policies.sh
