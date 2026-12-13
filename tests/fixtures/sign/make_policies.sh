#!/bin/sh
# Certificate chains of attack/ for certificate policies (RFC 5280 6.1)
# and a root's path length. Runs on its own, from the stored test CA and
# keys (make.sh's), and leaves those alone; make_attacks.sh runs it at its
# end. Every certificate reuses a stored key: the CAs intermediate.key or
# tsa.key, the signers signer-rsa.key (the tests sign with it). Two CA
# certificates with the same name and key differ only in their
# extensions, so that the same certificates below chain through either.
#
#   tests/fixtures/sign/make_policies.sh
#
# Policies 1.3.6.1.4.1.55555.2.1 (P1) and .2 (P2); anyPolicy is 2.5.29.32.0.
# Issued by ca.pem unless noted:
#   policy-ca.pem            P1, requireExplicitPolicy 0
#   policy-ca-optional.pem   the same CA, P1 only
#   policy-leaf.pem          P1, by policy-ca (valid)
#   policy-other-leaf.pem    P2, by policy-ca (no policy for the whole chain)
#   map-ca.pem               P1, requireExplicitPolicy 0
#   nomap-ca.pem             the same CA, also inhibitPolicyMapping 0
#   map-sub.pem              P1, maps P1 to P2, by map-ca
#   map-leaf.pem             P2, by map-sub (valid through map-ca only)
#   noany-ca.pem             anyPolicy, requireExplicitPolicy 0, inhibitAnyPolicy 0
#   any-ca.pem               the same CA without inhibitAnyPolicy
#   noany-leaf.pem           anyPolicy, by noany-ca (valid through any-ca only)
#   map-any-ca.pem           P1, maps P1 to anyPolicy (forbidden)
#   map-from-any-ca.pem      the same CA, maps anyPolicy to P1 (forbidden)
#   map-any-leaf.pem         P1, by map-any-ca
#   dup-policy.pem           P1 twice
#   fanout-ca1.pem           ten policies 1.3.6.1.4.1.55555.3.1-10, each
#                            mapped to all ten
#   fanout-ca2.pem           the same, by fanout-ca1
#   fanout-leaf.pem          the ten policies, by fanout-ca2: 10, 100 and
#                            1000 nodes in the policy tree's levels
#   pathlen0-root.pem        a self-signed root with pathLenConstraint 0
#   pathlen0-root-ca.pem     a CA, by pathlen0-root
#   pathlen0-root-leaf.pem   by pathlen0-root-ca (one intermediate too many)
#   pathlen0-root-direct.pem by pathlen0-root (valid)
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

p1=1.3.6.1.4.1.55555.2.1
p2=1.3.6.1.4.1.55555.2.2
any=2.5.29.32.0
ca="basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign"
leaf="basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,nonRepudiation"

# ext NAME LINES: an extension file
ext() {
	printf '%s\n' "$2" > "$tmp/$1.ext"
}
ext policy-ca "$ca
certificatePolicies=$p1
policyConstraints=critical,requireExplicitPolicy:0"
ext policy-ca-optional "$ca
certificatePolicies=$p1"
ext p1 "$leaf
certificatePolicies=$p1"
ext p2 "$leaf
certificatePolicies=$p2"
ext any "$leaf
certificatePolicies=$any"
ext dup "$leaf
certificatePolicies=$p1,$p1"
ext map-ca "$ca
certificatePolicies=$p1
policyConstraints=critical,requireExplicitPolicy:0"
ext nomap-ca "$ca
certificatePolicies=$p1
policyConstraints=critical,requireExplicitPolicy:0,inhibitPolicyMapping:0"
ext map-sub "$ca
certificatePolicies=$p1
policyMappings=critical,$p1:$p2"
ext noany-ca "$ca
certificatePolicies=$any
policyConstraints=critical,requireExplicitPolicy:0
inhibitAnyPolicy=critical,0"
ext any-ca "$ca
certificatePolicies=$any
policyConstraints=critical,requireExplicitPolicy:0"
ext map-any-ca "$ca
certificatePolicies=$p1
policyMappings=critical,$p1:$any"
ext map-from-any-ca "$ca
certificatePolicies=$p1
policyMappings=critical,$any:$p1"
ext ca "$ca"
ext leaf "$leaf"

