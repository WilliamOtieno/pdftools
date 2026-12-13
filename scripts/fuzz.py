#!/usr/bin/env python3
"""Mutation fuzzer for pdftools.

--kind pdf (the default) mutates seed PDFs (the fixtures, raw and
uncompressed by pdftools itself) and runs the read-only commands, plus
merge/split/rotate/flatten/unpack into a temporary directory, on each mutant.
--kind content mutates the same seeds and lists and edits their page
content (content --delete, --move, --transform, --set-text).
--kind image mutates the PNG, JPEG, GIF, BMP and TIFF fixtures for
convert and stamp,
--kind data FDF and XFDF exported from the form fixtures (and a JSON
sample) for fill, --kind pem the DER inside the signing fixtures'
certificates and keys for sign and signatures --trust, --kind keyfile
the PKCS #12 files and password-protected keys (the DER of encrypted
PEM, keeping its Proc-Type and DEK-Info headers) for sign with the key's
password from the environment, a file, or none, --kind
revocation the DER of the fixture CRLs, OCSP responses and
certificates, put in a DSS added to signed fixtures, for signatures
(offline: --online is never used), --kind script the FormCalc and
JavaScript in the XFA fixtures' scripts and the activities of their
events (rewrapped in a valid PDF; the JavaScript also run through eval,
the Function constructor, with and strict code, and given ES2015 syntax,
deep nesting and awkward numbers), for fill (also clicking buttons that
add and remove subform instances), xfa import and the editor's copy for
PDF.js's XFA layer (/pdf?xfa_view=1, fragments put in), --kind acrojs the
JavaScript of the AcroForm fixtures' field, page and document actions
(tests/fixtures/acroform), for fill (with and without --answers), pdftk
fill_form, and the editor's form events (a server is started for each
mutant, which gets the events of each of its fields and pages, a fill,
and the timers its scripts set), --kind jpx the JPEG 2000 fixtures
(tests/fixtures/images/jpx: codestreams, JP2 and JPX files, with HTJ2K
and Part 2 marker segments and JPX boxes among the tokens), each mutant
drawn by a small PDF at two sizes (full and reduced resolution) with one
of several image dictionaries (/SMaskInData, /ColorSpace overrides,
masks), for render,
and --kind jbig2 the JBIG2 streams of the fixtures (NAME.jb2 with
globals NAME.glob.jb2 if present), some with a flag flipped that changes
how a segment is read (MMR, TPGDON, the extended template, colour), each
mutant wrapped in a one-page PDF for render, --kind font the embedded
font programs of the fixtures (the /FontFile, /FontFile2 and /FontFile3
streams of the PDFs as pdftools uncompresses them, with sfnt tables,
cmap headers, Type 1 and CFF tokens and extremes among the tokens), each
mutant put back in its PDF with its /Length and cross-reference table
made to match, for render, text and content --json, and --kind xfa the
layout of the XFA fixtures (sizes, layouts, page areas, breaks, occur,
draws, and data packets of thousands of groups) for render, flatten and
xfa layout. Build the binary
with runtime safety first, so out-of-bounds access and integer overflow
panic instead of being undefined:

    zig build -Doptimize=ReleaseSafe -p zig-out/fuzz
    python3 scripts/fuzz.py --bin zig-out/fuzz/bin/pdftools --cases 20000
    python3 scripts/fuzz.py --bin zig-out/fuzz/bin/pdftools --kind image

A crash (signal or panic), a timeout, or a run whose resident memory exceeds
--max-rss (the run is killed at that point) is saved under WORK/crashes with
the command line and stderr. Exit status is 1 when anything was found.
Corpus and crash files are not meant to be committed.
"""

import argparse
import base64
import ctypes
import hashlib
import http.client
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ProcessPoolExecutor

# Each entry: arguments after the binary; {in} is the input, {out} a temp dir.
# Commands that read XFA forms read template fragments under the fixtures
# (--fragments), not beside the mutants.
COMMANDS = [
    ["info", "{in}"],
    ["pdftk", "{in}", "dump_data"],
    ["fields", "{in}", "--fragments", "{fragments}"],
    ["text", "{in}"],
    ["content", "{in}"],
    ["unpack", "{in}", "--list"],
    ["signatures", "{in}"],
    ["meta", "{in}"],
    ["fdf", "{in}", "-o", "{out}/f.fdf"],
    ["merge", "-o", "{out}/m.pdf", "{in}", "{in}"],
    ["split", "{in}", "-o", "{out}/p_%d.pdf"],
    ["rotate", "{in}", "90", "-o", "{out}/r.pdf"],
    ["flatten", "{in}", "-o", "{out}/fl.pdf", "--fragments", "{fragments}"],
    ["unpack", "{in}", "-d", "{out}/u"],
    ["render", "{in}", "-o", "{out}/r_%d.png", "--dpi", "20", "--fragments", "{fragments}"],
    ["xfa", "export", "{in}", "--xdp", "--fragments", "{fragments}"],
    ["fill", "{in}", "{xfajson}", "-o", "{out}/x.pdf", "--fragments", "{fragments}"],
]

# Fixed inputs ({form}, {plain}, ...) are paths under the fixtures directory.
FIXED = {
    "form": "forms/form.pdf",
    "plain": "sign/unsigned.pdf",
    "signed": "sign/pyhanko-rsa.pdf",
    "cert": "sign/signer-ec.pem",
    "key": "sign/signer-ec.key",
    "ca": "sign/ca.pem",
    "fragments": "xfa",
}

# Each kind: file extension of the mutants and the commands run on them.
KINDS = {
    "pdf": (".pdf", COMMANDS),
    # Ids that most pages have: the first objects and lines.
    "content": (".pdf", [
        ["content", "{in}", "--json"],
        ["content", "{in}", "--page", "2"],
        ["content", "{in}", "--delete", "o0", "-o", "{out}/d.pdf"],
        ["content", "{in}", "--delete", "l0", "-o", "{out}/d.pdf"],
        ["content", "{in}", "--move", "o1,l0", "7", "-5", "-o", "{out}/m.pdf"],
        ["content", "{in}", "--transform", "o0", "0,1,-1,0,600,0", "-o", "{out}/t.pdf"],
        ["content", "{in}", "--set-text", "l0", "Fuzz (é) €", "-o", "{out}/s.pdf"],
        ["content", "{in}", "--set-text", "l1", "x", "--size", "30", "--color", "ff0000", "-o", "{out}/s.pdf"],
    ]),
    "image": (".img", [
        ["convert", "{in}", "-o", "{out}/c.pdf"],
        ["convert", "{in}", "--alpha-off", "--page", "a4", "-o", "{out}/c.pdf"],
        ["stamp", "{plain}", "{in}", "-o", "{out}/s.pdf"],
    ]),
    "data": (".dat", [
        ["fill", "{form}", "{in}", "-o", "{out}/f.pdf"],
        ["fill", "{form}", "{in}", "--flatten", "-o", "{out}/f.pdf"],
    ]),
    "script": (".pdf", [
        ["fill", "{in}", "{xfajson}", "-o", "{out}/x.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.AddRow", "-o", "{out}/c.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.Items.Item[1].Remove", "-o", "{out}/r.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.Remerge", "-o", "{out}/m.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.Send", "-o", "{out}/s.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.Change", "-o", "{out}/t.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.Build", "-o", "{out}/b.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.Import", "--import-data", "{xfaxml}", "-o", "{out}/d.pdf", "--fragments", "{fragments}"],
        ["fill", "{in}", "{xfajson}", "--click", "form1.Export", "--export-data", "{out}/e.xml", "-o", "{out}/e.pdf", "--fragments", "{fragments}"],
        ["xfa", "import", "{in}", "{xfaxml}", "-o", "{out}/i.pdf", "--fragments", "{fragments}"],
        ["fields", "{in}", "--fragments", "{fragments}"],
        ["pdftk", "{in}", "fill_form", "{xfajson}", "output", "{out}/k.pdf", "fragments", "{fragments}"],
        # The editor's copy for PDF.js's XFA layer, with the fragments put in.
        ["@view", "{in}", "{fragments}"],
    ]),
    "xfa": (".pdf", [
        ["render", "{in}", "-o", "{out}/r_%d.png", "--dpi", "5", "--fragments", "{fragments}"],
        ["render", "{in}", "-o", "{out}/n.png", "--dpi", "5", "--pages", "1", "--no-scripts", "--fragments", "{fragments}"],
        ["flatten", "{in}", "-o", "{out}/f.pdf", "--fragments", "{fragments}"],
        ["xfa", "layout", "{in}", "--fragments", "{fragments}"],
    ]),
    "keyfile": (".key", [
        ["sign", "{plain}", "--key", "{in}", "--key-password-env", "PDFTOOLS_FUZZ_KEY_PW", "-o", "{out}/s.pdf"],
        ["sign", "{plain}", "--key", "{in}", "--cert", "{cert}", "--key-password-file", "{pwfile}", "-o", "{out}/s.pdf"],
        ["sign", "{plain}", "--key", "{in}", "-o", "{out}/s.pdf"],
    ]),
    "acrojs": (".pdf", [
        ["fill", "{in}", "{acrojson}", "-o", "{out}/a.pdf"],
        ["fill", "{in}", "{acrojson}", "--flatten", "-o", "{out}/a.pdf"],
        ["fill", "{in}", "{acrojson}", "--answers", '["No", "Ann", null, 2, "Yes", ""]', "-o", "{out}/a.pdf"],
        ["pdftk", "{in}", "fill_form", "{acrojson}", "output", "{out}/p.pdf"],
        ["@events", "{in}"],
    ]),
    "pem": (".pem", [
        ["sign", "{plain}", "--cert", "{in}", "--key", "{key}", "-o", "{out}/s.pdf"],
        ["sign", "{plain}", "--cert", "{cert}", "--key", "{in}", "-o", "{out}/s.pdf"],
        ["sign", "{plain}", "--cert", "{cert}", "--key", "{key}", "--chain", "{in}", "-o", "{out}/s.pdf"],
        ["signatures", "{signed}", "--no-system-trust", "--trust", "{in}"],
    ]),
    "jpx": (".pdf", [
        ["render", "{in}", "-o", "{out}/r.png", "--dpi", "20"],
        ["render", "{in}", "-o", "{out}/r.png", "--dpi", "150"],
    ]),
    "jbig2": (".pdf", [
        ["render", "{in}", "-o", "{out}/r_%d.png", "--dpi", "10"],
    ]),
    "font": (".pdf", [
        ["render", "{in}", "-o", "{out}/r_%d.png", "--dpi", "20"],
        ["text", "{in}"],
        ["content", "{in}", "--json"],
    ]),
    "revocation": (".pdf", [
        ["signatures", "{in}", "--no-system-trust", "--trust", "{ca}"],
        ["signatures", "{in}", "--json"],
    ]),
}

# Signed fixtures that --kind revocation adds a DSS to (their first
# revision): a revoked and a good signer, with time stamps.
DSS_BASES = ["sign/revocation-dss.pdf", "sign/revocation-archival.pdf"]

TOKENS = [b"[", b"]", b"<<", b">>", b"(", b")", b"<", b">", b"/", b" R ", b" 0 R",
          b" obj ", b"endobj", b"stream\n", b"endstream", b"xref\n", b"trailer",
          b"/Prev 0", b"/Length 999999999", b"/W [4 4 4]", b"/Size 8388607",
          b"/N 1000000", b"/First 0", b"/Kids [1 0 R]", b"/Parent 1 0 R",
          b"/Filter /FlateDecode", b"/Filter [/AHx /LZW /RL]", b"/Predictor 15",
          b"/Columns 16777216", b"/Width 65535", b"/Height 65535",
          b"/BitsPerComponent 16", b"/ByteRange [0 1 2 3]", b"-1", b"0",
          b"4294967295", b"9223372036854775807", b"1e308", b"/Type /Page",
          b"/Type /Pages", b"/Subtype /Form", b"/XObject", b"Do", b"BT", b"Tj",
          b"/UF (../x)", b"/F (/tmp/x)", b"\\", b"%", b"\x00", b"\xff"]

# Content stream operators, for --kind content.
CONTENT_TOKENS = [b" q ", b" Q ", b" BT ", b" ET ", b" cm ", b" 1 0 0 1 5 5 cm ", b" 0 0 0 0 0 0 cm ",
                  b" Tm ", b" Td ", b" TD ", b" T* ", b" ' ", b' " ', b" Tj ", b" TJ ", b" [(a) -500 (b)] TJ ",
                  b" /F1 0 Tf ", b" /F9 12 Tf ", b" 3 Tr ", b" 7 Tr ", b" 50 Tz ", b" 0 Tz ", b" 2 Ts ",
                  b" W n ", b" W* n ", b" re f ", b" m l S ", b" h B* ", b" n ", b" /Im1 Do ", b" /Fm1 Do ",
                  b" /Sh1 sh ", b" /P <</MCID 0>> BDC ", b" /Artifact BMC ", b" EMC ", b" /GS0 gs ",
                  b" BI /W 1 /H 1 /CS /G /BPC 8 ID \x00 EI ", b" 0.5 g ", b" 1 0 0 rg ", b" /CS0 cs ",
                  b" /Pattern cs /P0 scn ", b" 0 0 0 1 k "]

