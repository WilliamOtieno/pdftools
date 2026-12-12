#!/usr/bin/env python3
"""Render PDFs with pdftools and with reference renderers and compare pages.

usage: render-compare.py [options] FILE.pdf|DIR...

Every page is rendered by a candidate (pdftools by default) and by each
reference renderer (Ghostscript and poppler's pdftoppm), and the candidate
is compared with every reference. For each page the table shows the mean
absolute difference over the RGB channels (0-255 scale) and the percentage
of pixels whose largest channel difference exceeds --threshold. A directory
argument stands for the *.pdf files in it.

  scripts/render-compare.py tests/fixtures/render
  scripts/render-compare.py --refs-only tests/fixtures/render     # gs vs pdftoppm
  scripts/render-compare.py --pages 1-3 --diff /tmp/diff x.pdf
  scripts/render-compare.py --thresholds tests/fixtures/render/thresholds.txt \\
      --max-mean 2 --max-pct 1 tests/fixtures/render

--refs-only compares Ghostscript (as the candidate) with pdftoppm, which
needs no pdftools build and shows the noise between the references. Any
renderer can be the candidate or a reference: --candidate gs --refs pdftoppm
is the same thing.

Renderers (anti-aliasing on everywhere, otherwise every edge differs):
  pdftools  render IN.pdf --dpi N [--pages RANGE] -o DIR/pdftools-%d.png
  gs        -sDEVICE=png16m -rN -dTextAlphaBits=4 -dGraphicsAlphaBits=4
            -dUseCropBox -dUsePDFX3Profile
  pdftoppm  -r N -png -cropbox (files are named pp-1.png, or pp-01.png for
            10+ pages)

-dUsePDFX3Profile makes gs convert DeviceCMYK through the profile of a PDF/X
output intent, as pdftools does (gs also proofs DeviceRGB and DeviceGray
through it, pdftools doesn't; pdftoppm ignores output intents). Files
without an output intent are not affected.

The references render the CropBox, as viewers do. Left to their defaults
they don't agree: gs keeps the MediaBox size but clips to the CropBox and
pdftoppm ignores the CropBox. --mediabox drops the CropBox flags. Note that
pdftoppm ignores /UserUnit (gs applies it), so such pages differ in size.

Pages that differ in size by at most --size-slack pixels (default 1) are
compared over the common area and get a note; a bigger mismatch fails.

--thresholds FILE sets limits per page, one per line, '#' starts a comment:

  # name        page  ref       max_mean  max_pct
  vector.pdf    *     *         1.5       0.8
  text.pdf      2     pdftoppm  6         4
  images.pdf    7     gs        -         -        ('-' means no limit)
  pages.pdf     6     pdftoppm  skip      skip     (not compared at all)

name is the PDF's file name (with or without .pdf); name, page and ref may
be '*' (name and ref also take fnmatch patterns). The most specific line
wins, a later line wins a tie. Pages no line matches get the --max-mean and
--max-pct limits, when given. The exit status is 1 when any page exceeds
its limits or when any page fails to render (by any renderer), with the
failures listed after the table; without limits the table is only a report.

--diff DIR writes DIR/<name>-p<page>-<ref>.png for every compared page: the
reference faded to light colours, pixels whose difference exceeds the
threshold in red and smaller differences (above a quarter of it) in orange.

The PNG reader is pure Python (zlib plus every filter type; grey, grey+alpha,
RGB, RGBA and palette images, 1-16 bits, alpha composited on white; no
interlacing). The pixel arithmetic runs on big integers and byte strings
rather than per pixel, so an 850x1100 page takes well under a second.
"""
import argparse
import concurrent.futures
import fnmatch
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

RENDERERS = ("pdftools", "gs", "pdftoppm")


# ---------------------------------------------------------------- PNG I/O

_masks = {}


def _lane_masks(n):
    """Big-integer masks for byte-wise (SWAR) addition of n-byte strings."""
    m = _masks.get(n)
    if m is None:
        m = (int.from_bytes(b"\x7f" * n, "little"), int.from_bytes(b"\x80" * n, "little"), (1 << (8 * n)) - 1)
        if len(_masks) > 64:
            _masks.clear()
        _masks[n] = m
    return m