q=1.3.6.1.4.1.55555.3
pols=
maps=
i=1
while [ $i -le 10 ]; do
	pols="$pols${pols:+,}$q.$i"
	j=1
	while [ $j -le 10 ]; do
		maps="$maps${maps:+,}$q.$i:$q.$j"
		j=$((j + 1))
	done
	i=$((i + 1))
done
ext fanout-ca "$ca
certificatePolicies=$pols
policyMappings=critical,$maps"
ext fanout-leaf "$leaf
certificatePolicies=$pols"

# issue NAME SUBJECT KEY ISSUER-CERT ISSUER-KEY EXT SERIAL
issue() {
	openssl req -new -key "$3" -subj "$2" -out "$tmp/$1.csr"
	# shellcheck disable=SC2086
	openssl x509 -req -in "$tmp/$1.csr" -CA "$4" -CAkey "$5" -set_serial "$7" -sha256 \
		-extfile "$tmp/$6.ext" $valid -out "attack/$1.pem"
}
root="$tmp/ca.pem $tmp/ca.key"
int="$tmp/intermediate.key"
rsa="$tmp/signer-rsa.key"
tsa="$tmp/tsa.key"
# shellcheck disable=SC2086
{
	issue policy-ca "/CN=pdftools Policy CA/O=pdftools tests" "$int" $root policy-ca 60
	issue policy-ca-optional "/CN=pdftools Policy CA/O=pdftools tests" "$int" $root policy-ca-optional 61
	issue policy-leaf "/CN=Policy Signer/O=pdftools tests" "$rsa" attack/policy-ca.pem "$int" p1 62
	issue policy-other-leaf "/CN=Other Policy Signer/O=pdftools tests" "$rsa" attack/policy-ca.pem "$int" p2 63

	issue map-ca "/CN=pdftools Mapping CA/O=pdftools tests" "$int" $root map-ca 64
	issue nomap-ca "/CN=pdftools Mapping CA/O=pdftools tests" "$int" $root nomap-ca 65
	issue map-sub "/CN=pdftools Mapping Sub CA/O=pdftools tests" "$tsa" attack/map-ca.pem "$int" map-sub 66
	issue map-leaf "/CN=Mapped Policy Signer/O=pdftools tests" "$rsa" attack/map-sub.pem "$tsa" p2 67

	issue noany-ca "/CN=pdftools anyPolicy CA/O=pdftools tests" "$int" $root noany-ca 68
	issue any-ca "/CN=pdftools anyPolicy CA/O=pdftools tests" "$int" $root any-ca 69
	issue noany-leaf "/CN=Any Policy Signer/O=pdftools tests" "$rsa" attack/noany-ca.pem "$int" any 70

	issue map-any-ca "/CN=pdftools Any Mapping CA/O=pdftools tests" "$int" $root map-any-ca 71
	issue map-from-any-ca "/CN=pdftools Any Mapping CA/O=pdftools tests" "$int" $root map-from-any-ca 72
	issue map-any-leaf "/CN=Any Mapping Signer/O=pdftools tests" "$rsa" attack/map-any-ca.pem "$int" p1 73
	issue dup-policy "/CN=Duplicate Policy Signer/O=pdftools tests" "$rsa" $root dup 74

	issue fanout-ca1 "/CN=pdftools Fan-out CA 1/O=pdftools tests" "$int" $root fanout-ca 75
	issue fanout-ca2 "/CN=pdftools Fan-out CA 2/O=pdftools tests" "$tsa" attack/fanout-ca1.pem "$int" fanout-ca 76
	issue fanout-leaf "/CN=Fan-out Signer/O=pdftools tests" "$rsa" attack/fanout-ca2.pem "$tsa" fanout-leaf 77
}

# shellcheck disable=SC2086
openssl req -x509 -key "$int" -subj "/CN=pdftools Path Length 0 Root/O=pdftools tests" -sha256 \
	-set_serial 78 -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
	-addext "keyUsage=critical,keyCertSign,cRLSign" $valid -out attack/pathlen0-root.pem
# shellcheck disable=SC2086
{
	issue pathlen0-root-ca "/CN=pdftools Below Path Length 0 Root/O=pdftools tests" "$tsa" attack/pathlen0-root.pem "$int" ca 79
	issue pathlen0-root-leaf "/CN=One Intermediate Too Many/O=pdftools tests" "$rsa" attack/pathlen0-root-ca.pem "$tsa" leaf 80
	issue pathlen0-root-direct "/CN=Directly Below Path Length 0 Root/O=pdftools tests" "$rsa" attack/pathlen0-root.pem "$int" leaf 81
}