# Tokens for the FDF/XFDF/JSON and DER inputs.
DATA_TOKENS = [b"{", b"}", b"[", b"]", b'"', b'":', b"\\u0000", b"\\ud800", b"1e999",
               b"<field name=\"", b"</field>", b"<value>", b"</value>", b"&#0;",
               b"&amp;", b"<!DOCTYPE x [<!ENTITY a \"b\">]>", b"<![CDATA[", b"]]>",
               b"/T (a.b.c)", b"/Kids [", b"/V ", b"\xfe\xff", b"\\", b"\x00"]
DER_TOKENS = [b"\x30\x80", b"\x24\x80", b"\x00\x00", b"\x30\x84\xff\xff\xff\xff",
              b"\x02\x09\x7f\xff\xff\xff\xff\xff\xff\xff\xff", b"\x02\x01\x00",
              b"\x06\x03\x55\x1d\x13", b"\x01\x01\xff", b"\x03\x01\x00", b"\x04\x00",
              b"\xa0\x03\x02\x01\x7f", b"\x17\x0d991231235959Z"]

# GIF blocks, BMP header fields and TIFF entries (tag, type, count) with
# extreme values, for --kind image.
IMAGE_TOKENS = [b"\x21\xf9\x04\x01\x00\x00\x00\x00", b"\x2c\x00\x00\x00\x00\xff\xff\xff\xff\x40",
                b"\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x87", b"\x0c", b"\x3b", b"\xff\x00",
                b"\x28\x00\x00\x00", b"\x7c\x00\x00\x00", b"\x0c\x00\x00\x00", b"\x01\x00\x20\x00\x03\x00\x00\x00",
                b"\x01\x00\x08\x00\x01\x00\x00\x00", b"\x00\x00\x00\xff", b"\x00\x02\xff\xff",
                b"\x03\x01\x03\x00\x01\x00\x00\x00\x05\x00\x00\x00",
                b"\x03\x01\x03\x00\x01\x00\x00\x00\x07\x00\x00\x00",
                b"\x16\x01\x04\x00\x01\x00\x00\x00\x01\x00\x00\x00",
                b"\x42\x01\x03\x00\x01\x00\x00\x00\x10\x00\x00\x00",
                b"\x15\x01\x03\x00\x01\x00\x00\x00\x04\x00\x00\x00",
                b"\x1c\x01\x03\x00\x01\x00\x00\x00\x02\x00\x00\x00",
                b"\x3d\x01\x03\x00\x01\x00\x00\x00\x02\x00\x00\x00",
                b"\x11\x01\x04\x00\xff\xff\x00\x00\x08\x00\x00\x00",
                b"\xff\xff\xff\xff", b"\x7f\xff\xff\xff", b"\x00\x00\x00\x80", b"\x00\x00", b"\x01\x00"]

# Font program pieces, for --kind font: sfnt table tags and cmap subtable
# headers, Type 1 and CFF tokens, extremes.
FONT_TOKENS = [b"cmap", b"glyf", b"loca", b"head", b"hhea", b"hmtx", b"maxp", b"post", b"CFF ", b"OS/2",
               b"\x00\x01\x00\x00", b"OTTO", b"ttcf", b"\x00\x03\x00\x01", b"\x00\x03\x00\x0a",
               b"\x00\x04\x00\x00", b"\x00\x0c\x00\x00", b"\x00\x0d\x00\x00", b"\x00\x06\x00\x00",
               b"\x00\x02\x00\x00", b"\xff\xff", b"\x7f\xff", b"\x80\x00", b"\xff\xff\xff\xff",
               b"\x7f\xff\xff\xff", b"\x00\x00\x00\x00", b"\x00\x01\x00\x00\x00\x00",
               b"/Encoding 256 array", b"dup 255 /a put", b"dup 4294967295 /b put", b"eexec", b"closefile",
               b"/CharStrings 65535 dict", b"/Subrs 65535 array", b" RD ", b" -| ", b" ND ", b" |- ", b" NP ",
               b"/FontMatrix [0 0 0 0 0 0]", b"/FontBBox [-9999999 0 9999999 1e30]", b"/lenIV -1",
               b"\x01\x00\x04\x04", b"\x0c\x1e", b"\x1c\x7f\xff", b"\x1d\x7f\xff\xff\xff",
               b"\x1d\x80\x00\x00\x00", b"\x0e", b"\x0a", b"\x0b", b"\x1e\x1f\xff", b"\x0c\x24", b"\x0c\x25"]

# JPEG 2000 markers (some with plausible lengths), box types and extremes.
JPX_TOKENS = [b"\xff\x4f", b"\xff\x51", b"\xff\x52\x00\x0c", b"\xff\x53\x00\x09", b"\xff\x5c\x00\x05",
              b"\xff\x5d\x00\x06", b"\xff\x5e\x00\x05\x00\x00\x25", b"\xff\x5f\x00\x09", b"\xff\x60\x00\x08",
              b"\xff\x61\x00\x08", b"\xff\x90\x00\x0a", b"\xff\x90\x00\x0a\x00\x00\x00\x00\x00\x00\x00\x01",
              b"\xff\x91\x00\x04", b"\xff\x92", b"\xff\x93", b"\xff\xd9", b"\xff\xff\xff\xff", b"\x00\x00\x00\x00",
              b"\x7f\xff", b"\x80\x00\x00\x00", b"\x0f", b"\x20", b"\x21", b"\x3f", b"\x00\x00\x00\x01jp2c",
              b"\x00\x00\x00\x00jp2c", b"pclr", b"cmap", b"cdef", b"colr\x01\x00\x00\x00\x00\x00\x12", b"colr\x02\x00\x00",
              # HTJ2K: CAP with Part 15 bits, CPF, code-block styles with
              # the HT bits.
              b"\xff\x50\x00\x08\x00\x02\x00\x00\x00\x20", b"\xff\x59\x00\x04\x00\x00", b"\x40", b"\xc0", b"\x48",
              # Part 2: DCO, VMS, DFS, ADS, MCT, MCC, NLT, MCO, CBD, ATK, QPD,
              # QPC; Rsiz and COD values that select Part 2 features.
              b"\xff\x70\x00\x05\x00\x80", b"\xff\x71\x00\x07", b"\xff\x72\x00\x07\x00\x01\x00\x03\x60",
              b"\xff\x73\x00\x06\x01\x01\xc0", b"\xff\x74\x00\x0a\x00\x00\x01\x00", b"\xff\x75\x00\x0e",
              b"\xff\x76\x00\x07\xff\xff\x07\x03", b"\xff\x77\x00\x05\x01\x01", b"\xff\x78\x00\x09\x00\x03\x07\x07\x07",
              b"\xff\x79\x00\x0b\x00\x02\x02", b"\xff\x5a\x00\x05", b"\xff\x5b\x00\x06", b"\x83\xff", b"\x81", b"\x82",
              b"\x02\x00\x00\x00\x02",
              # JPX boxes.
              b"ftbl", b"flst", b"cref", b"jpch", b"jplh", b"cgrp", b"opct\x02\x03", b"creg", b"rreq", b"comp", b"inst",
              b"colr\x05\x00\x00\x00\x01\x00\x0d\x00\x01\x80", b"colr\x01\x05\x00\x00\x00\x00\x0e",
              # Colour specifications: precedence and approximation, vendor
              # colour, the enumerated spaces jpxcolour.zig converts (CIEJab,
              # e-sYCC, scRGB, CIELab with an EP field and a colour
              # temperature), and H.273 primaries, transfers and matrices
              # (ICtCp with PQ and HLG, constant luminance, Y'D'zD'x, IPT,
              # YCgCo-R, reserved values).
              b"colr\x01\x7f\x04", b"colr\x04\x00\x01", b"colr\x01\x00\x00\x00\x00\x00\x13",
              b"colr\x01\x00\x00\x00\x00\x00\x18", b"colr\x01\x00\x00\x00\x00\x00\x19",
              b"colr\x01\x00\x00\x00\x00\x00\x1a", b"colr\x01\x00\x00\x00\x00\x00\x09",
              b"\x00\x00\x00\x0e\x00\x00\x00\x64\x00\x00\x00\x00\x00\x00\x00\xc8\x00\x00\x08\x00CT\x13\x88",
              b"colr\x05\x00\x00\x00\x09\x00\x10\x00\x0e\x80", b"colr\x05\x00\x00\x00\x09\x00\x12\x00\x0e\x00",
              b"colr\x05\x00\x00\x00\x09\x00\x0e\x00\x0a\x00", b"colr\x05\x00\x00\x00\x0a\x00\x10\x00\x0b\x80",
              b"colr\x05\x00\x00\x00\x09\x00\x10\x00\x0f\x80", b"colr\x05\x00\x00\x00\x01\x00\x0d\x00\x10\x80",
              b"colr\x05\x00\x00\x00\x03\x00\x03\x00\x03\x80", b"\x00\x16", b"\x00\x11",
              # Block coder extensions: Scod with SXcod, CAP with Ccap2.
              b"\x20", b"\x21", b"\x00\x03", b"\xff\x50\x00\x08\x40\x00\x00\x00\x80\x00"]

# Image dictionary entries for --kind jpx.
JPX_DICTS = [b"", b"/SMaskInData 1", b"/SMaskInData 2", b"/ColorSpace /DeviceRGB", b"/ColorSpace /DeviceCMYK",
             b"/ColorSpace /DeviceGray /Decode [1 0]", b"/ColorSpace [/Indexed /DeviceRGB 1 <000000FFFFFF>]",
             b"/Mask [0 10 0 10 0 10]", b"/SMaskInData 1 /SMask 6 0 R"]

# JBIG2 segment fragments: headers of each segment type, region and page
# fields, huge sizes, and the end marker of a region of unknown length;
# a generic region with the extended template (EXTTEMPLATE, 12 AT
# pixels), region information of a coloured region (COLEXTFLAG), page
# flags of a page with coloured regions, a colour palette and a profiles
# segment.
JBIG2_TOKENS = [b"\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13", b"\x00\x00\x00\x01\x26\x00\x01\xff\xff\xff\xff",
                b"\x00\x00\x00\x02\x00\x21\x01\x01", b"\x00\x00\x00\x03\x06\xe0\x00\x00\x00\x05\x01\x02\x03\x04\x05",
                b"\x00\x00\x00\x04\x10\x00\x01", b"\x00\x00\x00\x05\x16\x20\x04\x01", b"\x00\x00\x00\x06\x2a\x20\x05\x01",
                b"\x00\x00\x00\x07\x35\x00\x01", b"\x00\x00\x00\x08\x32\x00\x01\x00\x00\x00\x04",
                b"\xff\xac", b"\xff\xff\xff\xff", b"\x7f\xff\xff\xff", b"\x80\x00\x00\x00", b"\x00\x00\x00\x00",
                b"\x00\x01\x00\x00", b"\x00\x00\x10\x00", b"\xff", b"\x00", b"\x01", b"\x80", b"\x7f",
                b"\x00\x00\x00\x09\x26\x00\x01\x00\x00\x00\x2a" + b"\x00\x00\x00\x10" * 2 + b"\x00" * 8 + b"\x00\x18"
                + b"\xfe\x00\x00\xfe\xfe\xff\xff\xfe\x01\xfe\x02\xff\xfd\x00\xfc\x00\x02\xfe\x03\xff\xfe\xfe\xfd\xff",
                b"\x80\x00\xff\x00\x80\x81\x7f\xff\x00\x80", b"\x00\x00\x00\x10" * 2 + b"\x00" * 8 + b"\x0c",
                b"\x00\x00\x00\x00\x00\x00\x00\x20", b"\x84", b"\x80\x00\x00", b"\x18", b"\x10",
                b"\x00\x00\x00\x0a\x36\x00\x01\x00\x00\x00\x0a\x02\x03\x01\x00\x00\x00\x01\xcc\x00\x00",
                b"\x00\x00\x00\x0b\x34\x00\x01\x00\x00\x00\x08\x00\x00\x00\x01\x00\x00\x00\x08"]