def _add_bytes(x, y, n):
    """Byte-wise x + y mod 256 on n-byte little-endian integers."""
    lo7, hi, _ = _lane_masks(n)
    return ((x & lo7) + (y & lo7)) ^ ((x ^ y) & hi)


def _prefix_sum(data, step):
    """out[i] = data[i] + out[i - step] (mod 256), in log2(n/step) passes."""
    n = len(data)
    x = int.from_bytes(data, "little")
    full = _lane_masks(n)[2]
    shift = step
    while shift < n:
        x = _add_bytes(x, (x << (8 * shift)) & full, n)
        shift *= 2
    return x.to_bytes(n, "little")


def _unfilter_up(f, prior):
    n = len(f)
    return _add_bytes(int.from_bytes(f, "little"), int.from_bytes(prior, "little"), n).to_bytes(n, "little")


def _unfilter_average(f, prior, bpp):
    out = bytearray(f)
    for i in range(min(bpp, len(f))):
        out[i] = (f[i] + (prior[i] >> 1)) & 255
    for i in range(bpp, len(f)):
        out[i] = (f[i] + ((out[i - bpp] + prior[i]) >> 1)) & 255
    return bytes(out)


_FLAT_RUN = re.compile(b"\x00{24,}")


def _unfilter_paeth(f, prior, bpp):
    n = len(f)
    out = bytearray(n)
    # The first pixel has no left or upper-left neighbour: Paeth picks up.
    for i in range(min(bpp, n)):
        out[i] = (f[i] + prior[i]) & 255
    if n <= bpp:
        return bytes(out)
    # Where the row above is flat (up == upper-left), Paeth always picks
    # left, so the filter degenerates to Sub: do those spans as prefix sums.
    flat = (int.from_bytes(prior[bpp:], "little") ^ int.from_bytes(prior[:-bpp], "little")).to_bytes(n - bpp, "little")
    spans = [(m.start() + bpp, m.end() + bpp) for m in _FLAT_RUN.finditer(flat)]
    spans.append((n, n))
    i = bpp
    for start, end in spans:
        while i < start:
            a = out[i - bpp]
            b = prior[i]
            c = prior[i - bpp]
            pa = b - c
            pb = a - c
            pc = pa + pb
            if pa < 0:
                pa = -pa
            if pb < 0:
                pb = -pb
            if pc < 0:
                pc = -pc
            if pa <= pb and pa <= pc:
                p = a
            elif pb <= pc:
                p = b
            else:
                p = c
            out[i] = (f[i] + p) & 255
            i += 1
        if end > start:
            seg = _prefix_sum(bytes(out[start - bpp:start]) + f[start:end], bpp)
            out[start:end] = seg[bpp:]
            i = end
    return bytes(out)


def _unpack_bits(row, depth, width, scale):
    """Expand 1/2/4-bit samples to one byte each (scaled for grey)."""
    per = 8 // depth
    mask = (1 << depth) - 1
    table = [bytes(((v >> (8 - depth * (k + 1))) & mask) * scale for k in range(per)) for v in range(256)]
    return b"".join(table[v] for v in row)[:width]


