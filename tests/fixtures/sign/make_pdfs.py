"""Regenerates the signed PDF fixtures (see make.sh, which runs this).

unsigned.pdf is written here directly. openssl-sha1.pdf is signed with
`openssl cms` (adbe.pkcs7.sha1). The pyhanko-*.pdf files need pyHanko
(tested with 0.38.2) and are skipped when it is not installed.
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


def make_pyhanko():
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

    # A document time stamp (ETSI.RFC3161) after a signature.
    sign(path("unsigned.pdf"), tmp, ec, "Approval", subfilter=fields.SigSeedSubFilter.PADES)
    with open(tmp, "rb") as inf:
        w = IncrementalPdfFileWriter(inf)
        with open(path("pyhanko-doctimestamp.pdf"), "wb") as outf:
            signers.PdfTimeStamper(tsa).timestamp_pdf(w, "sha256", output=outf)
    os.remove(tmp)


def main():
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
