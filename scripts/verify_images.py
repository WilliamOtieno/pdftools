#!/usr/bin/env python3
"""Differential test for `pdftools convert` (images -> PDF).

usage: verify_images.py PDFTOOLS IMAGEDIR WORKDIR [--im]

For every image listed in IMAGEDIR/manifest.txt (from gen_test_images.py),
converts it in several alpha modes, renders the PDF with Ghostscript
(ppmraw at the image resolution, so one image pixel = one device pixel)
and compares against the expected pixels. With --im, also renders
ImageMagick's `convert X.png -alpha off pdf:-` and compares page sizes and
pixels with ours.
"""
import os
import re
import struct
import subprocess
import sys

TOL = 3


def read_ppm(path):
    with open(path, "rb") as f:
        data = f.read()
    m = re.match(rb"P6\s+(?:#[^\n]*\n\s*)*(\d+)\s+(\d+)\s+(\d+)\s", data)
    w, h = int(m.group(1)), int(m.group(2))
    return w, h, data[m.end():]


def render(pdf, out, dpi):
    subprocess.run(["gs", "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=ppmraw",
                    "-r%g" % dpi, "-sOutputFile=" + out, pdf], check=True)
    return read_ppm(out)


def media_box(pdf_bytes):
    m = re.search(rb"/MediaBox\s*\[\s*([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s*\]", pdf_bytes)
    return tuple(float(x) for x in m.groups())


def expected_pixels(rgba16, w, h, mode, bg):
    out = bytearray()
    for i in range(w * h):
        r, g, b, a = struct.unpack(">HHHH", rgba16[i * 8:i * 8 + 8])
        c = [round(v / 257) for v in (r, g, b)]
        if mode == "off":
            out += bytes(c)
            continue
        al = (a >> 8) / 255.0
        out += bytes(round(c[k] * al + bg[k] * (1 - al)) for k in range(3))
    return out


def compare(got, gw, exp, w, h):
    worst, bad = 0, 0
    for y in range(h):
        for x in range(w):
            for k in range(3):
                d = abs(got[(y * gw + x) * 3 + k] - exp[(y * w + x) * 3 + k])
                worst = max(worst, d)
                if d > TOL:
                    bad += 1
    return worst, bad


def main():
    tool, imgdir, work = sys.argv[1:4]
    with_im = "--im" in sys.argv
    os.makedirs(work, exist_ok=True)
    modes = [
        ("keep", [], (255, 255, 255)),
        ("off", ["-alpha", "off"], None),
        ("flatten", ["-background", "#FF8000", "-flatten"], (255, 128, 0)),
    ]
    failures = 0
    total = 0
    for line in open(os.path.join(imgdir, "manifest.txt")):
        name, w, h, dpi = line.split()
        w, h, dpi = int(w), int(h), float(dpi)
        png = os.path.join(imgdir, name + ".png")
        rgba = open(os.path.join(imgdir, name + ".rgba"), "rb").read()
        for mode, args, bg in modes:
            total += 1
            pdf = os.path.join(work, "%s_%s.pdf" % (name, mode))
            r = subprocess.run([tool, "convert", png] + args + [pdf], capture_output=True)
            if r.returncode != 0:
                print("FAIL %-22s %-8s convert: %s" % (name, mode, r.stderr.decode().strip()))
                failures += 1
                continue
            mb = media_box(open(pdf, "rb").read())
            want = (w * 72 / dpi, h * 72 / dpi)
            if abs(mb[2] - want[0]) > 0.01 or abs(mb[3] - want[1]) > 0.01:
                print("FAIL %-22s %-8s MediaBox %s, want %s" % (name, mode, mb, want))
                failures += 1
            gw, gh, got = render(pdf, os.path.join(work, "r.ppm"), dpi)
            if gw < w or gh < h:
                print("FAIL %-22s %-8s rendered %dx%d" % (name, mode, gw, gh))
                failures += 1
                continue
            exp = expected_pixels(rgba, w, h, "off" if mode == "off" else "alpha", bg)
            worst, bad = compare(got, gw, exp, w, h)
            status = "ok  " if bad == 0 else "FAIL"
            if bad:
                failures += 1
            print("%s %-22s %-8s max diff %3d, %d samples over %d" % (status, name, mode, worst, bad, TOL))
        if with_im:
            total += 1
            im_pdf = os.path.join(work, "%s_im.pdf" % name)
            with open(png, "rb") as fin, open(im_pdf, "wb") as fout:
                subprocess.run(["magick", "-", "-alpha", "off", "pdf:-"], stdin=fin, stdout=fout, check=True)
            ours_pdf = os.path.join(work, "%s_ours_stdin.pdf" % name)
            with open(png, "rb") as fin, open(ours_pdf, "wb") as fout:
                subprocess.run([tool, "convert", "-", "-alpha", "off", "pdf:-"], stdin=fin, stdout=fout, check=True)
            mb_im = media_box(open(im_pdf, "rb").read())
            mb_us = media_box(open(ours_pdf, "rb").read())
            gw, gh, a = render(im_pdf, os.path.join(work, "a.ppm"), dpi)
            gw2, gh2, b = render(ours_pdf, os.path.join(work, "b.ppm"), dpi)
            same_box = all(abs(x - y) < 0.01 for x, y in zip(mb_im, mb_us))
            worst = 0
            if (gw, gh) == (gw2, gh2):
                worst = max(abs(x - y) for x, y in zip(a, b))
            ok = same_box and (gw, gh) == (gw2, gh2) and worst <= TOL
            if not ok:
                failures += 1
            print("%s %-22s vs-IM    box %s vs %s, max diff %d" % ("ok  " if ok else "FAIL", name, mb_us, mb_im, worst))
    print("%d/%d checks passed" % (total - failures, total))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