# Script text: FormCalc and JavaScript (XML-escaped, as in the template).
SCRIPT_TOKENS = [b"while (1) do endwhile", b"for (;;) {}", b"function f(n) { return f(n + 1) } f(0);",
                 b"func F(x) do F(x) endfunc F(1)", b"Eval(\"1\")", b"eval(\"1\")", b"Get(\"x\")",
                 b"xfa.resolveNode(\"", b"xfa.resolveNodes(\"..*\")", b"$record.", b"$form.", b"!", b"..",
                 b"[*]", b"[-1]", b"[999999999]", b".#field", b".parent", b".rawValue = ", b"$ = ",
                 b"this.rawValue", b".formattedValue", b"_Item.", b".nodes.item(", b".instanceManager.count",
                 b"xfa.host.messageBox(", b"util.printd(\"", b"util.printx(\"", b"new Date(", b"Date()",
                 b"Num2Date(", b"Format(\"", b"Parse(\"", b"WordNum(", b"Sum(", b"Round(", b"Concat(",
                 b"/(a*)*b/.test(\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\")", b"new Array(4294967295)",
                 b"var s = \"x\"; while (1) s += s;", b"Array(1e6).join(\"x\")", b"try {", b"} catch (e) {}",
                 b"throw ", b"switch (1) { case 1: }", b"&lt;", b"&gt;", b"&amp;&amp;", b"||", b"&quot;",
                 b"1e308", b"-0", b"NaN", b"null", b"undefined", b"Infinity", b"\\u", b"\"", b"'", b"(", b")",
                 b"{", b"}", b";", b"\n", b"then", b"endif", b"do", b"endfor", b"foreach", b"in", b"step",
                 b"_Item.addInstance(1);", b"_Item.removeInstance(0);", b"_Item.setInstances(9999);",
                 b"_Item.moveInstance(0, 5);", b"_Item.insertInstance(0, 0);", b"_Item.count = -1;",
                 b"_Item.occur.max = 0;", b"_Item.occur.min = 99;", b"while (1) _Item.addInstance();",
                 b'<occur min="36000" max="-1"/>',
                 b"this.parent.instanceManager.removeInstance(this.parent.index);", b"Items._Item.addInstance(true)",
                 b"xfa.event.change = ", b"xfa.event.selStart = -5;", b"xfa.event.selEnd = 1e9;",
                 b"xfa.event.newText", b"xfa.event.prevText", b"xfa.event.cancelAction = true;",
                 b"this.execEvent(\"click\");", b"this.execEvent(\"enter\");", b"xfa.form.execInitialize();",
                 b"xfa.form.recalculate(1);", b"xfa.host.resetData();", b"this.addItem(\"x\", \"y\");",
                 b"this.clearItems();", b"this.setItems(\"a,b,c\", 2);", b"this.selectedIndex = 7;",
                 b"this.border.fill.color.value = ", b"this.caption.value.text.value = ", b"this.presence = \"hidden\";",
                 b"Eval(\"Eval(\\\"1\\\")\")", b"Eval(", b"$event.change", b"xfa.form.remerge();",
                 b"while (1) xfa.form.remerge();", b"xfa.host.importData();", b"xfa.host.exportData(\"x\", 0);",
                 b"xfa.host.print(1, \"0\", \"0\", 0, 1, 0, 0, 0);", b"xfa.host.gotoURL(\"http://x\");",
                 # The data DOM.
                 b"xfa.datasets.data.nodes.item(0).nodes.append(xfa.datasets.createNode(\"dataGroup\", \"g\"));",
                 b"var r = xfa.datasets.data.nodes.item(0); r.nodes.append(r);", b"xfa.datasets.createNode(\"dataValue\", \"a b\")",
                 b"var r = xfa.datasets.data.nodes.item(0); r.nodes.insert(xfa.datasets.createNode(\"dataValue\", \"v\"), r.nodes.item(0));",
                 b"xfa.datasets.data.nodes.item(0).loadXML(\"&lt;a x=\\\"1\\\"&gt;&lt;b/&gt;&lt;/a&gt;\", false, true);",
                 b"while (1) xfa.datasets.data.nodes.item(0).loadXML(\"&lt;a&gt;&lt;b&gt;1&lt;/b&gt;&lt;/a&gt;\");",
                 b"xfa.datasets.loadXML(\"&lt;xfa:data&gt;&lt;form1/&gt;&lt;/xfa:data&gt;\", true, true);",
                 b"xfa.datasets.saveXML(\"pretty\")", b"xfa.datasets.data.nodes.item(0).clone(true)",
                 b"var r = xfa.datasets.data.nodes.item(0); r.nodes.remove(r.nodes.item(0));",
                 b"xfa.datasets.resolveNodes(\"data..*\").length", b"xfa.datasets.data.nodes.item(0).setAttribute(\"1\", \"a\");",
                 b"xfa.datasets.data.nodes.item(0).isNull = 1;", b"xfa.datasets.data.nodes.item(0).name = \"n\";",
                 b"while (1) { var c = xfa.datasets.data.nodes.item(0).clone(true); xfa.datasets.data.nodes.item(0).nodes.append(c); }"]

# Template and form packet pieces, for --kind script: prototypes (also in
# fragment files, under the fixtures or refused), the saved form state,
# data attributes.
XDP_TOKENS = [b' use="#TextBase"', b' usehref="#TextBase"', b' usehref=".#som($template.form1.#proto.Address)"',
              b' use="$template.form1.#proto.Address"', b' use="#Big"', b' usehref="lib.xdp#x"', b' id="TextBase"',
              b' usehref="fragments/lib.xdp#TextBase"', b' usehref="fragments/lib.xdp#som($template.#subform.Address)"',
              b' usehref="fragments/parts/contact.xdp#ContactId"', b' usehref="fragments/../fragments/lib.xdp#Address"',
              b' usehref="fragments/missing.xdp#x"', b' usehref="fragments.pdf#x"', b' usehref="../x.xdp#a"',
              b' usehref="%2e%2e/x.xdp#a"', b' usehref="http://127.0.0.1/x.xdp#a"', b' usehref="/etc/hosts#x"',
              b' usehref="C:\\x.xdp#y"', b' usehref="\\\\host\\share\\x.xdp#y"', b' usehref="fragments/lib.xdp"',
              b'<proto><field id="L1" use="#L2"/><field id="L2" use="#L1"/><subform id="S" use="#S"><field/></subform></proto>',
              b' restoreState="auto"', b' presence="hidden"', b' access="readOnly"',
              b'<form xmlns="http://www.xfa.org/schema/xfa-form/2.8/"><subform name="form1"><field name="Note" presence="invisible">'
              b'<value><text>x</text></value><items><text>a</text></items><caption><value><text>C</text></value></caption></field>'
              b'<subform name="Rows"><instanceManager name="_Row"/><subform name="Row" w="1in"/></subform></subform></form>',
              b'<form checksum="AAAAAAAAAAAAAAAAAAAAAAAAAAA=" xmlns="http://www.xfa.org/schema/xfa-form/3.3/">'
              b'<subform name="form1"><field name="Note" presence="hidden"/></subform></form>',
              b'<![CDATA[it\'s <x> & "y"]]>',
              b'<bind match="dataRef" ref="$.id"/>', b'<bind match="global"/>', b' id="a1" Level="x"',
              # Merge modes, data descriptions and null data.
              b' mergeMode="matchTemplate"', b' mergeMode="consumeData"', b'<bind match="dataRef" ref="$.section[*]"/>',
              b'<dd:dataDescription xmlns:dd="http://ns.adobe.com/data-description/" name="form1"><form1 dd:nullType="xsi">'
              b'<a dd:reqAttrs="x y:z" dd:nullType="exclude"/><dd:group dd:model="choice"><b/><dd:group><c/></dd:group></dd:group>'
              b'<d xmlns="urn:x" dd:model="unordered"><e/></d></form1></dd:dataDescription>',
              b' xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:nil="true"', b' dd:nullType="exclude"']

# Event activities, for --kind script.
ACTIVITIES = [b"click", b"change", b"enter", b"exit", b"full", b"initialize", b"indexChange", b"preSave",
              b"postSave", b"docReady", b"ready", b"mouseDown", b"preOpen", b"validationState", b"calculate", b"x",
              b"preSubmit", b"postSubmit", b"preExecute", b"postExecute", b"prePrint", b"preSign", b"docClose"]
ACTIVITY_RE = re.compile(rb'activity="[^"]*"')