def read_png(path):
    """Return (width, height, RGB bytes) with any alpha composited on white."""
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("%s: not a PNG file" % path)
    pos = 8
    idat = []
    palette = trns = None
    width = height = depth = ctype = interlace = None
    while pos + 8 <= len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            width, height, depth, ctype, _, _, interlace = struct.unpack(">IIBBBBB", body)
        elif kind == b"PLTE":
            palette = body
        elif kind == b"tRNS":
            trns = body
        elif kind == b"IDAT":
            idat.append(body)
        elif kind == b"IEND":
            break
    if width is None:
        raise ValueError("%s: no IHDR chunk" % path)
    if interlace:
        raise ValueError("%s: interlaced PNGs are not supported" % path)
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(ctype)
    if channels is None or depth not in (1, 2, 4, 8, 16) or (depth < 8 and ctype not in (0, 3)):
        raise ValueError("%s: unsupported PNG colour type %s / depth %s" % (path, ctype, depth))
    raw = zlib.decompress(b"".join(idat))
    bpp = max(1, channels * depth // 8)
    stride = (width * channels * depth + 7) // 8
    if len(raw) < (stride + 1) * height:
        raise ValueError("%s: truncated image data" % path)
    rows = []
    prior = bytes(stride)
    for y in range(height):
        off = y * (stride + 1)
        ftype = raw[off]
        f = raw[off + 1:off + 1 + stride]
        if ftype == 0:
            row = f
        elif ftype == 1:
            row = _prefix_sum(f, bpp)
        elif ftype == 2:
            row = _unfilter_up(f, prior)
        elif ftype == 3:
            row = _unfilter_average(f, prior, bpp)
        elif ftype == 4:
            row = _unfilter_paeth(f, prior, bpp)
        else:
            raise ValueError("%s: bad filter type %d in row %d" % (path, ftype, y))
        rows.append(row)
        prior = row
    if depth == 16:  # keep the high byte of every sample
        rows = [r[0::2] for r in rows]
    elif depth < 8:
        scale = 255 // ((1 << depth) - 1) if ctype == 0 else 1
        rows = [_unpack_bits(r, depth, width, scale) for r in rows]
    pix = b"".join(rows)
    n = width * height
    if ctype == 3:  # palette: expand to RGB(A) through translate tables
        if palette is None:
            raise ValueError("%s: palette image without PLTE" % path)
        pal = palette.ljust(768, b"\x00")
        chans = [pix.translate(bytes(pal[3 * v + k] for v in range(256))) for k in range(3)]
        alpha = None
        if trns:
            alpha = pix.translate(bytes(trns[v] if v < len(trns) else 255 for v in range(256)))
    elif ctype in (0, 4):
        grey = pix[0::channels]
        chans = [grey, grey, grey]
        alpha = pix[1::2] if ctype == 4 else None
    else:
        chans = [pix[k::channels] for k in range(3)]
        alpha = pix[3::4] if ctype == 6 else None
    if alpha is not None and alpha.count(255) != n:
        chans = _composite_on_white(chans, alpha)
    out = bytearray(3 * n)
    for k in range(3):
        out[k::3] = chans[k]
    return width, height, bytes(out)


def _composite_on_white(chans, alpha):
    # Fully transparent pixels become white in one pass; the (usually few)
    # partially transparent ones are blended one by one.
    clear = alpha.translate(bytes(255 if v == 0 else 0 for v in range(256)))
    n = len(alpha)
    cl = int.from_bytes(clear, "little")
    chans = [bytearray((int.from_bytes(c, "little") | cl).to_bytes(n, "little")) for c in chans]
    for m in re.finditer(b"[\x01-\xfe]", alpha):
        i = m.start()
        a = alpha[i]
        for c in chans:
            c[i] = (c[i] * a + 255 * (255 - a) + 127) // 255
    return [bytes(c) for c in chans]


def write_png(path, width, height, rgb):
    """Write 8-bit RGB pixels as a PNG (filter type 0 on every row)."""
    stride = 3 * width
    raw = b"".join(b"\x00" + rgb[y * stride:(y + 1) * stride] for y in range(height))

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    with open(path, "wb") as fh:
        fh.write(b"\x89PNG\r\n\x1a\n")
        fh.write(chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)))
        fh.write(chunk(b"IDAT", zlib.compress(raw, 6)))
        fh.write(chunk(b"IEND", b""))


# ------------------------------------------------------------ comparison

def crop(rgb, width, cw, ch):
    if cw == width:
        return rgb[:3 * cw * ch]
    return b"".join(rgb[3 * y * width:3 * (y * width + cw)] for y in range(ch))


