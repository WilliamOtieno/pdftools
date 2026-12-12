#!/bin/sh
# Regenerates the revocation fixtures in revocation/ with openssl, from
# the test CA and intermediate of make.sh (whose keys it leaves alone),
# then the PDFs that carry them (make_pdfs.py --revocation). make.sh runs
# this at its end, after making new keys.
#
#   tests/fixtures/sign/make_revocation.sh
#
# Certificates (validity 2025-2124), with OCSP, caIssuers and CRL
# addresses under the reserved .test domain (never resolvable; the tests
# serve them from 127.0.0.1):
#   revocable.pem   Revocable Signer, serial 0x1E, signer-rsa.key, by ca.pem
#   revoked.pem     Revoked Signer, serial 0x1F, signer-rsa.key, by ca.pem,
#                   revoked on 2026-06-01 (key compromise)
#   online-ec.pem   Online EC Signer, serial 0x21, signer-ec.key, by
#                   intermediate.pem
#   responder.pem   pdftools Test OCSP Responder, serial 0x20, responder.key
#                   (EC P-256), by ca.pem: id-kp-OCSPSigning, id-pkix-ocsp-nocheck
# CRLs (DER):
#   ca.crl              by ca.pem: 0x1F revoked; 2026-07-01, next 2027-07-01
#   ca-stale.crl        by ca.pem: nothing revoked; 2025-01-01, next 2025-02-01
#   ca-onlyca.crl       by ca.pem: nothing revoked; CA certificates only (IDP)
#   intermediate.crl    by intermediate.pem: nothing revoked; 2026-07-01, next 2027-07-01
# OCSP responses (DER OCSPResponse, made now, valid ten years unless noted):
#   ocsp-good.der            0x1E good, signed by ca.pem
#   ocsp-revoked.der         0x1F revoked, signed by ca.pem
#   ocsp-unknown.der         0x0C (signer-p384.pem) unknown, signed by ca.pem
#   ocsp-delegated.der       0x1E good, signed by responder.pem
#   ocsp-keyid.der           0x1E good, signed by ca.pem, responder named by key hash
#   ocsp-wrong-responder.der 0x1E good, signed by tsa.pem (not an OCSP responder)
#   ocsp-short.der           0x1E good, signed by ca.pem, valid one minute
#   ocsp-nonce.der           0x1E good, signed by ca.pem, answering a request with a nonce
#   ocsp-online-ec.der       0x21 good, signed by intermediate.pem
#   ocsp-hopper.der          0x0B (signer-ec.pem) good, signed by intermediate.pem
set -e
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p revocation
r=revocation
valid="-not_before 20250101000000Z -not_after 21241231235959Z"

# The stored keys have "TESTING KEY" labels (see make.sh).
key() { sed 's/TESTING KEY-----/PRIVATE KEY-----/' "$1" > "$tmp/$(basename "$1")"; echo "$tmp/$(basename "$1")"; }
ca_key=$(key ca.key)
int_key=$(key intermediate.key)
rsa_key=$(key signer-rsa.key)
ec_key=$(key signer-ec.key)
tsa_key=$(key tsa.key)

cat > "$tmp/leaf.ext" << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
authorityInfoAccess=OCSP;URI:http://ocsp.pdftools.test/ca,caIssuers;URI:http://certs.pdftools.test/ca.der
crlDistributionPoints=URI:http://crl.pdftools.test/ca.crl
X
cat > "$tmp/leaf-int.ext" << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
authorityInfoAccess=OCSP;URI:http://ocsp.pdftools.test/intermediate,caIssuers;URI:http://certs.pdftools.test/intermediate.der
crlDistributionPoints=URI:http://crl.pdftools.test/intermediate.crl
X
cat > "$tmp/responder.ext" << 'X'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,OCSPSigning
noCheck=ignored
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
X

# issue NAME SUBJECT KEY ISSUER-CERT ISSUER-KEY EXTFILE SERIAL
issue() {
	openssl req -new -key "$3" -subj "$2" -out "$tmp/$1.csr"
	# shellcheck disable=SC2086
	openssl x509 -req -in "$tmp/$1.csr" -CA "$4" -CAkey "$5" -set_serial "$7" -sha256 \
		-extfile "$tmp/$6" -out "$r/$1.pem" $valid
}

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$tmp/responder.key"
issue revocable "/CN=Revocable Signer/O=pdftools tests" "$rsa_key" ca.pem "$ca_key" leaf.ext 0x1E
issue revoked "/CN=Revoked Signer/O=pdftools tests" "$rsa_key" ca.pem "$ca_key" leaf.ext 0x1F
issue responder "/CN=pdftools Test OCSP Responder/O=pdftools tests" "$tmp/responder.key" ca.pem "$ca_key" responder.ext 0x20
issue online-ec "/CN=Online EC Signer/O=pdftools tests" "$ec_key" intermediate.pem "$int_key" leaf-int.ext 0x21