# JavaScript only: the corners of ES5.1 and the ES2015 syntax the
# interpreter has (XML-escaped too).
JS_TOKENS = [b"get x() { return this.x; }", b"set x(v) { this.x = v; }", b"Object.defineProperty(this, \"x\", { get: function () { return x; } });",
             b"Object.freeze(", b"Object.create(null)", b"Object.getOwnPropertyNames(this)", b"Object.keys(",
             b"with (this) {", b"with ({ rawValue: 1 }) ", b"\"use strict\";", b"'use strict'; ", b"eval(", b"(0, eval)(",
             b"new Function(\"a\", \"return a\")", b"Function(\"return this\")()", b"arguments.callee", b"arguments[0] = ",
             b"JSON.parse(\"[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]\")", b"JSON.stringify(this)", b"JSON.stringify({}, null, 9)",
             b"JSON.parse(\"{\\\"a\\\":1}\", function (k, v) { return v; })", b"/(?=(a+))a*b\\1/", b"/(a|ab)(c|bcd)(d*)/",
             b"/^(\\w+\\s?)*$/.test(\"aaaaaaaaaaaaaaaaaaaaaaaaaaaa!\")", b"/[^]*?x/i", b"/\\u{1}/", b"/(?:a{2,3}){1000}/",
             b"new RegExp(\"(\" + \"a|\".repeat(9) + \")*\")", b"\"ab\".replace(/(?:)/g, \"$&$`$'\")", b"\"x\".split(/(?:)/)",
             b"=> ", b"(a, b = a) => a + b", b"(...r) => r", b"`${", b"}`", b"String.raw`x\\u`", b"tag`a${1}b`",
             b"let ", b"const ", b"{ let x = x; }", b"for (const c of \"\\ud83d\\ude00x\") ", b"for (let i = 0; i &lt; 3; i++) ",
             b"var [a, , ...b] = ", b"var { a, b: [c = 1] = [] } = ", b"[a, b] = [b, a];", b"...", b"{ a, b }",
             b"Math.max(...[1, 2], 3, ...\"45\", 6)", b"new Array(...[1], 2, ...[])", b"[...\"ab\", 1, ...[2]]",
             b"{ [\"k\" + 1]: 1, m() { return super; } }", b"label: for (;;) { break label; }", b"debugger;",
             b"typeof ", b"delete ", b" in ", b" instanceof ", b"void 0", b"**", b"0x7fffffff", b"0b101", b"0o17", b"010",
             b"\\ud800", b"\\u2028", b"\"\\u0000\"", b"Array.prototype.concat.apply([], Array(9999))",
             b"[].concat.apply([], new Array(65536))", b"Function.prototype.apply.call(Math.max, null, Array(1e5))",
             b"Date.parse(\"+275760-09-13T00:00:00Z\")", b"new Date(8.64e15 + 1).toISOString()", b"(1e21).toFixed(100)",
             b"(0.000001).toPrecision(100)", b"(-0).toString(36)", b"Number.MAX_SAFE_INTEGER", b"\"\\u03a3\".toLowerCase()",
             b"util.printf(\"%,0.100f\", 1e300)", b"console.println(", b"app.alert(", b"globalThis",
             b"/[\\u{1F600}-\\u{1F64F}]+/giu", b"/(?:)/uy", b"/\\u{110000}/u", b"/(.+)\\1/iu.exec(\"\\u212a\\u212ak\")",
             b"[1, , 3].entries()", b"for (var [k, v] of [1, 2].entries()) ", b"var i = [].keys(); i.next(); i.next()",
             b"\"o\\u0308\".localeCompare(\"\\u00f6\")", b"var a = []; a[4294967294] = 1; a.length",
             b"function* ", b"yield ", b"yield* ", b"function* g() { yield 1; yield* [2, 3]; return 4; } ",
             b"{ *m() { yield this; } }", b"[...(function* () { yield 1; yield 2; })()]",
             b"var g = (function* () { try { yield 1; } finally { yield 2; } })(); g.next(); g.return(5); g.next();",
             b"g.throw(new Error(\"x\"))", b"for (var v of (function* () { while (1) yield; })()) ",
             b"Object.getPrototypeOf(function* () {}).constructor(\"a\", \"yield a\")(1).next()",
             b"var gs = []; for (var i = 0; i < 1e5; i++) { var q = (function* () { yield i; })(); q.next(); gs.push(q); }",
             b"function* r() { yield* r(); } r().next();", b"(function* () { var x = yield; yield x; })()",
             b"var [p = yield, ...q] = ", b"switch (yield) { case yield: }",
             # Collections and promises
             b"new Map([[1, 2], [NaN, 3]])", b"new Set([1, 1, -0, 0])", b"new WeakMap([[{}, 1]])", b"new WeakSet([{}])",
             b".set(NaN, 1)", b".delete(-0)", b".forEach(function (v, k, m) { m.delete(k); m.set(k + 1, v); })",
             b"for (var [k, v] of new Map([[1, 2]])) ", b"[...new Set('abc').entries()]", b"Map.prototype.get.call(new Set(), 1)",
             b"var m = new Map(); for (var i = 0; i < 1e5; i++) m.set(i, i);",
             b"Promise.resolve(1).then(function (v) { return v + 1; })", b"new Promise(function (res, rej) { rej(1); }).catch(String)",
             b"Promise.all([1, Promise.resolve(2), { then: function (r) { r(3); } }])", b"Promise.race([])",
             b"(function f() { Promise.resolve().then(f); })();", b"Promise.resolve({ get then() { throw 1; } })",
             b"Promise.prototype.then.call(Object.create(Promise.prototype))", b"new Promise(function (r) { r(r); })",
             # Classes, symbols, Proxy and Reflect
             b"class ", b" extends ", b"super(", b"super.", b"new.target", b"static ", b"constructor() { super(); } ",
             b"class A { constructor(x) { this.x = x; } get y() { return this.x; } static of() { return new this(1); } } ",
             b"class B extends A { constructor() { super(2); return super.y; } m() { return super.m(); } } ",
             b"class L extends Array {} new L(3).map(String)", b"class E extends Error {} new E(\"e\").stack",
             b"class C extends null { constructor() { return Object.create(C.prototype); } } ", b"(class { [yield]() {} })",
             b"var o = { __proto__: { m() { return 1; } }, m() { return super.m() + 1; } };",
             b"function F() { return new.target; } Reflect.construct(F, [], Array)",
             b"Symbol(", b"Symbol.for(\"k\")", b"Symbol.iterator", b"[Symbol.iterator]() { return this; } ", b"Symbol.toPrimitive",
             b"{ [Symbol.toPrimitive](h) { return h; } }", b"{ [Symbol.toStringTag]: \"T\" }", b"Symbol.hasInstance",
             b"Object.getOwnPropertySymbols(", b"Object.assign({}, ", b"Object.setPrototypeOf(", b"Object.is(-0, 0)",
             b"new Proxy({}, {})", b"new Proxy(function () {}, { apply: function (t, h, a) { return a; } })",
             b"new Proxy({}, { get: function (t, k, r) { return r; } })", b"new Proxy([], { ownKeys: function () { return [\"a\", \"a\"]; } })",
             b"var r = Proxy.revocable({}, {}); r.revoke(); r.proxy", b"Object.preventExtensions(new Proxy({}, { preventExtensions: function () { return true; } }))",
             b"var p = {}; for (var i = 0; i < 1e5; i++) p = new Proxy(p, {}); p.x",
             b"Object.setPrototypeOf(Object.prototype, new Proxy({}, {}))",
             b"Reflect.ownKeys(", b"Reflect.apply(", b"Reflect.construct(", b"Reflect.get(", b"Reflect.set(", b"Reflect.defineProperty(",
             b"Reflect.getPrototypeOf(", b"Reflect.setPrototypeOf({}, null)", b"Reflect.has(", b"Reflect.deleteProperty(",
             # Binary data: ArrayBuffer, typed arrays and DataView.
             b"new ArrayBuffer(1e9)", b"new ArrayBuffer(-1)", b"new Uint8Array(1e8)", b"new Float64Array(2 ** 32)",
             b"var ab = new ArrayBuffer(16), u8 = new Uint8Array(ab), f64 = new Float64Array(ab), dv = new DataView(ab, 4);",
             b"new Int16Array(new ArrayBuffer(7), 1)", b"new Uint32Array(new ArrayBuffer(8), 4, 9)",
             b"new Uint8ClampedArray([300, -1, 1.5, NaN])", b"Int8Array.from({ length: 1e6 }, function (x, i) { return i; })",
             b"Float32Array.of(1, 2, 3).map(Math.sqrt)", b"new Int32Array([3, 1, 2]).sort(function (a, b) { throw a; })",
             b"u8.set([1, 2, 3], 14)", b"u8.set(f64, -1)", b"u8.subarray(-2, 1e9)", b"u8.copyWithin(1, 0)",
             b"u8.fill({ valueOf: function () { return 7; } }, -3)", b"u8['-0'] = 1; u8['1.5'] = 2; u8[1e10] = 3;",
             b"Object.defineProperty(u8, '0', { value: 1, writable: false })", b"delete u8[0]",
             b"dv.setFloat64(0, Math.PI, true); dv.getUint32(4)", b"dv.getInt32(1e9)", b"dv.setBigInt64",
             b"ab.slice(-4, 1e9)", b"Object.getPrototypeOf(Int8Array).prototype.values.call(u8)",
             b"for (var e of new Uint16Array(1e5)) ", b"[...new Float64Array(8)]",
             b"Object.setPrototypeOf(o, u8); o[0] = 9; o[100] = 9;",
             b"new Uint8Array({ length: 1e9 })", b"new Uint8Array({ [Symbol.iterator]: function* () { yield 1; yield 2; } })"]

JS_TOKENS += [b"Array.from(", b"Array.of(1, 2)", b".find(function (x) { return x; })", b".findIndex(", b".fill(0, 1)",
              b".copyWithin(0, 1)", b"Math.hypot(", b"Math.imul(", b"Math.fround(", b"Math.clz32(", b"Math.cbrt(",
              b"Number.isSafeInteger(", b".normalize('NFKC')", b".normalize('NFD')", b"'\\ufdfa'.normalize('NFKD')",
              b"/(a)|b/gy", b"[Symbol.match]", b"[Symbol.replace]", b"[Symbol.split]", b"[Symbol.search]",
              b"RegExp.prototype[Symbol.split].call(", b"Object.defineProperty(RegExp, Symbol.species, { value: ",
              b"'aaaa'.replace(/a/g, '$`$&$\\'$1')", b"'abc'.split(/(?:)/u)"]

# AcroForm JavaScript: Acrobat's objects and the AForm functions.
ACROJS_TOKENS = [b'this.getField("total")', b'this.getField("qty1").value', b'this.getField("a.0")', b"event.value = ",
                 b"event.value", b"event.rc = false;", b"event.change", b"event.willCommit", b"event.target.",
                 b"event.source.", b".value = ", b".valueAsString", b'.setItems([["One", "1"], "Two", [3]])',
                 b".currentValueIndices = [0, 1];", b".checkThisBox(0, true);", b".textColor = color.red;",
                 b".display = display.hidden;", b".textSize = 1e9;", b'.fillColor = ["CMYK", 2, -1];',
                 b'.setAction("Calculate", "event.value = 1");', b'.setAction("MouseUp", "x()");',
                 b'this.addScript("s", "app.alert(1)");', b'this.info.title = "x";', b"this.calculateNow();",
                 b'this.resetForm(["qty1"]);', b"this.resetForm();", b"this.calculate = false;",
                 b'this.submitForm({cURL: "http://x"});', b'app.launchURL("http://x");', b"this.print();",
                 b'app.alert("m", 1, 2);', b'app.response("q");', b'app.setTimeOut("f()", 1);',
                 b'util.printf("%,0.2f|%x|%s", ', b'util.printd("dd mmmm yyyy", ', b'util.printx("(999) 999-9999", ',
                 b'util.scand("mm/dd/yyyy", ', b'AFNumber_Format(2, 0, 3, 0, "$", true);',
                 b'AFNumber_Keystroke(2, 1, 0, 0, "EUR", false);', b"AFPercent_Format(1e9, 0);",
                 b'AFDate_FormatEx("dd mmm yyyy HH:MM");', b'AFDate_KeystrokeEx("yyyy-mm-dd");', b"AFTime_Format(3);",
                 b"AFSpecial_Format(3);", b'AFSpecial_KeystrokeEx("999-AAA-OOO");',
                 b'AFSimple_Calculate("AVG", ["qty1", "qty2", "nope"]);', b"AFRange_Validate(true, -1, false, 0);",
                 b'AFParseDateEx("31 feb", "dd mmm")', b"AFMakeNumber(", b"AFMergeChange(event)",
                 b'color.convert(["RGB", 1, 0, 0], "CMYK")', b"this.getNthFieldName(-1)", b"this.numFields",
                 b"function f(n) { return f(n + 1) } f(0);", b"for (;;) {}", b"while (1) this.getField(\"a\").value += \"xx\";",
                 b"new Array(4294967295)", b"var s = \"x\"; while (1) s += s;", b"try {", b"} catch (e) {}",
                 b"throw ", b"\\\\", b"\\)", b"\\(", b"\\n", b"null", b"undefined", b"NaN", b"1e308", b"-0", b";", b"{", b"}"]

# ES2015 objects kept in the scripts' variables, for undo and redo to save
# and put back (generators stopped inside their bodies, collections,
# pending promises and their jobs, proxies, binary data, classes).
ACROJS_TOKENS += [b"var gen = (function* () { var i = 0; for (;;) { try { yield i++; } finally { i += 10; } } })(); gen.next();",
                  b"gen.next();", b"gen.return(1);", b"var spread = (function* () { yield* [1, 2, 3]; })(); spread.next();",
                  b"var keep = new Map([[Symbol.for('k'), new Set([1, 2])]]); keep.set({}, new WeakMap([[keep, 1]]));",
                  b"var walk = keep.entries(); walk.next(); keep.delete(Symbol.for('k'));",
                  b"var pend; var prom = new Promise(function (r) { pend = r; }); prom.then(function (v) { event.value = v; });",
                  b"pend(1);", b"Promise.all([prom, 2]).then(function (v) { app.alert(v); });",
                  b"var prox = Proxy.revocable({}, {}); var held = prox.proxy; prox.revoke();",
                  b"var bytes = new Uint8Array(new ArrayBuffer(8), 2); bytes[0] = 9; var view = new DataView(bytes.buffer);",
                  b"class Kept extends Array { *[Symbol.iterator]() { yield super.length; } } var kept = new Kept(3);",
                  b"var sym = Symbol('s'); this[sym] = sym;"]

# Form data filled into AcroForm JavaScript mutants (the fixtures' fields).
ACRO_JSON = (b'{"qty1": "3", "price1": "12.5", "qty2": "-2", "price2": "1,000.25", "date": "2/29/2024", '
             b'"longdate": "5 March 2024", "time": "14:30", "zip": "12345", "zip4": "123456789", "phone": "5551234567", '
             b'"ssn": "123-45-6789", "rate": "0.075", "balance": "-1234.5", "age": "130", "code": "abc", '
             b'"email": "x@y", "agree": true, "a": "5", "qty": "3", "price": "2.5", "name": "Ann"}')

# Events sent to the editor's server for --kind acrojs: for each field (the
# first 12), then for each page (the first 3), then for the document.
FIELD_EVENTS = ["Focus", "Keystroke", "MouseEnter", "MouseDown", "MouseUp", "MouseExit", "Blur"]
DOC_EVENTS = ["WillSave", "DidSave", "WillPrint", "DidPrint", "WillClose"]
KEYS = ["a", "1", "-", "12.5", ".", "x\u00e9", "", "0123456789" * 30]
ANSWERS = [[], [4], ["Ann"], ["Ann", 4], [None, 3], [1, 1, 1, 2]]

NUM_RE = re.compile(rb"\d+")
SCRIPT_RE = re.compile(rb"(<script[^>]*>)(.*?)(</script>)", re.S)
JS_IDENT_RE = re.compile(rb"[A-Za-z_$][\w$]*")
JS_NUMBERS = [b"0", b"-0", b"1", b"-1", b"0.1", b"1e21", b"1e-7", b"4294967295", b"4294967296", b"2147483648",
              b"9007199254740993", b"1.7976931348623157e308", b"5e-324", b"NaN", b"Infinity", b"0x10", b"1e6"]


def js_string(body):
    """`body` (XML-escaped JavaScript) as a JavaScript string literal."""
    body = body.replace(b"\\", b"\\\\").replace(b'"', b'\\"').replace(b"\n", b"\\n").replace(b"\r", b"\\r")
    return b'"' + body.replace(b"&quot;", b"\\x22").replace(b"&apos;", b"\\x27") + b'"'