def abs_diff(a, b):
    """Byte-wise |a - b| of two equally long byte strings."""
    n = len(a)
    wa = bytearray(2 * n)
    wb = bytearray(2 * n)
    wa[0::2] = a
    wb[0::2] = b
    lanes_ff = int.from_bytes(b"\xff\x00" * n, "little")
    lanes_1 = int.from_bytes(b"\x01\x00" * n, "little")
    # Every 16-bit lane holds 256 + a - b, so nothing borrows across lanes.
    d = (int.from_bytes(wa, "little") | (lanes_1 << 8)) - int.from_bytes(wb, "little")
    ge = (d >> 8) & lanes_1            # 1 where a >= b
    low = d & lanes_ff                 # (a - b) mod 256
    neg = (low ^ lanes_ff) + lanes_1   # 256 - low
    res = neg ^ ((neg ^ low) & (ge * 0xFFFF))
    return res.to_bytes(2 * n, "little")[0::2]


def compare(a, b, threshold, want_diff):
    """Mean |difference| over RGB, % of pixels over threshold, diff tiers."""
    d = abs_diff(a, b)
    npix = len(a) // 3
    mean = sum(d) / float(len(d)) if d else 0.0
    minor = max(1, threshold // 4)
    # Per channel: 0 = same, 1 = small difference, 3 = above the threshold;
    # OR-ing the channels gives the pixel's tier.
    tiers = bytes(3 if v > threshold else (1 if v > minor else 0) for v in range(256))
    t = [int.from_bytes(d[k::3].translate(tiers), "little") for k in range(3)]
    tier = (t[0] | t[1] | t[2]).to_bytes(npix, "little")
    over = tier.count(3)
    pct = 100.0 * over / npix if npix else 0.0
    return mean, pct, (tier if want_diff else None)


def diff_image(ref, tier):
    n = len(tier)
    keep = int.from_bytes(tier.translate(bytes(255 if v == 0 else 0 for v in range(256))), "little")
    faded = bytes(255 - (255 - v) // 4 for v in range(256))
    colours = ((255, 255), (160, 0), (0, 0))  # (orange, red) per channel
    out = bytearray(3 * n)
    for k in range(3):
        base = int.from_bytes(ref[k::3].translate(faded), "little") & keep
        paint = tier.translate(bytes(colours[k][0] if v == 1 else colours[k][1] if v == 3 else 0 for v in range(256)))
        out[k::3] = (base | int.from_bytes(paint, "little")).to_bytes(n, "little")
    return bytes(out)


def compare_job(job):
    """Compare one page pair; runs in a worker process."""
    cand_png, ref_png, threshold, slack, diff_path = job
    try:
        wa, ha, a = read_png(cand_png)
        wb, hb, b = read_png(ref_png)
    except (OSError, ValueError, zlib.error) as e:
        return {"error": "cannot read PNG: %s" % e}
    note = ""
    if (wa, ha) != (wb, hb):
        note = "size %dx%d vs %dx%d" % (wa, ha, wb, hb)
        if abs(wa - wb) > slack or abs(ha - hb) > slack:
            return {"error": note, "note": note}
    cw, ch = min(wa, wb), min(ha, hb)
    a = crop(a, wa, cw, ch)
    b = crop(b, wb, cw, ch)
    mean, pct, tier = compare(a, b, threshold, diff_path is not None)
    if diff_path:
        write_png(diff_path, cw, ch, diff_image(b, tier))
    return {"mean": mean, "pct": pct, "note": note}


# ------------------------------------------------------------- rendering

def parse_ranges(spec, count):
    """pdftk-style page ranges ("1-3,5", "4-end", "end") -> sorted pages."""
    pages = set()
    for part in spec.replace(" ", ",").split(","):
        if not part:
            continue
        lo, sep, hi = part.partition("-")
        try:
            a = count if lo == "end" else int(lo)
            b = a if not sep else (count if hi in ("end", "") else int(hi))
        except ValueError:
            raise SystemExit("bad page range %r" % part)
        if a > b:
            a, b = b, a
        pages.update(p for p in range(a, b + 1) if 1 <= p <= count)
    return sorted(pages)


def runs(pages):
    """Sorted page numbers -> list of (first, last) contiguous runs."""
    out = []
    for p in pages:
        if out and p == out[-1][1] + 1:
            out[-1][1] = p
        else:
            out.append([p, p])
    return [tuple(r) for r in out]


def page_count(pdf):
    if shutil.which("pdfinfo"):
        r = subprocess.run(["pdfinfo", pdf], capture_output=True)
        m = re.search(rb"^Pages:\s+(\d+)", r.stdout, re.M)
        if m:
            return int(m.group(1))
    if shutil.which("gs"):
        ps = "(%s) (r) file runpdfbegin pdfpagecount = quit" % pdf.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
        r = subprocess.run(["gs", "-q", "-dNODISPLAY", "-dNOSAFER", "-dBATCH", "-c", ps], capture_output=True)
        m = re.match(rb"\s*(\d+)", r.stdout)
        if m:
            return int(m.group(1))
    return None


def render(tool, pdftools, pdf, outdir, dpi, pages, mediabox=False):
    """Render the pages (None = all) into outdir; return ({page: png}, log)."""
    os.makedirs(outdir, exist_ok=True)
    log = []
    found = {}
    if tool == "pdftools":
        cmd = [pdftools, "render", pdf, "--dpi", str(dpi)]
        if pages:
            cmd += ["--pages", ",".join("%d-%d" % r if r[0] != r[1] else str(r[0]) for r in runs(pages))]
        cmds = [cmd + ["-o", os.path.join(outdir, "pdftools-%d.png")]]
        pattern = re.compile(r"pdftools-(\d+)\.png$")
    elif tool == "gs":
        cmd = ["gs", "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sstdout=%stderr", "-sDEVICE=png16m", "-r%d" % dpi,
               "-dTextAlphaBits=4", "-dGraphicsAlphaBits=4", "-dUsePDFX3Profile"] + ([] if mediabox else ["-dUseCropBox"])
        if pages:
            cmd.append("-sPageList=" + ",".join("%d-%d" % r if r[0] != r[1] else str(r[0]) for r in runs(pages)))
        cmds = [cmd + ["-sOutputFile=" + os.path.join(outdir, "gs-%d.png"), pdf]]
        pattern = re.compile(r"gs-(\d+)\.png$")
    else:
        base = ["pdftoppm", "-r", str(dpi), "-png"] + ([] if mediabox else ["-cropbox"])
        if pages:
            cmds = [base + ["-f", str(a), "-l", str(b), pdf, os.path.join(outdir, "pp")] for a, b in runs(pages)]
        else:
            cmds = [base + [pdf, os.path.join(outdir, "pp")]]
        pattern = re.compile(r"pp-0*(\d+)\.png$")
    status = 0
    for cmd in cmds:
        try:
            r = subprocess.run(cmd, capture_output=True)
        except OSError as e:
            return {}, ["%s: %s" % (tool, e)], 127
        text = (r.stdout + r.stderr).decode("utf-8", "replace").strip()
        if text:
            log.append(text)
        status = status or r.returncode
    for name in os.listdir(outdir):
        m = pattern.match(name)
        if m:
            found[int(m.group(1))] = os.path.join(outdir, name)
    if tool == "gs" and pages:  # gs numbers its output files 1, 2, ... in page order
        found = {pages[k - 1]: path for k, path in found.items() if k <= len(pages)}
    return found, log, status


# ------------------------------------------------------------ thresholds

def load_thresholds(path):
    rules = []
    with open(path) as fh:
        for lineno, line in enumerate(fh, 1):
            line = line.split("#", 1)[0].split()
            if not line:
                continue
            if len(line) != 5:
                raise SystemExit("%s:%d: expected 'name page ref max_mean max_pct'" % (path, lineno))
            name, page, ref, mean, pct = line
            try:
                if "skip" in (mean, pct):
                    limits = "skip"
                else:
                    limits = tuple(None if v == "-" else float(v) for v in (mean, pct))
                page = None if page == "*" else int(page)
            except ValueError:
                raise SystemExit("%s:%d: bad number" % (path, lineno))
            if name.endswith(".pdf"):
                name = name[:-4]
            specificity = (name != "*") + (page is not None) + (ref != "*")
            rules.append((specificity, lineno, name, page, ref, limits))
    return rules


def limits_for(rules, defaults, name, page, ref):
    stem = name[:-4] if name.endswith(".pdf") else name
    best = None
    for rule in rules:
        spec, lineno, rname, rpage, rref, limits = rule
        if fnmatch.fnmatchcase(stem, rname) and rpage in (None, page) and fnmatch.fnmatchcase(ref, rref):
            if best is None or (spec, lineno) >= best[:2]:
                best = rule
    return best[5] if best else defaults


# ------------------------------------------------------------------ main

def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("files", nargs="+", help="PDF files or directories of PDFs")
    ap.add_argument("--pdftools", help="pdftools binary (default: zig-out/bin/pdftools, else PATH)")
    ap.add_argument("--candidate", choices=RENDERERS, default="pdftools", help="renderer under test")
    ap.add_argument("--refs", help="comma-separated reference renderers (default: gs,pdftoppm)")
    ap.add_argument("--refs-only", action="store_true", help="compare gs with pdftoppm")
    ap.add_argument("--dpi", type=int, default=100)
    ap.add_argument("--pages", help="pdftk-style page ranges, e.g. 1-3,5 or 2-end")
    ap.add_argument("--threshold", type=int, default=64, help="channel difference that counts a pixel as different")
    ap.add_argument("--thresholds", metavar="FILE", help="per-page limits (see above)")
    ap.add_argument("--max-mean", type=float, help="default limit for the mean difference")
    ap.add_argument("--max-pct", type=float, help="default limit for the percentage of different pixels")
    ap.add_argument("--size-slack", type=int, default=1, help="tolerated page size mismatch in pixels")
    ap.add_argument("--mediabox", action="store_true", help="let the references render the MediaBox")
    ap.add_argument("--diff", metavar="DIR", help="write diff images here")
    ap.add_argument("--work", metavar="DIR", help="keep the rendered pages in DIR (default: a temporary directory)")
    ap.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 1)
    args = ap.parse_args()

    candidate = "gs" if args.refs_only else args.candidate
    if args.refs_only and not args.refs:
        refs = ["pdftoppm"]
    elif args.refs:
        refs = [r for r in args.refs.split(",") if r]
    else:
        refs = [r for r in ("gs", "pdftoppm") if r != candidate]
    for r in refs:
        if r not in RENDERERS or r == candidate:
            raise SystemExit("bad reference %r (candidate is %s)" % (r, candidate))

    pdftools = args.pdftools
    if not pdftools:
        local = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "zig-out", "bin", "pdftools")
        pdftools = os.path.normpath(local) if os.path.exists(local) else (shutil.which("pdftools") or "pdftools")
    for tool in [candidate] + refs:
        exe = pdftools if tool == "pdftools" else tool
        if not (os.path.exists(exe) or shutil.which(exe)):
            raise SystemExit("%s not found" % exe)

    pdfs = []
    for f in args.files:
        if os.path.isdir(f):
            pdfs += sorted(os.path.join(f, n) for n in os.listdir(f) if n.lower().endswith(".pdf"))
        else:
            pdfs.append(f)
    rules = load_thresholds(args.thresholds) if args.thresholds else []
    defaults = (args.max_mean, args.max_pct)
    checking = bool(rules) or args.max_mean is not None or args.max_pct is not None
    if args.diff:
        os.makedirs(args.diff, exist_ok=True)

    work = args.work or tempfile.mkdtemp(prefix="render-compare-")
    try:
        status = run(args, pdfs, candidate, refs, pdftools, work, rules, defaults, checking)
    finally:
        if not args.work:
            shutil.rmtree(work, ignore_errors=True)
    sys.exit(status)


