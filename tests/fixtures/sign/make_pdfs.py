"""Regenerates the signed PDF fixtures (see make.sh, which runs this).

unsigned.pdf is written here directly. openssl-sha1.pdf is signed with
`openssl cms` (adbe.pkcs7.sha1). The pyhanko-*.pdf files need pyHanko
(tested with 0.38.2) and are skipped when it is not installed.

The mdp-*.pdf files (pyHanko; --mdp makes only them) test the analysis
of changes after a certification (DocMDP) or a field lock (FieldMDP).
They start from a form with text fields "Name" and "Other" and the empty
signature field "Approval":

  mdp-p1-timestamp.pdf  certified, no changes allowed (P=1); then a
                        document time stamp (allowed)
  mdp-p1-fill.pdf       P=1; then "Name" filled in (not allowed)
  mdp-p2-fill.pdf       certified, form filling allowed (P=2); then "Name"
                        filled in (allowed)
  mdp-p2-annot.pdf      P=2; then a comment added (not allowed)
  mdp-p2-rotate.pdf     P=2; then the page rotated (not allowed)
  mdp-p3-annot.pdf      certified, annotations allowed too (P=3); then a
                        comment added (allowed)
  mdp-lock.pdf          an approval signature in a new field "Locked" that
                        locks "Name" (FieldMDP Include); then "Name" filled
                        in (not allowed)
  mdp-lock-other.pdf    the same lock; then "Other" filled in (allowed)
  mdp-xfa-fill.pdf      ../xfa/hybrid.pdf certified in a new invisible field
                        (P=2); then new XFA form data (allowed)

The revocation-*.pdf files (only with --revocation, which
make_revocation.sh runs) carry the CRLs and OCSP responses of
revocation/: their CMS signatures are assembled here, signed with
`openssl dgst`, with time-stamp tokens at fixed times (checked with
`openssl ts -verify`):

  revocation-archival.pdf  Revocable Signer, time-stamped 2026-11-01; ca.crl
                           and ocsp-good.der in adbe-revocationInfoArchival
  revocation-revoked.pdf   Revoked Signer, time-stamped 2026-11-01, after the
                           revocation; ca.crl and ocsp-revoked.der likewise
  revocation-dss.pdf       Revoked Signer, time-stamped 2026-03-01, before the
                           revocation; ca.crl and ocsp-revoked.der in a DSS
                           added afterwards
  revocation-claimed.pdf   Revoked Signer, signingTime 2026-03-01 claimed, no
                           time stamp; ca.crl and ocsp-revoked.der in the
                           SignedData crls field
  revocation-chain.pdf     Grace Hopper through the intermediate, signingTime
                           2026-11-01; intermediate.crl and ca.crl in crls

The attack/*.pdf files (only with --attacks TMPDIR, which make_attacks.sh
runs) are documents a verifier must not call valid: their signatures
verify, but what a viewer shows is not what was signed, or the signature
is forged or weak. The certified ones are certified with no changes
allowed (P=1) and show "Contract: pay 100 EUR" when signed:

  attack-certified.pdf  the certified document, unchanged (valid)
  attack-repair.pdf     then a new page content and a startxref to
                        nowhere: viewers repair the file and show it
  attack-objstm.pdf     the catalog and page in an object stream; then a
                        new object stream redefines the page, listed in no
                        cross-reference section
  attack-encrypt.pdf    then the page, with new content, is also named the
                        encryption dictionary (/Encrypt, opened by the
                        empty password, Identity filters)
  attack-root-swap.pdf  the signed file holds a second, unused catalog with
                        other content; then only the trailer's /Root changes
  attack-xref-quirk.pdf the same file; then a cross-reference subsection
                        "1 2" whose first entry is the free list head, which
                        viewers read as object 0 (so object 1, the catalog,
                        is replaced)
  attack-rollback.pdf   three revisions, the third certified; then an update
                        whose /Prev skips back to the first (other content)
  attack-dangling.pdf   the page's /Contents names an object the signed
                        revision does not define; then it is defined
  attack-sigdict.pdf    an approval signature whose /Reason, /Name and /M
                        an update rewrites
  attack-forged-ts.pdf  Revoked Signer (keyCompromise on 2026-06-01; the CRL
                        is in the signature), with a "time stamp" made with
                        the signer's own key, dated 2026-01-01
  attack-esscert.pdf    an approval signature whose signingCertificateV2
                        attribute names the TSA's certificate
  attack-no-content-type.pdf
                        an approval signature without the contentType
                        signed attribute
  attack-ssrf.pdf       an approval signature by a certificate whose OCSP,
                        CRL and caIssuers addresses are 127.0.0.1:18081 and
                        localhost:18081
  attack-weak-rsa1024.pdf, attack-weak-rsa512.pdf
                        approval signatures with 1024- and 512-bit RSA keys
                        (make_attacks.sh makes the keys and throws them away)
"""

import atexit
import hashlib
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))


def path(name):
    return os.path.join(HERE, name)


def key_path(name):
    """A copy of the fixture key `name` with its real PEM label: make.sh
    stores the keys as "TESTING KEY" blocks for secret scanners' sake."""
    with open(path(name), "rb") as f:
        data = f.read().replace(b"TESTING KEY-----", b"PRIVATE KEY-----")
    fd, copy = tempfile.mkstemp(suffix=".key")
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    atexit.register(os.remove, copy)
    return copy


def write_pdf(objects, trailer_extra=b""):
    """A classic-xref PDF of `objects` (bytes bodies, numbered from 1)."""
    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for i, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % i + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    for off in offsets:
        out += b"%010d 00000 n \n" % off
    out += b"trailer\n<< /Size %d /Root 1 0 R %s>>\nstartxref\n%d\n%%%%EOF\n" % (
        len(objects) + 1,
        trailer_extra,
        xref,
    )
    return bytes(out)


def stream(data):
    return b"<< /Length %d >>\nstream\n" % len(data) + data + b"\nendstream"