def mutate_js(rng, body):
    """A JavaScript-aware mutation of one script's text."""
    op = rng.randrange(8)
    if op == 0:  # run it through eval, the Function constructor, with, strict code, an arrow ...
        wrap = rng.choice([b"eval(%s)", b"(0, eval)(%s)", b"new Function(%s)()", b"Function(\"a\", %s)(1)"])
        if rng.randrange(2):
            return wrap % js_string(body)
        return rng.choice([b"with (this) { %s }", b"\"use strict\"; %s", b"(() => { %s })()",
                           b"try { %s } catch (e) { e.message }", b"for (const i of [1, 2]) { %s }",
                           b"JSON.parse(JSON.stringify((function () { return %s; })()))",
                           b"Object.defineProperty(this, \"rawValue\", { get: function () { return %s; } }); rawValue"]) % body
    if op == 1:  # a token of the newer syntax
        pos = rng.randrange(len(body) + 1)
        return body[:pos] + rng.choice(JS_TOKENS) + body[pos:]
    lines = body.split(b"\n")
    if op == 2 and len(lines) > 1:  # repeat or drop a line
        i = rng.randrange(len(lines))
        if rng.randrange(2):
            lines.insert(i, lines[i])
        else:
            del lines[i]
        return b"\n".join(lines)
    idents = JS_IDENT_RE.findall(body)
    if op == 3 and len(idents) > 1:  # one identifier for another
        a, b = rng.choice(idents), rng.choice(idents)
        return body.replace(a, b, 1)
    nums = list(NUM_RE.finditer(body))
    if op == 4 and nums:  # an awkward number
        m = rng.choice(nums)
        return body[:m.start()] + rng.choice(JS_NUMBERS) + body[m.end():]
    if op == 5:  # nest deeply
        n = rng.choice((10, 100, 300, 1000))
        return rng.choice([b"(" * n + b"1" + b")" * n, b"[" * n + b"]" * n, b"{" * n + b"}" * n,
                           b"function f() {" * min(n, 300) + b"}" * min(n, 300), b"-" * n + b"1",
                           b"`${" * min(n, 300) + b"1" + b"}`" * min(n, 300)])
    if op == 6:  # a long string or array
        return body + rng.choice([b"; var s = \"x\"; for (var i = 0; i &lt; 40; i++) s += s;",
                                  b"; var a = []; a[4294967294] = 1; a.join();",
                                  b"; JSON.stringify(Array(100000).fill ? 1 : Array(100000).join(\"[\"))"])
    return body + b"\n" + rng.choice(JS_TOKENS)

# Layout attributes and their values, and elements, for --kind xfa.
LAYOUT_ATTR_RE = re.compile(rb'\b(w|h|x|y|minW|minH|maxW|maxH|columnWidths|colSpan|layout|anchorType|presence|placement|'
                            rb'reserve|size|thickness|radius|startAngle|sweepAngle|targetType|target|startNew|min|max|initial|'
                            rb'hAlign|vAlign|lineHeight|textIndent|spaceAbove|topInset|leftInset|multiLine|short|long|'
                            rb'orientation|relation|pagePosition|oddOrEven|intact|next|previous|typeface|aspect|'
                            rb'numberOfCells|maxChars|type|moduleWidth|moduleHeight|dataRowCount|dataColumnCount|'
                            rb'errorCorrectionLevel|textLocation|checksum|wideNarrowRatio|startChar|endChar|upsMode|rate|href|'
                            rb'contentType|letterSpacing|baselineShift|fontHorizontalScale|fontVerticalScale|kerningMode|'
                            rb'underline|lineThrough|overline|radixOffset|tabDefault|tabStops|weight|posture|style|'
                            rb'rotate|orphans|widows|leader|trailer|bookendLeader|bookendTrailer|overflowLeader|overflowTrailer|'
                            rb'blankOrNotBlank|break)="[^"]*"')
LAYOUT_VALUES = [b"0", b"-1", b"1", b"2", b"1in", b"-5in", b"1e9in", b"99999in", b"0.0001mm", b"nan", b"inf", b"",
                 b"tb", b"lr-tb", b"rl-tb", b"table", b"row", b"rl-row", b"position", b"middleCenter", b"bottomRight",
                 b"hidden", b"invisible", b"inactive", b"pageArea", b"contentArea", b"pageOdd", b"#Page1", b"Page1",
                 b"1in 2in -1", b"-1 -1 -1", b"0 0 0 0 0", b"duplexPaginated", b"simplexPaginated", b"rest", b"even",
                 b"landscape", b"Times New Roman Bold", b"ZapfDingbats", b"bottom", b"inline",
                 b"justify", b"justifyAll", b"radix", b"QRCode", b"pdf417", b"dataMatrix", b"code128C", b"ean13",
                 b"upcE", b"codabar", b"code3Of9extended", b"aztec", b"code49", b"maxicode", b"upsMaxicode",
                 b"rss14Expanded", b"rss14StackedOmni", b"rfid", b"usCarrier", b"secureSymbol", b"toEdge", b"toCenter", b"crossHatch",
                 b"belowEmbedded", b"aboveEmbedded", b"none", b"1mod10", b"3:1", b"99:0", b"bold", b"italic",
                 b"data:image/png;base64,iVBORw0KGgo=", b"data:,%zz%", b"../x.png", b"/etc/passwd", b"C:x.png",
                 b"http://127.0.0.1/x.png", b"image/gif", b"left 1in center 2in decimal 3in", b"-1in 1e9in",
                 b"font-size:9999pt;letter-spacing:-9in;margin-left:9in;text-indent:-9in;line-height:-1pt;tab-stops:right 1in",
                 b"vertical-align:-99pt;text-decoration:underline line-through;color:#zzz",
                 b"90", b"-90", b"270", b"45", b"3600", b"#OrdersHead", b"#Head #Foot nothing", b"Head", b"Table.Head[0]",
                 b"$template.form1.#subform[0]", b"#form1", b"pageEven", b"first", b"last", b"only", b"blank", b"notBlank", b"open",
                 b"36000"]
LAYOUT_TOKENS = [b'<breakBefore targetType="pageArea" startNew="1"/>', b'<breakAfter targetType="contentArea" startNew="1"/>',
                 b'<break before="pageArea" beforeTarget="#Page1" overflowTarget="Page1"/>', b'<overflow target="x"/>',
                 b'<occur min="200" max="-1" initial="200"/>', b'<occur max="0"/>', b'<occur min="36000" max="-1"/>',
                 b'<occur min="1" max="-1" initial="36000"/>', b'<keep intact="contentArea" next="pageArea"/>',
                 b' layout="table" columnWidths="-1 1in -1"', b' layout="row"', b' colSpan="-1"', b'<contentArea w="0" h="0"/>',
                 b'<contentArea x="-1in" y="9in" w="1in" h="1in"/>', b'<pageArea name="Z"><contentArea w="1in" h="0.1in"/></pageArea>',
                 b'<draw w="1in"><value><text>' + b"word " * 50 + b'</text></value></draw>', b'<draw><value><arc sweepAngle="1e9"/></value></draw>',
                 b'<draw w="1in" h="1in"><value><image>iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB</image></value></draw>',
                 b'<draw><value><exData contentType="text/html"><p><b><i>x</i></b></p></exData></value></draw>',
                 b'<draw><value><rectangle><corner join="round" radius="9in"/><fill><linear/></fill></rectangle></value></draw>',
                 b'<border><edge thickness="-3pt"/><edge stroke="lowered"/><corner join="round"/></border>',
                 b'<caption placement="top" reserve="-1in"><value><text>c</text></value></caption>',
                 b'<subform layout="lr-tb" w="0.01in"><field w="1in" h="1in"/><field w="2in" h="2in"/></subform>',
                 b'<subform layout="tb"><subform layout="tb"><subform layout="tb"><field h="11in"/></subform></subform></subform>',
                 b'<ui><checkButton size="99in" shape="round" mark="star"/></ui>', b'<font size="0pt"/>', b'<font size="9999pt"/>',
                 b'<para lineHeight="-5pt" textIndent="-9in" marginLeft="9in"/>', b'<medium short="0" long="1e9in"/>',
                 b' presence="hidden"', b' presence="invisible"', b' minH="20in"', b' maxW="0.1pt"', b' anchorType="bottomRight"',
                 b'<ui><textEdit><comb numberOfCells="9999"/></textEdit></ui>', b'<comb numberOfCells="0"/>',
                 b'<ui><barcode type="QRCode" errorCorrectionLevel="3"/></ui>', b'<ui><barcode type="pdf417" dataRowCount="90"/></ui>',
                 b'<ui><barcode type="dataMatrix" moduleWidth="0.0001mm"/></ui>', b'<ui><barcode type="code128" textLocation="aboveEmbedded"/></ui>',
                 b'<ui><barcode type="ean13" checksum="none" moduleWidth="9in"/></ui>', b'<ui><barcode type="codabar" startChar="Q"/></ui>',
                 b'<ui><barcode type="code49" moduleHeight="-1in"/></ui>', b'<ui><barcode type="rss14Expanded" moduleHeight="99in"/></ui>',
                 b'<ui><barcode type="upsMaxicode" upsMode="internationalCarrier"/></ui>', b'<ui><barcode type="maxicode" moduleWidth="9in"/></ui>',
                 b'<value><text>[)>\x1e01\x1d961Z\x1d999\x1d9\x1dZ</text></value>', b'<value><text>(01)98898765432106(3202)012345</text></value>',
                 b'<value><text>' + b"\xe4\xb8\xad\xe2\x82\xac" * 40 + b'0123456789</text></value>',
                 b'<ui><signature/></ui>', b'<ui><signature><border><edge stroke="lowered"/></border></signature></ui>',
                 b'<fill><radial type="toCenter"/></fill>', b'<fill><pattern type="crossDiagonal"/></fill>', b'<fill><stipple rate="101"/></fill>',
                 b'<value><image href="data:image/png;base64,iVBORw0KGgo="/></value>', b'<value><image href="../../x.png"/></value>',
                 b'<value><image href="http://127.0.0.1/never.png"/></value>', b'<value><image href="checker.png"/></value>',
                 b'<para hAlign="radix" radixOffset="9in" tabStops="decimal 1in right 2in center -1in" tabDefault="0"/>',
                 b'<font typeface="Symbol" letterSpacing="-9in" baselineShift="99in" fontHorizontalScale="0%" kerningMode="pair" underline="2" lineThrough="1"/>',
                 b'<exData contentType="text/html"><body xmlns="http://www.w3.org/1999/xhtml"><p style="text-align:justify;tab-stops:left 1in">'
                 b'a<span style="xfa-tab-count:999">\t</span><span style="font-size:0pt">b</span><sup>c</sup>'
                 b'<span xfa:embed="#nope" xfa:embedType="som" xfa:embedMode="raw" xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"/>'
                 b'<ol><li><ul><li>d</li></ul></li></ol><br/></p></body></exData>',
                 b' rotate="90"', b' rotate="-270"', b'<keep intact="none"/>', b'<keep intact="pageArea" previous="contentArea"/>',
                 b'<para orphans="9" widows="9"/>', b'<border break="open"><edge thickness="2pt"/></border>',
                 b'<overflow leader="#Head" trailer="#Foot"/>', b'<overflow leader="" trailer=""/>',
                 b'<bookend leader="#Head" trailer="#form1"/>', b'<breakBefore targetType="pageOdd" leader="#Head" trailer="#Foot"/>',
                 b'<break after="pageEven" overflowLeader="#Head" bookendTrailer="#Foot"/>',
                 b'<proto><subform name="Head" id="Head"><overflow leader="#Head"/><bookend trailer="#Foot"/><field h="12in"/></subform>'
                 b'<subform name="Foot" id="Foot"><occur max="-1"/><breakAfter targetType="pageArea" startNew="1"/><field h="1in"/></subform></proto>',
                 b'<pageArea name="B" blankOrNotBlank="blank" pagePosition="last" oddOrEven="even"><occur min="999"/>'
                 b'<contentArea w="1in" h="1in"/></pageArea>', b'<pageSet relation="duplexPaginated"><occur min="500"/>']


DATASETS_RE = re.compile(rb'<xfa:datasets\b.*?</xfa:datasets>', re.S)


def many_groups(rng, xdp):
    """The XDP with a data packet of thousands of groups for one of its
    subforms (by its path of subform names from the root), as a form's
    data can have: it costs memory row by row."""
    start, end = xdp.find(b"<template"), xdp.find(b"</template>")
    paths, stack = [], []
    for m in re.finditer(rb'<subform\b[^>]*?(/?)>|</subform>', xdp[start:end] if 0 <= start < end else b""):
        if m.group(0).startswith(b"</"):
            if stack:
                stack.pop()
            continue
        name = re.search(rb'\bname="([A-Za-z_][\w.-]*)"', m.group(0))
        path = stack + [name.group(1) if name else None]
        if name and all(path):
            paths.append(path)
        if not m.group(1):
            stack.append(path[-1])
    if not paths:
        return xdp
    path = rng.choice(paths)
    groups = rng.choice((b"<%s/>", b"<%s><x>1</x></%s>"))
    inner = (groups % ((path[-1],) * groups.count(b"%s"))) * rng.choice((5000, 40000, 100000))
    for name in reversed(path[:-1]):
        inner = b"<" + name + b">" + inner + b"</" + name + b">"
    data = (b'<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data>' + inner +
            b'</xfa:data></xfa:datasets>')
    xdp = DATASETS_RE.sub(b"", xdp)
    at = xdp.rfind(b"</xdp:xdp>")
    return xdp[:at] + data + xdp[at:] if at >= 0 else xdp + data


