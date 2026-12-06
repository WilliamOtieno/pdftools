#!/bin/sh
# Regenerates the encrypted fixtures used by src/pdf/crypt.zig tests.
# plain.pdf is document.buildTestPdf(2 pages). User password "U", owner "O".
# Needs pdftk-java, Ghostscript and a Python with pypdf + cryptography.
set -e
cd "$(dirname "$0")"
pdftk plain.pdf output pdftk-rc4-40.pdf encrypt_40bit user_pw U owner_pw O
pdftk plain.pdf output pdftk-rc4-128.pdf encrypt_128bit user_pw U owner_pw O
pdftk plain.pdf output pdftk-aes-128.pdf encrypt_aes128 user_pw U owner_pw O
pdftk plain.pdf output pdftk-rc4-128-owner-only.pdf encrypt_128bit owner_pw O
gs -q -dNOPAUSE -dBATCH -dSAFER -sDEVICE=pdfwrite -sOwnerPassword=O -sUserPassword=U \
   -dEncryptionR=2 -dKeyLength=40 -sOutputFile=gs-r2-rc4-40.pdf plain.pdf
gs -q -dNOPAUSE -dBATCH -dSAFER -sDEVICE=pdfwrite -sOwnerPassword=O -sUserPassword=U \
   -dEncryptionR=3 -dKeyLength=56 -sOutputFile=gs-r3-rc4-56.pdf plain.pdf
python3 - <<'PY'
from pypdf import PdfReader, PdfWriter
for out, alg, upw in [("pypdf-aes-256-r5.pdf", "AES-256-R5", "U"),
                      ("pypdf-aes-256-r6.pdf", "AES-256", "U"),
                      ("pypdf-aes-256-r6-owner-only.pdf", "AES-256", "")]:
    w = PdfWriter(clone_from=PdfReader("plain.pdf"))
    w.encrypt(user_password=upw, owner_password="O", algorithm=alg)
    w.write(out)
PY