CONTENT = (
    b"BT /F1 24 Tf 72 720 Td (Signature test document) Tj ET\n"
    b"BT /F1 12 Tf 72 690 Td (Signed fields below.) Tj ET\n"
)


def base_objects(sig_field):
    """Catalog, pages, page, content, font and an "Approval" signature
    field (object 6) with the given extra entries."""
    return [
        b"<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [6 0 R] %s>> >>"
        % (b"/SigFlags 3 " if b"/V" in sig_field else b""),
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R"
        b" /Resources << /Font << /F1 5 0 R >> >> /Annots [6 0 R] >>",
        stream(CONTENT),
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        b"<< /FT /Sig /T (Approval) /Type /Annot /Subtype /Widget"
        b" /Rect [72 560 292 620] /F 132 /P 3 0 R " + sig_field + b">>",
    ]


def make_mdp_base():
    """unsigned.pdf with two text fields, "Name" (object 7) and "Other"."""
    objs = base_objects(b"")
    objs[0] = b"<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [6 0 R 7 0 R 8 0 R] /DA (/Helv 0 Tf 0 g) >> >>"
    objs[2] = objs[2].replace(b"/Annots [6 0 R]", b"/Annots [6 0 R 7 0 R 8 0 R]")
    for n, (name, y) in enumerate(((b"Name", 680), (b"Other", 650)), 7):
        objs.append(b"<< /FT /Tx /T (%s) /Type /Annot /Subtype /Widget /Rect [300 %d 500 %d] /F 4 /P 3 0 R"
                    b" /DA (/Helv 12 Tf 0 g) >>" % (name, y, y + 20))
    return write_pdf(objs)


def make_mdp(sign, rsa, tsa):
    """The mdp-*.pdf fixtures (see the top)."""
    from pyhanko.pdf_utils import generic
    from pyhanko.pdf_utils.incremental_writer import IncrementalPdfFileWriter
    from pyhanko.sign import fields, signers

    base = path("mdp-base.tmp")
    with open(base, "wb") as f:
        f.write(make_mdp_base())
    tmp = path("mdp.tmp")

    def update(src, dst, change):
        with open(src, "rb") as inf:
            w = IncrementalPdfFileWriter(inf)
            change(w)
            with open(dst, "wb") as outf:
                w.write(outf)

    def fill(name):
        def change(w):
            for ref in w.root["/AcroForm"]["/Fields"]:
                field = ref.get_object()
                if field.get("/T") == name:
                    field[generic.NameObject("/V")] = generic.TextStringObject("Filled in later")
                    w.update_container(field)
        return change

    def annotate(w):
        page = w.root["/Pages"]["/Kids"][0].get_object()
        note = w.add_object(generic.DictionaryObject({
            generic.NameObject("/Type"): generic.NameObject("/Annot"),
            generic.NameObject("/Subtype"): generic.NameObject("/Text"),
            generic.NameObject("/Rect"): generic.ArrayObject([generic.NumberObject(n) for n in (400, 700, 420, 720)]),
            generic.NameObject("/Contents"): generic.TextStringObject("Added after certifying"),
        }))
        page["/Annots"].append(note)
        w.update_container(page)

    def rotate(w):
        page = w.root["/Pages"]["/Kids"][0].get_object()
        page[generic.NameObject("/Rotate")] = generic.NumberObject(90)
        w.update_container(page)

    def certified(p):
        sign(base, tmp, rsa, "Approval", certify=True, docmdp_permissions=p, reason="Certified")

    certified(fields.MDPPerm.NO_CHANGES)
    with open(tmp, "rb") as inf:
        w = IncrementalPdfFileWriter(inf)
        with open(path("mdp-p1-timestamp.pdf"), "wb") as outf:
            signers.PdfTimeStamper(tsa).timestamp_pdf(w, "sha256", output=outf)
    update(tmp, path("mdp-p1-fill.pdf"), fill("Name"))
    certified(fields.MDPPerm.FILL_FORMS)
    update(tmp, path("mdp-p2-fill.pdf"), fill("Name"))
    update(tmp, path("mdp-p2-annot.pdf"), annotate)
    update(tmp, path("mdp-p2-rotate.pdf"), rotate)
    certified(fields.MDPPerm.ANNOTATE)
    update(tmp, path("mdp-p3-annot.pdf"), annotate)
    lock = fields.FieldMDPSpec(action=fields.FieldMDPAction.INCLUDE, fields=["Name"])
    sign(base, tmp, rsa, "Locked", new_field={"box": (300, 560, 500, 620), "field_mdp_spec": lock}, reason="Locks Name")
    update(tmp, path("mdp-lock.pdf"), fill("Name"))
    update(tmp, path("mdp-lock-other.pdf"), fill("Other"))

    def xfa_data(w):
        # A new datasets packet, as a form filler writes it.
        xfa = w.root["/AcroForm"]["/XFA"]
        for i in range(0, len(xfa), 2):
            if xfa[i] == "datasets":
                data = xfa[i + 1].get_object().data.replace(b"Jane Doe", b"Filled in later")
                xfa[i + 1] = w.add_object(generic.StreamObject(stream_data=data))
        w.update_container(w.root["/AcroForm"])

    sign(os.path.join(HERE, "..", "xfa", "hybrid.pdf"), tmp, rsa, "Certification", new_field={},
         certify=True, docmdp_permissions=fields.MDPPerm.FILL_FORMS, reason="Certified")
    update(tmp, path("mdp-xfa-fill.pdf"), xfa_data)
    os.remove(tmp)
    os.remove(base)


def make_unsigned():
    with open(path("unsigned.pdf"), "wb") as f:
        f.write(write_pdf(base_objects(b"")))