def mutate_layout(rng, xdp, seeds):
    """A layout attribute given another value, or a token put in."""
    if rng.randrange(40) == 0:
        return many_groups(rng, xdp)
    for _ in range(rng.choice((1, 1, 2, 4))):
        attrs = list(LAYOUT_ATTR_RE.finditer(xdp))
        if attrs and rng.randrange(3):
            m = rng.choice(attrs)
            xdp = xdp[:m.start()] + m.group(1) + b'="' + rng.choice(LAYOUT_VALUES) + b'"' + xdp[m.end():]
        else:
            xdp = mutate(rng, xdp, seeds, LAYOUT_TOKENS)
    return xdp


# Form data filled into XFA mutants (names of the XFA fixtures' fields).
XFA_JSON = (b'{"form1.Order.Customer": "Acme", "form1.Order.FirstName": "Ada", "form1.Order.Phone": "5551234567", '
            b'"form1.Order.Items.Item[0].Qty": "3", "form1.Order.Items.Item[0].Price": "1.5", '
            b'"form1.Order.Items.Item[1].Qty": "-2", "form1.Order.Insurance": "9", "form1.Order.OrderDate": "2024-02-29", '
            b'"form1[0].Page1[0].Name[0]": "Grace", "form1[0].Page1[0].Qty1[0]": "2", "form1[0].Page1[0].Price1[0]": "10.25", '
            b'"form1[0].Page1[0].Code[0]": "AB-123", "form1.Applicant.FullName": "Bo", "form1.Items.Item[1].Quantity": "4", '
            b'"form1.Customer.Name": "ann", "form1.Customer.Code": "ABCDEFGH", "form1.Items.Item[3].Qty": "2", '
            b'"form1.Items.Item[1].Price": "1.5", "form1.Rows": "4", "form1[0].Page1[0].Row[0].A[0]": "r"}')
XFA_XML = (b'<?xml version="1.0"?>\n<form1><Order><FirstName>Ada</FirstName><Items><Item><Qty>2</Qty><Price>3</Price></Item>'
           b'</Items></Order><Page1><Qty1>1</Qty1><Price1>2</Price1></Page1></form1>')

if sys.platform == "darwin":
    _libproc = ctypes.CDLL("/usr/lib/libproc.dylib")


def rss_of(pid):
    """Current resident set size of a child, in bytes (0 if unknown)."""
    try:
        if sys.platform == "darwin":
            info = (ctypes.c_uint64 * 32)()  # struct rusage_info_v0
            if _libproc.proc_pid_rusage(pid, 0, info) != 0:
                return 0
            return info[8]  # ri_resident_size (after the 16-byte uuid)
        with open(f"/proc/{pid}/statm") as fh:
            return int(fh.read().split()[1]) * os.sysconf("SC_PAGE_SIZE")
    except (OSError, ValueError):
        return 0


def mutate(rng, data, seeds, tokens=TOKENS):
    data = bytearray(data)
    for _ in range(rng.choice((1, 1, 2, 3, 5, 10))):
        if not data:
            data = bytearray(rng.choice(seeds))
        op = rng.randrange(9)
        pos = rng.randrange(len(data) + 1)
        if op == 0:  # flip bits
            if pos < len(data):
                data[pos] ^= 1 << rng.randrange(8)
        elif op == 1:  # random byte
            if pos < len(data):
                data[pos] = rng.randrange(256)
        elif op == 2:  # delete a chunk
            del data[pos:pos + rng.randrange(1, 64)]
        elif op == 3:  # duplicate a chunk
            n = rng.randrange(1, 256)
            data[pos:pos] = data[pos:pos + n] * rng.choice((1, 2, 16))
        elif op == 4:  # insert a token of the format
            data[pos:pos] = rng.choice(tokens)
        elif op == 5:  # replace a number
            m = list(NUM_RE.finditer(data))
            if m:
                g = rng.choice(m)
                v = rng.choice([b"0", b"1", b"-1", b"65535", b"2147483648",
                                b"4294967296", b"99999999999", str(rng.randrange(1 << 20)).encode()])
                data[g.start():g.end()] = v
        elif op == 6:  # splice from another seed
            other = rng.choice(seeds)
            if other:
                a = rng.randrange(len(other))
                data[pos:pos] = other[a:a + rng.randrange(1, 512)]
        elif op == 7:  # truncate
            del data[pos:]
        elif op == 8:  # deep nesting
            data[pos:pos] = rng.choice((b"[", b"<<", b"(", b"<</A")) * rng.choice((64, 600, 5000))
    return bytes(data)


def jpx_pdf(data, extra):
    """A PDF page that draws a JPXDecode image page-sized and tiny."""
    content = b"q 500 0 0 400 50 350 cm /Im Do Q q 6 0 0 5 20 20 cm /Im Do Q"
    objs = [b"<< /Type /Catalog /Pages 2 0 R >>",
            b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R "
            b"/Resources << /XObject << /Im 5 0 R >> >> >>",
            b"<< /Length %d >>\nstream\n%s\nendstream" % (len(content), content),
            b"<< /Type /XObject /Subtype /Image /Width 64 /Height 64 /Filter /JPXDecode %s /Length %d >>\n"
            b"stream\n%s\nendstream" % (extra, len(data), data),
            b"<< /Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 8 "
            b"/Length 4 >>\nstream\n\x00\x80\xc0\xff\nendstream"]
    out = bytearray(b"%PDF-1.7\n")
    offsets = []
    for i, o in enumerate(objs):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (i + 1, o)
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
    out += b"".join(b"%010d 00000 n \n" % o for o in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, xref)
    return bytes(out)


def mutate_script(rng, xdp, seeds):
    """Mutate the text of one or more scripts of an XDP document, and
    sometimes the activity of an event or the template around them."""
    if rng.randrange(40) == 0:
        return many_groups(rng, xdp)
    if rng.random() < 0.2:
        # An attribute into a start tag, an element after one.
        tok = rng.choice(XDP_TOKENS)
        ends = [m.start() for m in re.finditer(rb"[^/?]>", xdp)]
        if ends:
            pos = rng.choice(ends) + 1
            xdp = xdp[:pos] + tok + xdp[pos:] if tok.startswith(b" ") else xdp[:pos + 1] + tok + xdp[pos + 1:]
    if rng.random() < 0.25:
        events = list(ACTIVITY_RE.finditer(xdp))
        if events:
            m = rng.choice(events)
            xdp = xdp[:m.start()] + b'activity="%s"' % rng.choice(ACTIVITIES) + xdp[m.end():]
    for _ in range(rng.choice((1, 1, 2, 4))):
        scripts = list(SCRIPT_RE.finditer(xdp))
        if not scripts:
            return mutate(rng, xdp, seeds, SCRIPT_TOKENS + JS_TOKENS)
        m = rng.choice(scripts)
        head, body = m.group(1), m.group(2)
        op = rng.randrange(9)
        if op >= 6:  # JavaScript mutations
            if b"javascript" not in head:
                head = head.replace(b"<script", b'<script contentType="application/x-javascript"')
            body = mutate_js(rng, body)
        elif op == 0:  # swap the language
            head = (head.replace(b' contentType="application/x-javascript"', b"") if b"javascript" in head
                    else head.replace(b"<script", b'<script contentType="application/x-javascript"'))
        elif op == 1:  # another script's text
            other = rng.choice(seeds)
            others = list(SCRIPT_RE.finditer(other))
            if others:
                body = rng.choice(others).group(2)
        elif op == 2:  # tokens
            body = bytearray(body)
            for _ in range(rng.choice((1, 2, 5))):
                pos = rng.randrange(len(body) + 1)
                body[pos:pos] = rng.choice(SCRIPT_TOKENS)
            body = bytes(body)
        else:  # bytes
            body = mutate(rng, body or b" ", [body or b" "], SCRIPT_TOKENS)
        xdp = xdp[:m.start()] + head + body + m.group(3) + xdp[m.end():]
    return xdp


# A JavaScript action's script: a PDF literal string after /JS.
JS_RE = re.compile(rb"(/JS \()((?:\\.|[^\\()])*)(\))", re.S)
OBJ_RE = re.compile(rb"(?:^|\n)(\d+) 0 obj\b")


def mutate_acrojs(rng, pdf, seeds):
    """Mutate the scripts of an AcroForm fixture (uncompressed, scripts in
    /JS literal strings), then rebuild its cross-reference table."""
    for _ in range(rng.choice((1, 1, 2, 4))):
        scripts = list(JS_RE.finditer(pdf))
        if not scripts:
            return mutate(rng, pdf, seeds, ACROJS_TOKENS)
        m = rng.choice(scripts)
        body = m.group(2)
        op = rng.randrange(6)
        if op == 5:  # JavaScript mutations, as for --kind script
            body = mutate_js(rng, body)
        elif op == 0:  # another script's text
            others = list(JS_RE.finditer(rng.choice(seeds)))
            if others:
                body = rng.choice(others).group(2)
        elif op in (1, 2):  # tokens
            body = bytearray(body)
            for _ in range(rng.choice((1, 2, 5))):
                pos = rng.randrange(len(body) + 1)
                body[pos:pos] = rng.choice(ACROJS_TOKENS)
            body = bytes(body)
        else:  # bytes
            body = mutate(rng, body or b" ", [body or b" "], ACROJS_TOKENS)
        # Keep the string a string: escape what would end it.
        body = re.sub(rb"(?<!\\)([()])", rb"\\\1", body)
        if body.endswith(b"\\") and not body.endswith(b"\\\\"):
            body += b" "
        pdf = pdf[:m.start()] + m.group(1) + body + m.group(3) + pdf[m.end():]
    return fix_xref(pdf)


FONT_FILE_RE = re.compile(rb"/FontFile[23]?\s+(\d+)\s+0\s+R")


def font_programs(pdf):
    """Spans of the embedded font programs of a PDF (the streams that
    /FontFile, /FontFile2 and /FontFile3 name), whose streams pdftools
    uncompressed: (dictionary start, data start, data end) of each."""
    out = []
    for num in sorted({int(m.group(1)) for m in FONT_FILE_RE.finditer(pdf)}):
        m = re.search(rb"(?:^|[\r\n])%d 0 obj\s*(<<)" % num, pdf)
        start = pdf.find(b"stream", m.end(1)) if m else -1
        if start < 0:
            continue
        start += 6
        start += 2 if pdf[start:start + 2] == b"\r\n" else 1 if pdf[start:start + 1] in (b"\r", b"\n") else 0
        length = re.search(rb"/Length\s+(\d+)(?!\s+\d+\s+R)", pdf[m.start(1):start])
        end = start + int(length.group(1)) if length else pdf.find(b"endstream", start)
        if start <= end <= len(pdf):
            out.append((m.start(1), start, end))
    return out


def font_pdf(label, program):
    """The seed PDF with one of its font programs replaced by `program`,
    its /Length and the cross-reference table made to match."""
    pdf, (dict_start, start, end) = label
    head = re.sub(rb"/Length\s+\d+(\s+\d+\s+R)?", b"/Length %d" % len(program), pdf[dict_start:start], count=1)
    return fix_xref(pdf[:dict_start] + head + program + pdf[end:])


def fix_xref(pdf):
    """The cross-reference table of a classic PDF made again for its objects."""
    end = pdf.rfind(b"\nxref\n")
    trailer = re.search(rb"trailer\s*(<<.*?>>)\s*startxref", pdf[end:], re.S) if end >= 0 else None
    if not trailer:
        return pdf
    body = pdf[:end + 1]
    offsets = {}
    for m in OBJ_RE.finditer(body):
        offsets[int(m.group(1))] = m.start(1)
    size = max(offsets) + 1 if offsets else 1
    out = bytearray(body)
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for n in range(1, size):
        out += (b"%010d 00000 n \n" % offsets[n]) if n in offsets else b"0000000000 65535 f \n"
    out += b"trailer\n" + trailer.group(1) + b"\nstartxref\n%d\n%%%%EOF\n" % xref
    return bytes(out)