def run(args, pdfs, candidate, refs, pdftools, work, rules, defaults, checking):
    tools = [candidate] + refs
    renders = {}
    expected = {}
    with concurrent.futures.ThreadPoolExecutor(max(1, args.jobs)) as pool:
        counts = {pdf: pool.submit(page_count, pdf) for pdf in pdfs}
        for pdf in pdfs:
            count = counts[pdf].result()
            pages = parse_ranges(args.pages, count or 9999) if args.pages else None
            expected[pdf] = pages if pages is not None else (list(range(1, count + 1)) if count else None)
            outbase = os.path.join(work, "%03d-%s" % (pdfs.index(pdf), os.path.splitext(os.path.basename(pdf))[0]))
            for tool in tools:
                renders[pdf, tool] = pool.submit(render, tool, pdftools, os.path.abspath(pdf),
                                                 os.path.join(outbase, tool), args.dpi, pages, args.mediabox)
        renders = {k: v.result() for k, v in renders.items()}

    failures = []
    logs = []
    jobs = []
    rows = []
    for pdf in pdfs:
        name = os.path.basename(pdf)
        stem = os.path.splitext(name)[0]
        pages = expected[pdf]
        if pages is None:  # unknown page count: whatever anybody rendered
            pages = sorted(set().union(*(renders[pdf, t][0].keys() for t in tools)))
        for tool in tools:
            found, log, code = renders[pdf, tool]
            if log or code:
                logs.append("%s on %s (exit %d):\n  %s" % (tool, name, code, "\n  ".join("\n".join(log).splitlines()[:20])))
        for page in pages:
            cand = renders[pdf, candidate][0].get(page)
            for ref in refs:
                refpng = renders[pdf, ref][0].get(page)
                row = {"name": name, "page": page, "ref": ref}
                rows.append(row)
                row["limits"] = limits_for(rules, defaults, name, page, ref) if checking else (None, None)
                if row["limits"] == "skip":
                    continue
                missing = [t for t, p in ((candidate, cand), (ref, refpng)) if p is None]
                if missing:
                    row["error"] = "not rendered by " + " and ".join(missing)
                    continue
                diff_path = None
                if args.diff:
                    diff_path = os.path.join(args.diff, "%s-p%d-%s.png" % (stem, page, ref))
                jobs.append((row, (cand, refpng, args.threshold, args.size_slack, diff_path)))

    if jobs:
        if args.jobs > 1 and len(jobs) > 1:
            with concurrent.futures.ProcessPoolExecutor(args.jobs) as pool:
                results = list(pool.map(compare_job, [j for _, j in jobs]))
        else:
            results = [compare_job(j) for _, j in jobs]
        for (row, _), res in zip(jobs, results):
            row.update(res)

    width = max([len(r["name"]) for r in rows] + [4])
    print("candidate: %s, %d dpi, pixel threshold %d" % (candidate, args.dpi, args.threshold))
    print("%-*s %5s  %-9s %7s %7s  %s" % (width, "file", "page", "reference", "mean", "pct", "note"))
    for row in rows:
        verdict = ""
        if row["limits"] == "skip":
            print("%-*s %5d  %-9s %7s %7s  %s" % (width, row["name"], row["page"], row["ref"], "-", "-", "skipped"))
            continue
        if "error" in row:
            failures.append("%s page %d vs %s: %s" % (row["name"], row["page"], row["ref"], row["error"]))
            print("%-*s %5d  %-9s %7s %7s  %s" % (width, row["name"], row["page"], row["ref"], "-", "-", "FAIL " + row["error"]))
            continue
        if checking:
            max_mean, max_pct = row["limits"]
            over = []
            if max_mean is not None and row["mean"] > max_mean:
                over.append("mean %.2f > %g" % (row["mean"], max_mean))
            if max_pct is not None and row["pct"] > max_pct:
                over.append("pct %.2f > %g" % (row["pct"], max_pct))
            if over:
                verdict = "FAIL " + ", ".join(over)
                failures.append("%s page %d vs %s: %s" % (row["name"], row["page"], row["ref"], ", ".join(over)))
        note = "  ".join(x for x in (row.get("note", ""), verdict) if x)
        print("%-*s %5d  %-9s %7.2f %7.2f  %s" % (width, row["name"], row["page"], row["ref"], row["mean"], row["pct"], note))
    if logs:
        print("\nrenderer messages:")
        for entry in logs:
            print(entry)
    if failures:
        print("\n%d failure%s:" % (len(failures), "" if len(failures) == 1 else "s"))
        for f in failures:
            print("  " + f)
        return 1
    return 0


if __name__ == "__main__":
    main()