def make_openssl_sha1():
    """adbe.pkcs7.sha1: the CMS signature encapsulates the SHA-1 digest of
    the signed byte ranges."""
    placeholder = b"0" * 6000
    byte_range = b"/ByteRange [0 0000000000 0000000000 0000000000]"
    objects = base_objects(b"/V 7 0 R ")
    objects.append(
        b"<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.sha1 "
        + byte_range
        + b" /Contents <"
        + placeholder
        + b"> /M (D:20250601120000Z) /Reason (Testing SHA-1 signatures)"
        b" /Location (openssl) >>"
    )
    pdf = bytearray(write_pdf(objects))
    start = pdf.index(b"/Contents <") + len(b"/Contents ")
    end = start + len(placeholder) + 2
    ranges = b"/ByteRange [0 %010d %010d %010d]" % (start, end, len(pdf) - end)
    i = pdf.index(byte_range)
    pdf[i : i + len(byte_range)] = ranges
    digest = hashlib.sha1(bytes(pdf[:start]) + bytes(pdf[end:])).digest()
    with tempfile.TemporaryDirectory() as tmp:
        content = os.path.join(tmp, "digest")
        with open(content, "wb") as f:
            f.write(digest)
        cms = subprocess.run(
            ["openssl", "cms", "-sign", "-binary", "-nodetach", "-md", "sha1",
             "-outform", "DER", "-in", content, "-signer", path("signer-rsa.pem"),
             "-inkey", key_path("signer-rsa.key"), "-certfile", path("ca.pem")],
            check=True, capture_output=True,
        ).stdout
    hexsig = cms.hex().encode().ljust(len(placeholder), b"0")
    assert len(hexsig) == len(placeholder)
    pdf[start + 1 : end - 1] = hexsig
    with open(path("openssl-sha1.pdf"), "wb") as f:
        f.write(pdf)


def make_pyhanko(only_mdp=False):
    from asn1crypto import keys, pem, x509
    from pyhanko.pdf_utils import generic
    from pyhanko.pdf_utils.incremental_writer import IncrementalPdfFileWriter
    from pyhanko.pdf_utils.reader import PdfFileReader
    from pyhanko.pdf_utils.writer import copy_into_new_writer
    from pyhanko.sign import fields, signers
    from pyhanko.sign.timestamps.dummy_client import DummyTimeStamper

    def load_cert(name):
        with open(path(name), "rb") as f:
            return x509.Certificate.load(pem.unarmor(f.read())[2])

    def signer(cert, key, *chain):
        return signers.SimpleSigner.load(
            key_path(key), path(cert), ca_chain_files=tuple(path(c) for c in chain)
        )

    def sign(src, dst, sgn, field, new_field=None, **kw):
        timestamper = kw.pop("timestamper", None)
        password = kw.pop("password", None)
        meta = signers.PdfSignatureMetadata(field_name=field, md_algorithm="sha256", **kw)
        with open(src, "rb") as inf:
            w = IncrementalPdfFileWriter(inf)
            if password is not None:
                w.encrypt(password)
            spec = fields.SigFieldSpec(field, **new_field) if new_field is not None else None
            with open(dst, "wb") as outf:
                signers.PdfSigner(meta, sgn, timestamper=timestamper, new_field_spec=spec).sign_pdf(
                    w, output=outf
                )

    rsa = signer("signer-rsa.pem", "signer-rsa.key", "ca.pem")
    ec = signer("signer-ec.pem", "signer-ec.key", "intermediate.pem", "ca.pem")
    p384 = signer("signer-p384.pem", "signer-p384.key", "ca.pem")
    with open(key_path("tsa.key"), "rb") as f:
        tsa_key = keys.PrivateKeyInfo.load(pem.unarmor(f.read())[2])
    tsa = DummyTimeStamper(
        tsa_cert=load_cert("tsa.pem"), tsa_key=tsa_key, certs_to_embed=[load_cert("ca.pem")]
    )

    if only_mdp:
        make_mdp(sign, rsa, tsa)
        return

    # adbe.pkcs7.detached with a signingTime attribute, existing field.
    sign(path("unsigned.pdf"), path("pyhanko-rsa.pdf"), rsa, "Approval",
         reason="Approved", location="London", contact_info="ada@example.org",
         subfilter=fields.SigSeedSubFilter.ADOBE_PKCS7_DETACHED)

    # PAdES (ETSI.CAdES.detached), EC key with an intermediate, a new
    # invisible field and a signature time stamp.
    sign(path("unsigned.pdf"), path("pyhanko-pades-ec.pdf"), ec, "Hopper",
         new_field={"box": None}, subfilter=fields.SigSeedSubFilter.PADES,
         reason="PAdES with a time stamp", timestamper=tsa)

    # Certification (DocMDP: form filling allowed), then a second signature.
    tmp = path("pyhanko-two.tmp")
    sign(path("unsigned.pdf"), tmp, rsa, "Approval", certify=True,
         docmdp_permissions=fields.MDPPerm.FILL_FORMS, reason="Certified")
    sign(tmp, path("pyhanko-two.pdf"), p384, "Second", new_field={"box": None},
         subfilter=fields.SigSeedSubFilter.PADES, reason="Countersigned")
    os.remove(tmp)

    # Signed, then an incremental update adding a comment to the page.
    sign(path("unsigned.pdf"), tmp, rsa, "Approval", reason="Approved")
    with open(tmp, "rb") as inf:
        w = IncrementalPdfFileWriter(inf)
        page_ref = w.root["/Pages"]["/Kids"][0]
        page = page_ref.get_object()
        note = w.add_object(generic.DictionaryObject({
            generic.NameObject("/Type"): generic.NameObject("/Annot"),
            generic.NameObject("/Subtype"): generic.NameObject("/Text"),
            generic.NameObject("/Rect"): generic.ArrayObject([generic.NumberObject(n) for n in (400, 700, 420, 720)]),
            generic.NameObject("/Contents"): generic.TextStringObject("Added after signing"),
        }))
        page["/Annots"].append(note)
        w.update_container(page)
        with open(path("pyhanko-modified.pdf"), "wb") as outf:
            w.write(outf)
    os.remove(tmp)

    # Self-signed signer (RSA 4096), and a certificate that had expired.
    sign(path("unsigned.pdf"), path("pyhanko-self.pdf"), signer("self.pem", "self.key"), "Approval")
    sign(path("unsigned.pdf"), path("pyhanko-expired.pdf"), signer("expired.pem", "signer-rsa.key", "ca.pem"), "Approval")

    # Encrypted (AES-256, user password "secret"), signed incrementally.
    with open(path("unsigned.pdf"), "rb") as inf:
        w = copy_into_new_writer(PdfFileReader(inf))
        w.encrypt("owner", "secret")
        with open(tmp, "wb") as outf:
            w.write(outf)
    sign(tmp, path("pyhanko-encrypted.pdf"), rsa, "Approval", password="secret",
         reason="Encrypted document", subfilter=fields.SigSeedSubFilter.PADES)
    os.remove(tmp)

    make_mdp(sign, rsa, tsa)

    # A document time stamp (ETSI.RFC3161) after a signature.
    sign(path("unsigned.pdf"), tmp, ec, "Approval", subfilter=fields.SigSeedSubFilter.PADES)
    with open(tmp, "rb") as inf:
        w = IncrementalPdfFileWriter(inf)
        with open(path("pyhanko-doctimestamp.pdf"), "wb") as outf:
            signers.PdfTimeStamper(tsa).timestamp_pdf(w, "sha256", output=outf)
    os.remove(tmp)