def xdp_of(pdf):
    """The XDP of an XFA fixture (its streams are not compressed): one
    stream, or the packets of an array joined."""
    start = pdf.find(b"<xdp:xdp")
    end = pdf.find(b"</xdp:xdp>")
    if start < 0:
        return None
    if end > start and b"endstream" not in pdf[start:end]:
        return pdf[start:end + 10]
    parts = [pdf[start:pdf.find(b"\nendstream", start)]]
    for tag in (b"<config", b"<template", b"<xfa:datasets"):
        i = pdf.find(tag)
        if i >= 0:
            parts.append(pdf[i:pdf.find(b"\nendstream", i)])
    return b"\n".join(parts) + b"\n</xdp:xdp>"


def wrap_xdp(xdp):
    """A one-page XFA-only PDF with this XDP."""
    objs = [b"<< /Type /Catalog /Pages 2 0 R /AcroForm 4 0 R >>",
            b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
            b"<< /Fields [] /XFA 5 0 R >>",
            b"<< /Length %d >>\nstream\n" % len(xdp) + xdp + b"\nendstream"]
    out = bytearray(b"%PDF-1.7\n")
    offsets = []
    for i, o in enumerate(objs):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % (i + 1) + o + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
    for off in offsets:
        out += b"%010d 00000 n \n" % off
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, xref)
    return bytes(out)


def pem_parts(text):
    """(label, DER) of each PEM block, without its headers (Proc-Type...)."""
    return [(m.group(1), base64.b64decode(re.sub(rb"\s", b"", re.sub(rb"(?m)^[A-Za-z-]+: .*$", b"", m.group(2)))))
            for m in re.finditer(rb"-----BEGIN ([A-Z0-9 ]+)-----(.*?)-----END ", text, re.S)]


# The password of the protected fixture keys (tests/fixtures/sign/make_protected.sh).
KEY_PASSWORD = b"secret"


def relabel(text):
    """The fixtures' test keys are "TESTING KEY" blocks (so that secret
    scanners skip them); pdftools reads "PRIVATE KEY"."""
    return text.replace(b"TESTING KEY-----", b"PRIVATE KEY-----")


def protected_parts(text):
    """(PEM head with its headers, DER) of each password-protected key."""
    out = []
    for m in re.finditer(rb"(-----BEGIN ([A-Z0-9 ]+)-----\r?\n((?:[A-Za-z-]+: [^\n]*\n)*\r?\n?))(.*?)-----END ", text, re.S):
        if b"ENCRYPTED" in m.group(2) or b"ENCRYPTED" in m.group(3):
            out.append((relabel(m.group(1)), base64.b64decode(re.sub(rb"\s", b"", m.group(4)))))
    return out


def to_pem(label, der):
    b64 = base64.b64encode(der)
    lines = [b64[i:i + 64] for i in range(0, len(b64), 64)]
    return b"-----BEGIN " + label + b"-----\n" + b"\n".join(lines) + b"\n-----END " + label + b"-----\n"


def jbig2_segments(data):
    """(type, data offset) of the segments of a JBIG2 stream, up to the
    first of unknown length or the first header that makes no sense."""
    pos = 0
    if data[:8] == b"\x97JB2\r\n\x1a\n":
        pos = 9 if len(data) > 8 and data[8] & 2 else 13
    while pos + 11 <= len(data):
        number = int.from_bytes(data[pos:pos + 4], "big")
        flags, count = data[pos + 4], data[pos + 5] >> 5
        pos += 6
        if count > 4:
            return
        pos += count * (1 if number <= 256 else 2 if number <= 65536 else 4)
        pos += 4 if flags & 0x40 else 1
        length = int.from_bytes(data[pos:pos + 4], "big")
        pos += 4
        yield flags & 0x3F, pos
        if length == 0xFFFFFFFF:
            return
        pos += length


def jbig2_size(data):
    """Width and height of the first page information segment, or None."""
    for kind, pos in jbig2_segments(data):
        if kind == 48 and pos + 8 <= len(data):
            return int.from_bytes(data[pos:pos + 4], "big"), int.from_bytes(data[pos + 4:pos + 8], "big")
    return None


def jbig2_flip(rng, data):
    """Flips one of the flags that change how segments are read: a generic
    region's MMR, TPGDON or EXTTEMPLATE (the AT field grows from 8 bytes
    to 24 or shrinks), a region's COLEXTFLAG (the end of the data holds a
    colour ID or section), a page's 'may hold coloured regions'."""
    flips = []
    for kind, pos in jbig2_segments(data):
        if kind in (36, 38, 39):
            flips += [(pos + 17, 0x10), (pos + 17, 0x08), (pos + 17, 0x01)]
        if kind in (4, 6, 7, 20, 22, 23, 36, 38, 39, 40, 42, 43):
            flips.append((pos + 16, 0x08))
        if kind == 48:
            flips.append((pos + 16, 0x80))
    flips = [f for f in flips if f[0] < len(data)]
    if not flips:
        return data
    at, bit = rng.choice(flips)
    data = bytearray(data)
    data[at] ^= bit
    return bytes(data)


def jbig2_pdf(rng, globals_, page, size):
    """A one-page PDF drawing the JBIG2 stream `page` as an image, sometimes
    as an image mask or with a /Decode array."""
    w, h = size
    if rng.randrange(10) == 0:
        w, h = max(1, w + rng.randrange(-8, 9)), max(1, h + rng.randrange(-8, 9))
    image = b"/Type/XObject/Subtype/Image/Width %d/Height %d/Filter/JBIG2Decode" % (w, h)
    image += rng.choice((b"/ColorSpace/DeviceGray/BitsPerComponent 1", b"/ImageMask true",
                         b"/ColorSpace/DeviceGray/BitsPerComponent 1/Decode[1 0]"))
    content = b"q 200 0 0 200 0 0 cm 0 0 1 rg /Im Do Q"
    objs = [b"<</Type/Catalog/Pages 2 0 R>>",
            b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
            b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Resources<</XObject<</Im 5 0 R>>>>/Contents 4 0 R>>",
            b"<</Length %d>>stream\n" % len(content) + content + b"\nendstream"]
    if globals_:
        image += b"/DecodeParms<</JBIG2Globals 6 0 R>>"
    objs.append(b"<<" + image + b"/Length %d>>stream\n" % len(page) + page + b"\nendstream")
    if globals_:
        objs.append(b"<</Length %d>>stream\n" % len(globals_) + globals_ + b"\nendstream")
    out = bytearray(b"%PDF-1.7\n")
    offsets = []
    for i, o in enumerate(objs, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % i + o + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
    out += b"".join(b"%010d 00000 n \n" % off for off in offsets)
    out += b"trailer\n<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, xref)
    return bytes(out)


def dss_update(base, item):
    """`base` (a classic-xref PDF whose catalog is object 1, with the
    Approval field 6, and objects up to 7) with an incremental update
    adding a DSS that holds `item` as a certificate, CRL and OCSP
    response, directly and in a VRI entry."""
    out = bytearray(base)
    stream_at = len(out)
    out += b"8 0 obj\n<< /Length %d >>\nstream\n" % len(item) + item + b"\nendstream\nendobj\n"
    dss_at = len(out)
    out += (b"9 0 obj\n<< /Type /DSS /Certs [8 0 R] /CRLs [8 0 R] /OCSPs [8 0 R] /VRI << /0123 << /Cert [8 0 R]"
            b" /CRL [8 0 R] /OCSP [8 0 R] >> >> >>\nendobj\n")
    cat_at = len(out)
    out += b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [6 0 R] /SigFlags 3 >> /DSS 9 0 R >>\nendobj\n"
    prev = int(base[base.rindex(b"startxref") + 9:].split()[0])
    xref = len(out)
    out += b"xref\n0 1\n0000000000 65535 f \n1 1\n%010d 00000 n \n8 2\n%010d 00000 n \n%010d 00000 n \n" % (
        cat_at, stream_at, dss_at)
    out += b"trailer\n<< /Size 10 /Root 1 0 R /Prev %d >>\nstartxref\n%d\n%%%%EOF\n" % (prev, xref)
    return bytes(out)


def dss_bases(fixtures):
    out = []
    for name in DSS_BASES:
        with open(os.path.join(fixtures, name), "rb") as fh:
            data = fh.read()
        out.append(data[:data.index(b"%%EOF") + 6])
    return out


def load_seeds(kind, binary, dirs, work):
    """Seeds as (label, bytes); the label is the PEM label for --kind pem,
    (globals, (width, height)) for --kind jbig2, and (PDF, spans) of the
    font program for --kind font."""
    exts = {"pdf": (".pdf",), "content": (".pdf",), "image": (".png", ".jpg", ".jpeg", ".gif", ".bmp", ".tif", ".tiff"), "data": (".pdf",),
            "script": (".pdf",), "xfa": (".pdf",), "acrojs": (".pdf",), "pem": (".pem", ".key"), "keyfile": (".p12", ".pfx", ".key"), "jpx": (".j2k", ".jp2", ".jpx"), "jbig2": (".jb2",), "revocation": (".crl", ".der", ".pem"), "font": (".pdf",)}[kind]
    files = []
    for s in dirs:
        for root, _, names in os.walk(s):
            files += [os.path.join(root, f) for f in names if f.lower().endswith(exts)]
    if kind == "jbig2":
        seeds = []
        for f in sorted(files):
            if f.endswith(".glob.jb2"):
                continue
            with open(f, "rb") as fh:
                data = fh.read()
            globals_ = b""
            if os.path.exists(f[:-4] + ".glob.jb2"):
                with open(f[:-4] + ".glob.jb2", "rb") as fh:
                    globals_ = fh.read()
            seeds.append(((globals_, jbig2_size(data) or (64, 64)), data))
        return seeds
    seeds = []
    for i, f in enumerate(sorted(files)):
        with open(f, "rb") as fh:
            data = fh.read()
        if kind == "pem":
            seeds += [(relabel(label + b"-----")[:-5], d) for label, d in pem_parts(data)]
        elif kind == "keyfile":
            # Raw PKCS #12; the DER of encrypted PEM, re-wrapped after it.
            seeds += [(b"", data)] if not f.endswith(".key") else protected_parts(data)
        elif kind == "script":
            # The XDP of the XFA fixtures that have scripts.
            xdp = xdp_of(data)
            if xdp and SCRIPT_RE.search(xdp):
                seeds.append((b"", xdp))
                # A form that keeps its state, in UTF-16 too (the form
                # packet's checksum is computed differently for it).
                if b'restoreState="auto"' in xdp:
                    seeds.append((b"", b"\xff\xfe" + xdp.decode("utf-8", "replace").encode("utf-16-le")))
        elif kind == "xfa":
            # The XDP of every XFA fixture.
            xdp = xdp_of(data)
            if xdp:
                seeds.append((b"", xdp))
        elif kind == "font":
            # The font programs of the fixtures, uncompressed.
            plain = os.path.join(work, f"seed{i}-u.pdf")
            if FONT_FILE_RE.search(data) and subprocess.run([binary, "uncompress", f, "-o", plain],
                                                            capture_output=True).returncode == 0:
                with open(plain, "rb") as fh:
                    pdf = fh.read()
                seeds += [((pdf, span), pdf[span[1]:span[2]]) for span in font_programs(pdf)]
        elif kind == "acrojs":
            # The fixtures with JavaScript actions.
            if JS_RE.search(data):
                seeds.append((b"", data))
        elif kind == "revocation":
            if f.endswith(".pem"):
                seeds += [(b"", d) for label, d in pem_parts(data) if label == b"CERTIFICATE"]
            else:
                seeds.append((b"", data))
        elif kind == "data":
            # Form data exported from every PDF that has fields.
            for flag, ext in (([], "fdf"), (["--xfdf"], "xfdf")):
                dst = os.path.join(work, f"seed{i}.{ext}")
                r = subprocess.run([binary, "fdf", f, "-o", dst] + flag, capture_output=True)
                if r.returncode == 0 and os.path.getsize(dst) > 0:
                    with open(dst, "rb") as fh:
                        seeds.append((b"", fh.read()))
        else:
            seeds.append((b"", data))
            plain = os.path.join(work, f"seed{i}-u.pdf")
            if kind in ("pdf", "content") and subprocess.run([binary, "uncompress", f, "-o", plain],
                                                capture_output=True).returncode == 0:
                with open(plain, "rb") as fh:
                    seeds.append((b"", fh.read()))
    if kind == "data":
        seeds.append((b"", b'{"name": "Ann", "agree": true, "langs": ["English", "fr"], '
                           b'"person.name.first": "Bo", "notes": "a\\nb"}'))
    return seeds


def serve_events(binary, case_path, timeout, max_rss, fragments=None):
    """Start the editor's server, open the case and send it the form events
    of its fields, pages and document, items picked from lists (several at
    once too, as arrays), fills of single values and arrays, undo and redo
    (the scripts' state goes back, or its step says it was dropped), and a
    second copy that takes the first one's script memory (--script-memory
    1: states dropped, scripts unloaded and loaded again). With `fragments`
    (a directory, for serve --fragments), fetch the copy of the case for
    PDF.js's XFA layer instead. A finding when the server dies, does not
    answer in time, or grows above max_rss."""
    errs = tempfile.TemporaryFile()
    extra = ["--fragments", fragments] if fragments else []
    p = subprocess.Popen([binary, "serve", "--port", "0", "--quiet", "--script-memory", "1"] + extra, stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=errs)
    argv = [binary, "@view" if fragments else "@events", case_path] + extra
    start = time.monotonic()
    rng = random.Random(case_path)

    def finding(kind, why):
        if p.poll() is None:
            p.kill()
        p.wait()
        errs.seek(0)
        return (kind, argv, errs.read()[-4000:] + why.encode())

    conn = None

    def call(method, path, body=None, raw=None, parse=True):
        left = timeout - (time.monotonic() - start)
        if left <= 0:
            raise TimeoutError
        data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
        # One connection, kept open: a connection a request would run the
        # machine out of ports.
        conn.timeout = left
        if conn.sock:
            conn.sock.settimeout(left)
        conn.request(method, path, body=data, headers={"Content-Type": "application/json"})
        r = conn.getresponse()
        text = r.read()
        if rss_of(p.pid) > max_rss:
            raise MemoryError
        if not parse:
            return text if r.status < 300 else None
        return json.loads(text or b"null") if r.status < 300 else None

    try:
        line = p.stdout.readline().decode()
        m = re.search(r"http://[^/\s]+:(\d+)/", line)
        if not m:
            return finding("crash", "\nthe server did not start")
        conn = http.client.HTTPConnection("127.0.0.1", int(m.group(1)), timeout=timeout)
        with open(case_path, "rb") as fh:
            info = call("POST", "/api/docs?name=case.pdf", raw=fh.read())
        if not info:
            return None
        doc = f"/api/docs/{info['id']}"
        if fragments:
            call("GET", doc + "/pdf?xfa_view=1", parse=False)
            call("DELETE", doc)
            if p.poll() is not None:
                return finding("crash", f"\nexit {p.returncode}")
            return None
        timers = set()

        def event(body):
            body["answers"] = rng.choice(ANSWERS)
            r = call("POST", doc + "/events", body)
            for t in (r or {}).get("script", {}).get("timers", []):
                timers.add(t["id"])

        event({"event": "Open"})
        names = [a["widget"]["name"] for a in info.get("annotations", []) if a.get("widget")][:12]
        for name in names:
            for ev in FIELD_EVENTS:
                body = {"event": ev, "field": name}
                if ev == "Keystroke":
                    body.update(value=rng.choice(KEYS), change=rng.choice(KEYS), selStart=rng.randrange(3), selEnd=rng.randrange(3))
                    if rng.random() < 0.3:
                        body["changeEx"] = rng.choice(KEYS)
                    if rng.random() < 0.2:
                        # A list box's items, several selected.
                        body.update(value=rng.sample(KEYS, 2), change=rng.sample(KEYS, rng.randrange(4)), changeEx=rng.sample(KEYS, 3))
                event(body)
        for page in range(min(info.get("pageCount", 0), 3)):
            event({"event": "PageOpen", "page": page})
            event({"event": "PageClose", "page": page})
        call("POST", doc + "/ops", {"ops": [{"op": "fill", "values": {n: rng.choice(KEYS[:6]) for n in names[:4]}}],
                                    "interactive": True, "answers": rng.choice(ANSWERS)})
        call("POST", doc + "/ops", {"ops": [{"op": "fill", "values": {n: rng.sample(KEYS[:6], rng.randrange(4)) for n in names[:6]}}],
                                    "interactive": True, "answers": rng.choice(ANSWERS)})
        for ev in DOC_EVENTS:
            event({"event": ev})
        for t in sorted(timers)[:5]:
            for _ in range(3):
                event({"event": "Timer", "timer": t})
        for _ in range(6):
            call("POST", doc + rng.choice(["/undo", "/undo", "/redo"]))
            if names:
                event({"event": "MouseUp", "field": rng.choice(names)})
        # A second copy: the first one's scripts are unloaded, then loaded again.
        with open(case_path, "rb") as fh:
            other = call("POST", "/api/docs?name=other.pdf", raw=fh.read())
        if other:
            call("POST", f"/api/docs/{other['id']}/events", {"event": "Open", "answers": []})
            event({"event": "WillPrint"})
            call("DELETE", f"/api/docs/{other['id']}")
        call("DELETE", doc)
        if p.poll() is not None:
            return finding("crash", f"\nexit {p.returncode}")
        return None
    except TimeoutError:
        return finding("timeout", "")
    except MemoryError:
        return finding("memory", f"killed above {max_rss >> 20} MiB")
    except (OSError, http.client.HTTPException) as e:  # the server is gone, or slow
        time.sleep(0.05)
        return finding("crash" if p.poll() is not None else "timeout", f"\n{e}")
    finally:
        if conn:
            conn.close()
        if p.poll() is None:
            p.kill()
            p.wait()
        p.stdout.close()
        errs.close()


def run_one(args):
    binary, case_path, cmd, timeout, max_rss, fixed = args
    if cmd[0] == "@events":
        return serve_events(binary, case_path, timeout, max_rss)
    if cmd[0] == "@view":
        return serve_events(binary, case_path, timeout, max_rss, fixed["fragments"])
    out = tempfile.mkdtemp(prefix="fz")
    argv = [binary]
    for a in cmd:
        a = a.replace("{in}", case_path).replace("{out}", out)
        for k, v in fixed.items():
            a = a.replace("{" + k + "}", v)
        argv.append(a)
    try:
        p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.PIPE, cwd=out)
        start = time.monotonic()
        status = rss = None
        while status is None:
            pid, st, ru = os.wait4(p.pid, os.WNOHANG)
            if pid:
                status, rss = st, ru.ru_maxrss
                break
            over = None
            if time.monotonic() - start > timeout:
                over = ("timeout", b"")
            elif rss_of(p.pid) > max_rss:
                over = ("memory", f"killed above {max_rss >> 20} MiB".encode())
            if over:
                p.kill()
                os.wait4(p.pid, 0)
                p.stderr.close()
                return (over[0], argv, over[1])
            time.sleep(0.002)
        err = p.stderr.read()
        p.stderr.close()
        if sys.platform != "darwin":
            rss *= 1024  # Linux reports kilobytes
        if os.WIFSIGNALED(status) or b"panic" in err or b"reached unreachable" in err:
            sig = os.WTERMSIG(status) if os.WIFSIGNALED(status) else 0
            return ("crash", argv, err[-4000:] + f"\nsignal {sig}".encode())
        if rss > max_rss:
            return ("memory", argv, f"peak rss {rss >> 20} MiB".encode())
        return None
    finally:
        shutil.rmtree(out, ignore_errors=True)