# The CAs' databases (openssl ca's index.txt), one with 0x1F revoked.
tab=$(printf '\t')
exp=21241231235959Z
{
	echo "V${tab}${exp}${tab}${tab}02${tab}unknown${tab}/CN=pdftools Test Intermediate/O=pdftools tests"
	echo "V${tab}${exp}${tab}${tab}0A${tab}unknown${tab}/CN=Ada Lovelace/O=pdftools tests"
	echo "V${tab}${exp}${tab}${tab}14${tab}unknown${tab}/CN=pdftools Test TSA/O=pdftools tests"
	echo "V${tab}${exp}${tab}${tab}1E${tab}unknown${tab}/CN=Revocable Signer/O=pdftools tests"
	echo "V${tab}${exp}${tab}${tab}20${tab}unknown${tab}/CN=pdftools Test OCSP Responder/O=pdftools tests"
} > "$tmp/ca-old.txt"
{
	cat "$tmp/ca-old.txt"
	echo "R${tab}${exp}${tab}260601000000Z,keyCompromise${tab}1F${tab}unknown${tab}/CN=Revoked Signer/O=pdftools tests"
} > "$tmp/ca.txt"
{
	echo "V${tab}${exp}${tab}${tab}0B${tab}unknown${tab}/CN=Grace Hopper/O=pdftools tests"
	echo "V${tab}${exp}${tab}${tab}21${tab}unknown${tab}/CN=Online EC Signer/O=pdftools tests"
} > "$tmp/int.txt"

# crl NAME INDEX CERT KEY THIS NEXT [EXTENSIONS-SECTION]
crl() {
	cat > "$tmp/ca.cnf" << X
[ca]
default_ca = test
[test]
database = $tmp/$2
crlnumber = $tmp/crlnumber
default_md = sha256
[crl_ext]
authorityKeyIdentifier = keyid:always
[onlyca]
authorityKeyIdentifier = keyid:always
issuingDistributionPoint = critical, @idp
[idp]
fullname = URI:http://crl.pdftools.test/ca.crl
onlyCA = TRUE
X
	echo 01 > "$tmp/crlnumber"
	openssl ca -gencrl -config "$tmp/ca.cnf" -cert "$3" -keyfile "$4" -crlexts "${7:-crl_ext}" \
		-crl_lastupdate "$5" -crl_nextupdate "$6" -out "$tmp/crl.pem" 2> /dev/null
	openssl crl -in "$tmp/crl.pem" -outform DER -out "$r/$1.crl"
}
crl ca ca.txt ca.pem "$ca_key" 20260701000000Z 20270701000000Z
crl ca-stale ca-old.txt ca.pem "$ca_key" 20250101000000Z 20250201000000Z
crl ca-onlyca ca-old.txt ca.pem "$ca_key" 20260701000000Z 20270701000000Z onlyca
crl intermediate int.txt intermediate.pem "$int_key" 20260701000000Z 20270701000000Z

# ocsp NAME CERT ISSUER INDEX SIGNER SIGNER-KEY [OPTIONS...]: a request
# made without a nonce (unless -nonce is the first option) and answered.
ocsp() {
	name=$1 cert=$2 issuer=$3 index=$4 signer=$5 signer_key=$6
	shift 6
	nonce=-no_nonce
	if [ "${1:-}" = -nonce ]; then nonce=-nonce; shift; fi
	openssl ocsp -issuer "$issuer" -cert "$cert" "$nonce" -reqout "$tmp/req.der" > /dev/null
	openssl ocsp -index "$tmp/$index" -CA "$issuer" -rsigner "$signer" -rkey "$signer_key" \
		-reqin "$tmp/req.der" -respout "$r/$name.der" "$@" > /dev/null
}
ocsp ocsp-good $r/revocable.pem ca.pem ca.txt ca.pem "$ca_key" -ndays 3650
ocsp ocsp-revoked $r/revoked.pem ca.pem ca.txt ca.pem "$ca_key" -ndays 3650
ocsp ocsp-unknown signer-p384.pem ca.pem ca.txt ca.pem "$ca_key" -ndays 3650
ocsp ocsp-delegated $r/revocable.pem ca.pem ca.txt $r/responder.pem "$tmp/responder.key" -ndays 3650
ocsp ocsp-keyid $r/revocable.pem ca.pem ca.txt ca.pem "$ca_key" -ndays 3650 -resp_key_id
ocsp ocsp-wrong-responder $r/revocable.pem ca.pem ca.txt tsa.pem "$tsa_key" -ndays 3650
ocsp ocsp-short $r/revocable.pem ca.pem ca.txt ca.pem "$ca_key" -nmin 1
ocsp ocsp-nonce $r/revocable.pem ca.pem ca.txt ca.pem "$ca_key" -nonce -ndays 3650
ocsp ocsp-online-ec $r/online-ec.pem intermediate.pem int.txt intermediate.pem "$int_key" -ndays 3650
ocsp ocsp-hopper signer-ec.pem intermediate.pem int.txt intermediate.pem "$int_key" -ndays 3650

sed 's/PRIVATE KEY-----/TESTING KEY-----/' "$tmp/responder.key" > $r/responder.key

python3 make_pdfs.py --revocation