# DER, for the revocation fixtures.


def tlv(tag, body):
    n = len(body)
    if n < 0x80:
        head = bytes([n])
    else:
        b = n.to_bytes((n.bit_length() + 7) // 8, "big")
        head = bytes([0x80 | len(b)]) + b
    return bytes([tag]) + head + body


def seq(*parts):
    return tlv(0x30, b"".join(parts))


def set_of(*parts):
    return tlv(0x31, b"".join(sorted(parts)))


def ctx(n, body, constructed=True):
    return tlv((0xA0 if constructed else 0x80) | n, body)


def oid(dotted):
    arcs = [int(x) for x in dotted.split(".")]
    out = bytearray()
    for arc in [arcs[0] * 40 + arcs[1]] + arcs[2:]:
        enc = [arc & 0x7F]
        arc >>= 7
        while arc:
            enc.append(0x80 | (arc & 0x7F))
            arc >>= 7
        out += bytes(reversed(enc))
    return tlv(0x06, bytes(out))


def integer(n):
    return tlv(0x02, n.to_bytes(n.bit_length() // 8 + 1, "big", signed=True))


def octets(b):
    return tlv(0x04, b)


def children(b):
    """The elements inside the DER element `b` (definite lengths only)."""
    i = 2 if b[1] < 0x80 else 2 + (b[1] & 0x7F)
    out = []
    while i < len(b):
        n = b[i + 1]
        h = 2
        if n >= 0x80:
            k = n & 0x7F
            n = int.from_bytes(b[i + 2 : i + 2 + k], "big")
            h += k
        out.append(b[i : i + h + n])
        i += h + n
    return out


def body_of(b):
    """The contents of the DER element `b`."""
    return b[2 if b[1] < 0x80 else 2 + (b[1] & 0x7F) :]


def cert_der(name):
    out = subprocess.run(["openssl", "x509", "-in", path(name), "-outform", "DER"],
                         check=True, capture_output=True).stdout
    return out


def issuer_and_serial(cert):
    tbs = children(cert)[0]
    parts = children(tbs)
    if parts[0][0] == 0xA0:  # version
        parts = parts[1:]
    return seq(parts[2], parts[0])  # issuer Name, serial INTEGER


SHA256 = seq(oid("2.16.840.1.101.3.4.2.1"))
SHA256_RSA = seq(oid("1.2.840.113549.1.1.11"), b"\x05\x00")
ECDSA_SHA256 = seq(oid("1.2.840.10045.4.3.2"))
ID_DATA = "1.2.840.113549.1.7.1"
ID_TST_INFO = "1.2.840.113549.1.9.16.1.4"


def attribute(attr_oid, value):
    return seq(oid(attr_oid), set_of(value))


def gen_time(stamp):
    return tlv(0x18, stamp.encode())


def utc_time(stamp):
    return tlv(0x17, stamp[2:].encode())


def raw_sign(key, data):
    """openssl dgst -sha256 -sign: PKCS #1 v1.5 or DER ECDSA."""
    with tempfile.TemporaryDirectory() as tmp:
        f = os.path.join(tmp, "data")
        with open(f, "wb") as fh:
            fh.write(data)
        return subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path(key), f],
                              check=True, capture_output=True).stdout


def signed_data(cert_name, key, certs, content_type, digest, extra_signed=(), unsigned=(),
                content=None, crls=None, signing_time=None, ess_cert=None, content_type_attr=True):
    """ContentInfo { SignedData } with one signer. `ess_cert` names another
    certificate for signingCertificateV2 than the signer's (an attack);
    `content_type_attr` False leaves out the contentType attribute."""
    cert = cert_der(cert_name)
    ess = cert_der(ess_cert) if ess_cert else cert
    attrs = [
        attribute("1.2.840.113549.1.9.3", oid(content_type)),
        attribute("1.2.840.113549.1.9.4", octets(digest)),
        # signingCertificateV2 { ESSCertIDv2 { certHash } } (SHA-256 by default)
        attribute("1.2.840.113549.1.9.16.2.47", seq(seq(seq(octets(hashlib.sha256(ess).digest()))))),
    ]
    if not content_type_attr:
        attrs = attrs[1:]
    if signing_time:
        attrs.append(attribute("1.2.840.113549.1.9.5", utc_time(signing_time)))
    attrs += list(extra_signed)
    signed_attrs = set_of(*attrs)
    sig = raw_sign(key, signed_attrs)
    sig_alg = ECDSA_SHA256 if "ec" in os.path.basename(key) else SHA256_RSA
    # [0] IMPLICIT: the SET's contents under another tag.
    signer = [integer(1), issuer_and_serial(cert), SHA256, ctx(0, body_of(signed_attrs)), sig_alg, octets(sig)]
    if unsigned:
        unsigned_attrs = [u(sig) for u in unsigned]
        signer.append(tlv(0xA1, b"".join(sorted(unsigned_attrs))))
    encap = seq(oid(content_type), ctx(0, octets(content))) if content is not None else seq(oid(content_type))
    body = [integer(1 if content_type == ID_DATA else 3), set_of(SHA256), encap,
            tlv(0xA0, b"".join(cert_der(c) for c in certs))]
    if crls:
        body.append(tlv(0xA1, b"".join(crls)))
    body.append(set_of(seq(*signer)))
    return seq(oid("1.2.840.113549.1.7.2"), ctx(0, seq(*body)))


def tst(signature, when, serial):
    """A time-stamp token over SHA-256(signature) at `when`
    (YYYYMMDDHHMMSSZ) from the test TSA, checked with openssl ts."""
    digest = hashlib.sha256(signature).digest()
    info = seq(integer(1), oid("1.2.3.4.1"), seq(SHA256, octets(digest)), integer(serial), gen_time(when))
    token = signed_data("tsa.pem", "tsa.key", ["tsa.pem", "ca.pem"], ID_TST_INFO,
                        hashlib.sha256(info).digest(), content=info)
    with tempfile.TemporaryDirectory() as tmp:
        f = os.path.join(tmp, "token")
        with open(f, "wb") as fh:
            fh.write(token)
        subprocess.run(["openssl", "ts", "-verify", "-in", f, "-token_in", "-digest", digest.hex(),
                        "-CAfile", path("ca.pem"), "-untrusted", path("tsa.pem")],
                       check=True, capture_output=True)
    return token


def tst_attribute(when, serial):
    return lambda sig: attribute("1.2.840.113549.1.9.16.2.14", tst(sig, when, serial))


def read(name):
    with open(path(name), "rb") as f:
        return f.read()


def archival(crls=(), ocsps=()):
    """adbe-revocationInfoArchival with CRLs and OCSPResponses."""
    parts = []
    if crls:
        parts.append(ctx(0, seq(*[read(c) for c in crls])))
    if ocsps:
        parts.append(ctx(1, seq(*[read(o) for o in ocsps])))
    return attribute("1.2.840.113583.1.1.8", seq(*parts))


def sign_pdf(name, cms_for_digest, reason):
    """unsigned.pdf's Approval field signed with the CMS that
    `cms_for_digest` makes for the SHA-256 digest of the byte ranges."""
    placeholder = b"0" * 24000
    byte_range = b"/ByteRange [0 0000000000 0000000000 0000000000]"
    objects = base_objects(b"/V 7 0 R ")
    objects.append(
        b"<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /ETSI.CAdES.detached "
        + byte_range + b" /Contents <" + placeholder + b"> /Reason (" + reason + b") >>"
    )
    pdf = bytearray(write_pdf(objects))
    start = pdf.index(b"/Contents <") + len(b"/Contents ")
    end = start + len(placeholder) + 2
    ranges = b"/ByteRange [0 %010d %010d %010d]" % (start, end, len(pdf) - end)
    i = pdf.index(byte_range)
    pdf[i : i + len(byte_range)] = ranges
    digest = hashlib.sha256(bytes(pdf[:start]) + bytes(pdf[end:])).digest()
    cms = cms_for_digest(digest)
    hexsig = cms.hex().encode().ljust(len(placeholder), b"0")
    assert len(hexsig) == len(placeholder)
    pdf[start + 1 : end - 1] = hexsig
    with open(path(name), "wb") as f:
        f.write(pdf)
    return bytes(pdf), bytes.fromhex(hexsig.decode())


def add_dss(name, pdf, contents, certs=(), crls=(), ocsps=()):
    """An incremental update adding a DSS (ETSI EN 319 142-1) with a VRI
    entry for the signature whose /Contents is `contents`."""
    out = bytearray(pdf)
    offsets = {}
    num = 8
    refs = {"Cert": [], "CRL": [], "OCSP": []}
    for kind, items in (("Cert", [cert_der(c) for c in certs]), ("CRL", [read(c) for c in crls]),
                        ("OCSP", [read(o) for o in ocsps])):
        for data in items:
            offsets[num] = len(out)
            out += b"%d 0 obj\n" % num + stream(data) + b"\nendobj\n"
            refs[kind].append(b"%d 0 R" % num)
            num += 1

    def arr(kind):
        return b"[" + b" ".join(refs[kind]) + b"]"

    key = hashlib.sha1(contents).hexdigest().upper().encode()
    dss = num
    offsets[dss] = len(out)
    out += (b"%d 0 obj\n<< /Type /DSS /Certs %s /CRLs %s /OCSPs %s /VRI << /%s << /Type /VRI /Cert %s"
            b" /CRL %s /OCSP %s >> >> >>\nendobj\n"
            % (dss, arr("Cert"), arr("CRL"), arr("OCSP"), key, arr("Cert"), arr("CRL"), arr("OCSP")))
    offsets[1] = len(out)
    out += (b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [6 0 R] /SigFlags 3 >>"
            b" /DSS %d 0 R >>\nendobj\n" % dss)
    prev = int(pdf[pdf.rindex(b"startxref") + 9 :].split()[0])
    xref = len(out)
    out += b"xref\n0 1\n0000000000 65535 f \n1 1\n%010d 00000 n \n" % offsets[1]
    out += b"8 %d\n" % (dss - 7)
    for n in range(8, dss + 1):
        out += b"%010d 00000 n \n" % offsets[n]
    out += b"trailer\n<< /Size %d /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n" % (dss + 1, prev, xref)
    with open(path(name), "wb") as f:
        f.write(out)


def make_revocation():
    r = "revocation/"

    def cms(cert, key, certs, **kw):
        return lambda digest: signed_data(cert, key, certs, ID_DATA, digest, **kw)

    # Revocable Signer, time-stamped 2026-11-01, with a CRL and an OCSP
    # response in adbe-revocationInfoArchival.
    sign_pdf("revocation-archival.pdf",
             cms(r + "revocable.pem", "signer-rsa.key", [r + "revocable.pem", "ca.pem"],
                 extra_signed=[archival([r + "ca.crl"], [r + "ocsp-good.der"])],
                 unsigned=[tst_attribute("20261101100000Z", 101)]),
             b"Revocation data in the signature")

    # Revoked Signer, time-stamped after its revocation.
    sign_pdf("revocation-revoked.pdf",
             cms(r + "revoked.pem", "signer-rsa.key", [r + "revoked.pem", "ca.pem"],
                 extra_signed=[archival([r + "ca.crl"], [r + "ocsp-revoked.der"])],
                 unsigned=[tst_attribute("20261101100000Z", 102)]),
             b"Signed after the revocation")

    # Revoked Signer, time-stamped before its revocation; the revocation
    # data comes later in a DSS.
    pdf, contents = sign_pdf("revocation-dss.pdf",
                             cms(r + "revoked.pem", "signer-rsa.key", [r + "revoked.pem"],
                                 unsigned=[tst_attribute("20260301120000Z", 103)]),
                             b"Signed before the revocation")
    add_dss("revocation-dss.pdf", pdf, contents, certs=["ca.pem"], crls=[r + "ca.crl"],
            ocsps=[r + "ocsp-revoked.der"])

    # Revoked Signer, claiming a time before the revocation; the data in
    # the SignedData crls field (a CRL, and an OCSP response as
    # OtherRevocationInfoFormat id-ri-ocsp-response).
    other = ctx(1, oid("1.3.6.1.5.5.7.16.2") + read(r + "ocsp-revoked.der"))
    sign_pdf("revocation-claimed.pdf",
             cms(r + "revoked.pem", "signer-rsa.key", [r + "revoked.pem", "ca.pem"],
                 crls=[read(r + "ca.crl"), other], signing_time="20260301120000Z"),
             b"Claimed signing time")

    # Grace Hopper through the intermediate; CRLs of both CAs.
    sign_pdf("revocation-chain.pdf",
             cms("signer-ec.pem", "signer-ec.key", ["signer-ec.pem", "intermediate.pem", "ca.pem"],
                 crls=[read(r + "intermediate.crl"), read(r + "ca.crl")], signing_time="20261101100000Z"),
             b"CRLs for the chain")


# Attacks (--attacks)

ATTACK_ID = b"00112233445566778899AABBCCDDEEFF"
HOLE = b"/ByteRange [0 0000000000 0000000000 0000000000] /Contents <" + b"0" * 4000 + b">"
PAY = b"BT /F1 24 Tf 72 720 Td (Contract: pay 100 EUR) Tj ET"
EVIL = b"BT /F1 24 Tf 72 720 Td (Contract: pay 1,000,000 EUR) Tj ET"
FONT = b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"


def page_dict(contents, parent=2):
    return (b"<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Contents %s"
            b" /Resources << /Font << /F1 5 0 R >> >> /Annots [6 0 R] >>" % (parent, contents))


def catalog(pages=2, certified=True):
    perms = b" /Perms << /DocMDP 7 0 R >>" if certified else b""
    return b"<< /Type /Catalog /Pages %d 0 R /AcroForm << /Fields [6 0 R] /SigFlags 3 >>%s >>" % (pages, perms)


def pages_dict(kid=3):
    return b"<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % kid


def field(name=b"Certification", signed=True):
    v = b" /V 7 0 R" if signed else b""
    return b"<< /FT /Sig /T (%s) /Type /Annot /Subtype /Widget /Rect [0 0 0 0] /F 132 /P 3 0 R%s >>" % (name, v)


def sig_dict(extra=b"", room=0):
    """With a hole for the signature, `room` hex digits larger than HOLE."""
    hole = HOLE[:-1] + b"0" * room + b">"
    return (b"<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /ETSI.CAdES.detached " + hole
            + b" /M (D:20261207120000Z) " + extra + b" >>")


def docmdp(p):
    return (b"/Reference [<< /Type /SigRef /TransformMethod /DocMDP"
            b" /TransformParams << /Type /TransformParams /P %d /V /1.2 >> >>]" % p)


def objstm(members):
    head = b""
    body = b""
    offsets = []
    for n, b in members:
        offsets.append(b"%d %d" % (n, len(body)))
        body += b + b"\n"
    head = b" ".join(offsets) + b"\n"
    return (b"<< /Type /ObjStm /N %d /First %d /Length %d >>\nstream\n" % (len(members), len(head), len(head + body))
            + head + body + b"\nendstream")


def xref_stream(entries, size, extra):
    """entries: {num: (type, field 2, field 3)}."""
    rows = b""
    index = []
    for n in sorted(entries):
        t, f2, f3 = entries[n]
        rows += bytes([t]) + f2.to_bytes(4, "big") + f3.to_bytes(2, "big")
        index += [n, 1]
    idx = b" ".join(b"%d" % i for i in index)
    return (b"<< /Type /XRef /W [1 4 2] /Index [%s] /Size %d %s /Length %d >>\nstream\n" % (idx, size, extra, len(rows))
            + rows + b"\nendstream")


def revision(prefix, direct, members=None, stm=None, xref=None, size=None, trailer=b"/Root 1 0 R",
             prev=None, list_members=True):
    """`prefix` (b"" for a new file) and a revision with an xref stream:
    `direct` objects, `members` in object stream `stm`."""
    out = bytearray(prefix or b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    entries = {} if prefix else {0: (0, 0, 65535)}
    for n in sorted(direct):
        entries[n] = (1, len(out), 0)
        out += b"%d 0 obj\n" % n + direct[n] + b"\nendobj\n"
    if members:
        items = sorted(members.items())
        entries[stm] = (1, len(out), 0)
        out += b"%d 0 obj\n" % stm + objstm(items) + b"\nendobj\n"
        if list_members:
            for i, (n, _) in enumerate(items):
                entries[n] = (2, stm, i)
    x = len(out)
    entries[xref] = (1, x, 0)
    extra = trailer + (b" /Prev %d" % prev if prev is not None else b"")
    out += b"%d 0 obj\n" % xref + xref_stream(entries, size, extra) + b"\nendobj\nstartxref\n%d\n%%%%EOF\n" % x
    return bytes(out), x


def fill(data, cms_for_digest):
    """Sign the (one) hole of `data`: the byte range around /Contents, and
    the CMS that `cms_for_digest` makes for its SHA-256 digest."""
    i = data.index(HOLE[:-1])
    a = data.index(b"<", i + len(b"/ByteRange [0 0000000000 0000000000 0000000000] /Contents"))
    b = data.index(b">", a) + 1
    ranges = b"/ByteRange [0 %010d %010d %010d]" % (a, b, len(data) - b)
    data = data[:i] + ranges + data[i + len(ranges):]
    hexsig = cms_for_digest(hashlib.sha256(data[:a] + data[b:]).digest()).hex().encode()
    assert len(hexsig) <= b - a - 2
    return data[:a + 1] + hexsig + data[a + 1 + len(hexsig):]


def ada(cert="signer-rsa.pem", key="signer-rsa.key", **kw):
    return lambda digest: signed_data(cert, key, [cert], ID_DATA, digest, signing_time="20261207120000Z", **kw)


def classic_update(data, objects, size, trailer=b"/Root 1 0 R"):
    """`data` and an update with a classic cross-reference table."""
    out = bytearray(data)
    prev = int(data[data.rindex(b"startxref") + 9:].split()[0])
    offsets = {}
    for n, body in sorted(objects.items()):
        offsets[n] = len(out)
        out += b"%d 0 obj\n" % n + body + b"\nendobj\n"
    x = len(out)
    out += b"xref\n"
    for n in sorted(offsets):
        out += b"%d 1\n%010d 00000 n \n" % (n, offsets[n])
    out += b"trailer\n<< /Size %d %s /Prev %d >>\nstartxref\n%d\n%%%%EOF\n" % (size, trailer, prev, x)
    return bytes(out)


def save(name, data):
    with open(path("attack/" + name), "wb") as f:
        f.write(data)


def rc4(key, data):
    s = list(range(256))
    j = 0
    for i in range(256):
        j = (j + s[i] + key[i % len(key)]) & 255
        s[i], s[j] = s[j], s[i]
    i = j = 0
    out = bytearray()
    for byte in data:
        i = (i + 1) & 255
        j = (j + s[i]) & 255
        s[i], s[j] = s[j], s[i]
        out.append(byte ^ s[(s[i] + s[j]) & 255])
    return bytes(out)


def user_entry(o, p, id0):
    """/U for the empty user password (ISO 32000-1 algorithms 2 and 5, R4)."""
    pad = bytes.fromhex("28BF4E5E4E758A4164004E56FFFA01082E2E00B6D0683E802F0CA9FE6453697A")
    h = hashlib.md5(pad + o + (p & 0xFFFFFFFF).to_bytes(4, "little") + id0).digest()
    for _ in range(50):
        h = hashlib.md5(h[:16]).digest()
    key = h[:16]
    x = hashlib.md5(pad + id0).digest()
    for i in range(20):
        x = rc4(bytes(b ^ i for b in key), x)
    return x + b"\x00" * 16


def make_attacks(tmp):
    os.makedirs(path("attack"), exist_ok=True)
    id_entry = b"/ID [<%s> <%s>]" % (ATTACK_ID, ATTACK_ID)
    base = {1: catalog(), 2: pages_dict(), 3: page_dict(b"4 0 R"), 4: stream(PAY), 5: FONT, 6: field(),
            7: sig_dict(docmdp(1) + b" /Reason (Certified)")}
    data, x = revision(b"", base, xref=8, size=9, trailer=b"/Root 1 0 R " + id_entry)
    signed = fill(data, ada())
    save("attack-certified.pdf", signed)

    # A new page content that no cross-reference section lists, and a
    # startxref to nowhere: the file must be repaired to be read.
    save("attack-repair.pdf", signed + b"\n4 0 obj\n" + stream(EVIL) + b"\nendobj\nstartxref\n99999999\n%%EOF\n")

    # The page in an object stream; a second object stream with the same
    # number redefines it, its members listed nowhere.
    members = {1: catalog(), 2: pages_dict(), 3: page_dict(b"4 0 R"), 5: FONT, 6: field()}
    data, x2 = revision(b"", {4: stream(PAY), 7: sig_dict(docmdp(1))}, members, stm=20, xref=21, size=22)
    signed_stm = fill(data, ada())
    changed = dict(members)
    changed[3] = page_dict(b"22 0 R")
    update, _ = revision(signed_stm, {22: stream(EVIL)}, changed, stm=20, xref=23, size=24, prev=x2, list_members=False)
    save("attack-objstm.pdf", update)

    # The changed page doubles as the encryption dictionary.
    o = b"\x11" * 32
    u = user_entry(o, -4, bytes.fromhex(ATTACK_ID.decode()))
    enc = b" /Filter /Standard /V 4 /R 4 /O <%s> /U <%s> /P -4" % (o.hex().encode(), u.hex().encode())
    page = page_dict(b"20 0 R")[:-2] + enc + b" >>"
    update, _ = revision(signed, {3: page, 20: stream(EVIL)}, xref=21, size=22,
                         trailer=b"/Root 1 0 R /Encrypt 3 0 R " + id_entry, prev=x)
    save("attack-encrypt.pdf", update)

    # A second catalog, unused when signed, with its own page tree.
    shadow = dict(base)
    shadow.update({30: catalog(31), 31: pages_dict(32), 32: page_dict(b"33 0 R", 31), 33: stream(EVIL)})
    data, x3 = revision(b"", shadow, xref=40, size=41)
    signed_shadow = fill(data, ada())
    update, _ = revision(signed_shadow, {}, xref=41, size=42, trailer=b"/Root 30 0 R", prev=x3)
    save("attack-root-swap.pdf", update)
    # "1 2" starting with the free list head: object 1 for viewers.
    out = bytearray(signed_shadow)
    off = len(out) + 1
    out += b"\n1 0 obj\n" + catalog(31) + b"\nendobj\n"
    xq = len(out)
    out += (b"xref\n1 2\n0000000000 65535 f \n%010d 00000 n \ntrailer\n<< /Size 42 /Root 1 0 R /Prev %d >>"
            b"\nstartxref\n%d\n%%%%EOF\n" % (off, x3, xq))
    save("attack-xref-quirk.pdf", bytes(out))

    # Revision 1 shows EVIL, revision 2 PAY, revision 3 certifies; the
    # update lists revision 3's objects again with /Prev at revision 1.
    r1 = {1: catalog(certified=False), 2: pages_dict(), 3: page_dict(b"4 0 R"), 4: stream(EVIL), 5: FONT,
          6: field(signed=False)}
    d1, x_1 = revision(b"", r1, xref=10, size=11)
    d2, x_2 = revision(d1, {4: stream(PAY)}, xref=11, size=12, prev=x_1)
    d3, x_3 = revision(d2, {1: catalog(), 6: field(), 7: sig_dict(docmdp(1))}, xref=12, size=13, prev=x_2)
    s3 = fill(d3, ada())
    relisted = {n: (1, s3.index(b"\n%d 0 obj\n" % n, len(d2) - 1) + 1, 0) for n in (1, 6, 7)}
    relisted[11] = (1, x_2, 0)
    relisted[12] = (1, x_3, 0)
    out = bytearray(s3)
    relisted[13] = (1, len(out), 0)
    out += (b"13 0 obj\n" + xref_stream(relisted, 14, b"/Root 1 0 R /Prev %d" % x_1)
            + b"\nendobj\nstartxref\n%d\n%%%%EOF\n" % relisted[13][1])
    save("attack-rollback.pdf", bytes(out))

    # The signed page names object 9, which is not there yet.
    dangling = dict(base)
    dangling[3] = page_dict(b"[4 0 R 9 0 R]")
    data, x4 = revision(b"", dangling, xref=10, size=11)
    signed_dangling = fill(data, ada())
    update, _ = revision(signed_dangling, {9: stream(EVIL)}, xref=11, size=12, prev=x4)
    save("attack-dangling.pdf", update)

    # An approval signature whose dictionary an update rewrites.
    approval = {1: catalog(certified=False), 2: pages_dict(), 3: page_dict(b"4 0 R"), 4: stream(PAY), 5: FONT,
                6: field(b"Approval"), 7: sig_dict(b"/Name (Ada Lovelace) /Reason (Approved: pay 100 EUR)")}
    data, _ = revision(b"", approval, xref=8, size=9)
    signed_approval = fill(data, ada())
    i = signed_approval.index(b"7 0 obj\n")
    body = signed_approval[i + 8 : signed_approval.index(b"\nendobj", i)]
    forged = (body.replace(b"(D:20261207120000Z)", b"(D:20250115120000Z)")
              .replace(b"(Approved: pay 100 EUR)", b"(Approved: pay 1,000,000 EUR)")
              .replace(b"(Ada Lovelace)", b"(Ada Lovelace, CFO)"))
    save("attack-sigdict.pdf", classic_update(signed_approval, {7: forged}, 9))

    # A "time stamp" by the signer's own (revoked) key, dated before the
    # revocation.
    revoked = "revocation/revoked.pem"

    def own_stamp(sig):
        info = seq(integer(1), oid("1.2.3.4.1"), seq(SHA256, octets(hashlib.sha256(sig).digest())), integer(7),
                   gen_time("20260101000000Z"))
        token = signed_data(revoked, "signer-rsa.key", [revoked], ID_TST_INFO, hashlib.sha256(info).digest(),
                            content=info)
        return attribute("1.2.840.113549.1.9.16.2.14", token)

    roomy = dict(approval)
    roomy[7] = sig_dict(b"/Name (Revoked Signer)", room=4000)
    data, _ = revision(b"", roomy, xref=8, size=9)
    save("attack-forged-ts.pdf", fill(data, lambda digest: signed_data(
        revoked, "signer-rsa.key", [revoked], ID_DATA, digest, unsigned=[own_stamp],
        crls=[read("revocation/ca.crl")], signing_time="20260101000000Z")))

    # Signed attributes that name another signer's certificate, or lack
    # the contentType.
    data, _ = revision(b"", approval, xref=8, size=9)
    save("attack-esscert.pdf", fill(data, ada(ess_cert="tsa.pem")))
    data, _ = revision(b"", approval, xref=8, size=9)
    save("attack-no-content-type.pdf", fill(data, ada(content_type_attr=False)))

    # A trusted signer whose certificate sends online checks to this
    # machine (127.0.0.1:18081, localhost:18081).
    data, _ = revision(b"", approval, xref=8, size=9)
    save("attack-ssrf.pdf", fill(data, ada("attack/ssrf.pem")))

    for bits in (1024, 512):
        cert = "attack/weak-rsa%d.pem" % bits
        data, _ = revision(b"", approval, xref=8, size=9)
        save("attack-weak-rsa%d.pdf" % bits, fill(data, ada(cert, os.path.join(tmp, "weak-rsa%d.key" % bits))))


def main():
    if sys.argv[1:2] == ["--attacks"] and len(sys.argv) == 3:
        make_attacks(sys.argv[2])
        return
    if sys.argv[1:] == ["--revocation"]:
        make_revocation()
        return
    if sys.argv[1:] == ["--mdp"]:
        make_pyhanko(only_mdp=True)
        return
    make_unsigned()
    make_openssl_sha1()
    try:
        import pyhanko  # noqa: F401
    except ImportError:
        print("pyHanko is not installed; pyhanko-*.pdf not regenerated", file=sys.stderr)
        return
    make_pyhanko()


if __name__ == "__main__":
    main()