def main():
    # The same on every machine: XFA text draws nothing from system fonts.
    os.environ.setdefault("PDFTOOLS_NO_SYSTEM_FONTS", "1")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", default="zig-out/fuzz/bin/pdftools")
    ap.add_argument("--kind", choices=sorted(KINDS), default="pdf", help="what to mutate")
    ap.add_argument("--fixtures", default="tests/fixtures")
    ap.add_argument("--seeds", nargs="*", default=None, help="seed directories (default: --fixtures)")
    ap.add_argument("--work", default="zig-out/fuzz-work")
    ap.add_argument("--cases", type=int, default=2000, help="mutants to generate")
    ap.add_argument("--jobs", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=10.0)
    ap.add_argument("--max-rss", type=int, default=512 << 20, help="bytes")
    ap.add_argument("--seed", type=int, default=None)
    args = ap.parse_args()

    binary = os.path.abspath(args.bin)
    rng = random.Random(args.seed)
    work = os.path.abspath(args.work)
    cases_dir, crash_dir = os.path.join(work, "cases"), os.path.join(work, "crashes")
    os.makedirs(cases_dir, exist_ok=True)
    os.makedirs(crash_dir, exist_ok=True)

    ext, commands = KINDS[args.kind]
    fixed = {k: os.path.abspath(os.path.join(args.fixtures, v)) for k, v in FIXED.items()}
    os.environ["PDFTOOLS_FUZZ_KEY_PW"] = KEY_PASSWORD.decode()
    with open(fixed["key"], "rb") as fh:
        key = relabel(fh.read())
    files = {"xfajson": "xfa.json", "xfaxml": "xfa.xml", "acrojson": "acro.json", "key": "key", "pwfile": "pwfile"}
    for name, body in (("xfajson", XFA_JSON), ("xfaxml", XFA_XML), ("acrojson", ACRO_JSON), ("key", key), ("pwfile", KEY_PASSWORD + b"\n")):
        fixed[name] = os.path.join(work, files[name])
        with open(fixed[name], "wb") as fh:
            fh.write(body)
    seeds = load_seeds(args.kind, binary, args.seeds or [args.fixtures], work)
    if not seeds:
        sys.exit("no seeds found")
    tokens = {"pdf": TOKENS, "content": TOKENS + CONTENT_TOKENS, "image": TOKENS + IMAGE_TOKENS, "data": DATA_TOKENS + TOKENS,
              "script": SCRIPT_TOKENS, "xfa": LAYOUT_TOKENS, "acrojs": ACROJS_TOKENS, "pem": DER_TOKENS, "keyfile": DER_TOKENS, "jpx": JPX_TOKENS, "jbig2": JBIG2_TOKENS, "revocation": DER_TOKENS, "font": FONT_TOKENS}[args.kind]
    bases = dss_bases(args.fixtures) if args.kind == "revocation" else []
    raw = [d for _, d in seeds]
    print(f"{len(seeds)} seeds, {len(commands)} commands, {args.cases} mutants", flush=True)

    runs = found = 0
    seen = set()
    t0 = time.monotonic()
    with ProcessPoolExecutor(args.jobs) as pool:
        batch = max(args.jobs * 4, 32)
        for b in range(0, args.cases, batch):
            jobs = []
            for i in range(b, min(b + batch, args.cases)):
                path = os.path.join(cases_dir, f"c{i % (batch * 2)}{ext}")
                label, data = rng.choice(seeds)
                if args.kind == "script":
                    data = wrap_xdp(mutate_script(rng, data, raw))
                elif args.kind == "xfa":
                    data = wrap_xdp(mutate_layout(rng, data, raw))
                elif args.kind == "acrojs":
                    data = mutate_acrojs(rng, data, raw)
                else:
                    if args.kind == "jbig2" and rng.randrange(3) == 0:
                        data = jbig2_flip(rng, data)
                    data = mutate(rng, data, raw, tokens)
                if args.kind == "pem":
                    data = to_pem(label, data)
                elif args.kind == "keyfile" and label:
                    b64 = base64.b64encode(data)
                    end = b"-----END " + label.split(b"-----BEGIN ", 1)[1].split(b"-----", 1)[0] + b"-----\n"
                    data = label + b"\n".join(b64[i:i + 64] for i in range(0, len(b64), 64)) + b"\n" + end
                elif args.kind == "jpx":
                    data = jpx_pdf(data, rng.choice(JPX_DICTS))
                elif args.kind == "jbig2":
                    globals_, size = label
                    if globals_ and rng.randrange(4) == 0:
                        globals_ = mutate(rng, globals_, raw, tokens)
                    data = jbig2_pdf(rng, globals_, data, size)
                elif args.kind == "revocation":
                    data = dss_update(rng.choice(bases), data)
                elif args.kind == "font":
                    data = font_pdf(label, data)
                with open(path, "wb") as fh:
                    fh.write(data)
                jobs += [(binary, path, c, args.timeout, args.max_rss, fixed) for c in commands]
            for res in pool.map(run_one, jobs):
                runs += 1
                if res is None:
                    continue
                kind, argv, err = res
                case = argv[["/cases/" in a for a in argv].index(True)]
                with open(case, "rb") as fh:
                    data = fh.read()
                h = hashlib.sha1(data).hexdigest()[:12]
                key = (h, argv[1])
                if key in seen:
                    continue
                seen.add(key)
                found += 1
                dst = os.path.join(crash_dir, f"{kind}-{argv[1]}-{h}")
                with open(dst + ext, "wb") as fh:
                    fh.write(data)
                with open(dst + ".txt", "wb") as fh:
                    fh.write(" ".join(argv).encode() + b"\n" + err)
                print(f"{kind}: {' '.join(argv[1:3])} -> {dst}{ext}", flush=True)
            print(f"{min(b + batch, args.cases)} mutants, {runs} runs, {found} findings, "
                  f"{time.monotonic() - t0:.0f}s", flush=True)
    return 1 if found else 0


if __name__ == "__main__":
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    sys.exit(main())
