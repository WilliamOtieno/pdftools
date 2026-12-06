#!/usr/bin/env python3
"""Compare `pdftools convert X.jpg` with ImageMagick for a set of JPEGs.

usage: verify_jpeg_images.py PDFTOOLS WORKDIR file.jpg...

Checks that the MediaBox equals ImageMagick's and that Ghostscript renders
both PDFs (and a direct ImageMagick decode of the JPEG) alike.
"""
import os
import re
import subprocess
import sys


def read_ppm(data):
    m = re.match(rb"P6\s+(?:#[^\n]*\n\s*)*(\d+)\s+(\d+)\s+(\d+)\s", data)
    return int(m.group(1)), int(m.group(2)), data[m.end():]


def render(pdf, dpi):
    out = subprocess.run(["gs", "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=ppmraw", "-r%g" % dpi,
                          "-sOutputFile=-", pdf], check=True, capture_output=True).stdout
    return read_ppm(out)


def media_box(path):
    m = re.search(rb"/MediaBox\s*\[\s*([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s*\]", open(path, "rb").read())
    return tuple(float(x) for x in m.groups())


def diff(a, b, w, h, wa, wb):
    worst, total = 0, 0
    for y in range(h):
        for x in range(w):
            for k in range(3):
                d = abs(a[(y * wa + x) * 3 + k] - b[(y * wb + x) * 3 + k])
                worst = max(worst, d)
                total += d
    return worst, total / (w * h * 3)


def main():
    tool, work = sys.argv[1:3]
    os.makedirs(work, exist_ok=True)
    fails = 0
    for jpg in sys.argv[3:]:
        base = os.path.join(work, os.path.basename(jpg))
        ours, theirs = base + ".ours.pdf", base + ".im.pdf"
        subprocess.run([tool, "convert", jpg, ours], check=True)
        subprocess.run(["magick", jpg, theirs], check=True)
        mo, mi = media_box(ours), media_box(theirs)
        ident = subprocess.run(["magick", "identify", "-format", "%w %h", jpg], capture_output=True, check=True).stdout.split()
        w, h = int(ident[0]), int(ident[1])
        dpi = 72 * w / mo[2]
        wo, ho, po = render(ours, dpi)
        wi, hi, pi = render(theirs, dpi)
        dec = subprocess.run(["magick", jpg, "-colorspace", "sRGB", "-depth", "8", "rgb:-"], capture_output=True, check=True).stdout
        cw, ch = min(w, wo, wi), min(h, ho, hi)
        w_im, m_im = diff(po, pi, cw, ch, wo, wi)
        w_dec, m_dec = diff(po, dec, cw, ch, wo, w)
        box_ok = all(abs(x - y) < 0.01 for x, y in zip(mo, mi))
        # ImageMagick re-encodes JPEGs inside its PDFs (so "vs IM-pdf" shows
        # JPEG generation loss) and converts CMYK naively when decoding (so
        # "vs IM-decode" differs from Ghostscript's ICC-managed CMYK): one of
        # the two must match closely.
        ok = box_ok and min(m_im, m_dec) < 1.0
        fails += not ok
        print("%s %-28s box %s (IM %s)  vs IM-pdf: max %d mean %.2f  vs IM-decode: max %d mean %.2f" % (
            "ok  " if ok else "FAIL", os.path.basename(jpg), mo[2:], mi[2:], w_im, m_im, w_dec, m_dec))
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
