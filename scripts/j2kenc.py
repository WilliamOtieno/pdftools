"""A small JPEG 2000 encoder for the test fixtures of make_jpx_fixtures.py.

It makes what no available encoder does: HTJ2K code-blocks with HT
SigProp and MagRef passes, placeholder passes, several HT sets and quality
layers, and tile-components mixing HT and Part 1 code-blocks (ITU-T T.814),
and the JPEG 2000 Part 2 (ITU-T T.801) transforms and marker segments.
Pictures are small, so everything is plain Python and slow.

The codestream has one tile and LRCP packets with the largest precincts.
Code-blocks are coded with either block coder: the HT coder (T.814 Annex F,
the informative encoder) or the Part 1 MQ coder (T.800 Annexes C and D, one
codeword segment). Wavelets, component transforms and quantisation are the
caller's: encode() takes the subbands of each component.

encode_p2() makes Part 2 codestreams from component planes: wavelet
kernels from ATK marker segments, arbitrary decompositions (DFS, ADS),
code-block anchor points, single sample overlap within and across tiles,
variable deadzones, trellis coded quantisation, visual masking, precinct
quantisation (QPD), arbitrary regions of interest, deep components and
the component marker segments (MCT, MCC, MCO, CBD, NLT, DCO) around the
caller's component transforms (helpers below do the forward ones). It
returns, besides the codestream, a model of the decoding: the quantised
coefficients dequantised and transformed back in floating point the way
jpx.zig does, for the references of lossy codestreams.
"""
import ast
import os
import struct

HERE = os.path.dirname(os.path.abspath(__file__))


def bitlen(v):
    return v.bit_length()


# --------------------------------------------------------- HT block coder

def _load_vlc():
    """The CxtVLC tables (T.814 Annex C) from htj2k.zig, as tuples
    (c, rho, uoff, ek, e1, w, lw)."""
    path = os.path.join(os.path.dirname(HERE), "src", "pdf", "render", "htj2k.zig")
    with open(path) as fh:
        src = fh.read()
    tables = []
    for name in ("cxt_vlc_0", "cxt_vlc_1"):
        body = src[src.index("const %s = [_]u32{" % name):]
        body = body[body.index("{") + 1:body.index("};")]
        vals = [int(v, 16) for v in body.replace(",", " ").split()]
        tables.append([(v & 7, v >> 3 & 15, v >> 7 & 1, v >> 8 & 15, v >> 12 & 15, v >> 16 & 0x7F, v >> 23 & 7) for v in vals])
    return tables


VLC = None


def _vlc_encoder(table):
    """(c, rho, eps) -> (w, lw, ek): the codeword with the most known EMB
    bits (T.814 F.3)."""
    out = {}
    for c, rho, uoff, ek, e1, w, lw in table:
        for eps in range(16):
            if eps & ~rho or (eps != 0) != (uoff == 1) or e1 != eps & ek:
                continue
            key = (c, rho, eps)
            if key not in out or bin(ek).count("1") > bin(out[key][2]).count("1"):
                out[key] = (w, lw, ek)
    return out


class _Stuffed:
    """MagSgn and SigProp packing: LSB first, 7 bits after an FF byte."""

    def __init__(self):
        self.buf = bytearray()
        self.tmp = 0
        self.bits = 0
        self.max = 8

    def emit(self, val, n):
        for _ in range(n):
            self.tmp |= (val & 1) << self.bits
            val >>= 1
            self.bits += 1
            if self.bits == self.max:
                self.buf.append(self.tmp)
                self.max = 7 if self.tmp == 0xFF else 8
                self.tmp = 0
                self.bits = 0

    def term_ms(self):
        if self.bits > 0:
            while self.bits < self.max:
                self.tmp |= 1 << self.bits
                self.bits += 1
            if self.tmp != 0xFF:
                self.buf.append(self.tmp)
        elif self.max == 7:
            self.buf.pop()
        return bytes(self.buf)


class _Backward:
    """VLC and MagRef packing (written forwards, reversed later)."""

    def __init__(self, vlc):
        if vlc:
            self.bits, self.tmp, self.buf, self.last = 4, 15, bytearray([255]), 255
        else:
            self.bits, self.tmp, self.buf, self.last = 0, 0, bytearray(), 255

    def emit(self, cwd, n):
        for _ in range(n):
            self.tmp |= (cwd & 1) << self.bits
            cwd >>= 1
            self.bits += 1
            if self.last > 0x8F and self.tmp == 0x7F:
                self.bits += 1
            if self.bits == 8:
                self.buf.append(self.tmp)
                self.last = self.tmp
                self.tmp = 0
                self.bits = 0


MEL_E = [0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 4, 5]


class _Mel:
    def __init__(self):
        self.k = 0
        self.run = 0
        self.t = 1 << MEL_E[0]
        self.buf = bytearray()
        self.rem = 8
        self.tmp = 0

    def bit(self, b):
        self.tmp = 2 * self.tmp + b
        self.rem -= 1
        if self.rem == 0:
            self.buf.append(self.tmp)
            self.rem = 7 if self.tmp == 0xFF else 8
            self.tmp = 0

    def encode(self, s):
        if s == 0:
            self.run += 1
            if self.run >= self.t:
                self.bit(1)
                self.run = 0
                self.k = min(12, self.k + 1)
                self.t = 1 << MEL_E[self.k]
        else:
            self.bit(0)
            e = MEL_E[self.k]
            while e > 0:
                e -= 1
                self.bit((self.run >> e) & 1)
            self.run = 0
            self.k = max(0, self.k - 1)
            self.t = 1 << MEL_E[self.k]

    def term(self):
        if self.run > 0:
            self.bit(1)


def _uvlc(u):
    """U-VLC (prefix, suffix, extension) as (codeword, length) pairs."""
    if u == 0:
        return (0, 0), (0, 0), (0, 0)
    if u == 1:
        return (1, 1), (0, 0), (0, 0)
    if u == 2:
        return (2, 2), (0, 0), (0, 0)
    if u <= 4:
        return (4, 3), (u - 3, 1), (0, 0)
    v = u - 5
    if v < 28:
        return (0, 3), (v, 5), (0, 0)
    return (0, 3), (28 + (v - 28) % 4, 5), ((v - 28) // 4, 4)


def ht_cleanup(mags, signs, w, h):
    """HT cleanup segment for magnitudes (row-major lists) at its bit-plane."""
    global VLC
    if VLC is None:
        t0, t1 = _load_vlc()
        VLC = (_vlc_encoder(t0), _vlc_encoder(t1))
    qw, qh = (w + 1) // 2, (h + 1) // 2

    def at(x, y):
        if x < w and y < h:
            return mags[y * w + x], signs[y * w + x]
        return 0, 0

    ms = _Stuffed()
    mel = _Mel()
    vlc = _Backward(True)
    sig_prev = [0] * (2 * qw + 2)
    e_prev = [0] * (2 * qw + 2)
    for qy in range(qh):
        first = qy == 0
        enc = VLC[0] if first else VLC[1]
        sig_cur = [0] * (2 * qw + 2)
        e_cur = [0] * (2 * qw + 2)
        left = 0
        for qx0 in range(0, qw, 2):
            quads = []
            for qx in range(qx0, min(qx0 + 2, qw)):
                samples = []
                rho = 0
                for j in range(4):
                    mu, s = at(2 * qx + (j >> 1), 2 * qy + (j & 1))
                    e = bitlen(2 * mu - 1) if mu else 0
                    v = s + 2 * (mu - 1) if mu else 0
                    samples.append((mu, e, v))
                    if mu:
                        rho |= 1 << j
                if first:
                    c = ((left & 1) | (left >> 1 & 1)) + 2 * (left >> 2 & 1) + 4 * (left >> 3 & 1)
                else:
                    col = 2 * qx
                    c = (sig_prev[col] | sig_prev[col + 1]) + 2 * ((left >> 2 & 1) | (left >> 3 & 1)) + 4 * (sig_prev[col + 2] | sig_prev[col + 3])
                kappa = 1
                if not first and bin(rho).count("1") > 1:
                    col = 2 * qx
                    kappa = max(1, max(e_prev[col:col + 4]) - 1)
                emax = max(s[1] for s in samples)
                big_u = max(emax, kappa)
                u = big_u - kappa if rho else 0
                eps = 0
                if u > 0:
                    for j in range(4):
                        if samples[j][1] == emax and rho >> j & 1:
                            eps |= 1 << j
                quads.append(dict(rho=rho, c=c, u=u, U=big_u, eps=eps, samples=samples, qx=qx))
                for j in (1, 3):
                    sx = 2 * qx + (j >> 1)
                    if rho >> j & 1:
                        sig_cur[sx + 1] = 1
                        e_cur[sx + 1] = samples[j][1]
                left = rho
            # MEL and CxtVLC.
            for q in quads:
                if q["c"] == 0:
                    mel.encode(1 if q["rho"] else 0)
                    if not q["rho"]:
                        q["ek"] = 0
                        continue
                cw, lw, ek = enc[(q["c"], q["rho"], q["eps"])]
                q["ek"] = ek
                vlc.emit(cw, lw)
            # U-VLC.
            uo = [q["u"] > 0 for q in quads]
            codes = [_uvlc(q["u"]) for q in quads]
            if first and len(quads) == 2 and all(uo):
                pair = 1 if min(q["u"] for q in quads) > 2 else 0
                mel.encode(pair)
                if pair:
                    codes = [_uvlc(q["u"] - 2) for q in quads]
                elif quads[0]["u"] > 2:
                    codes[1] = ((quads[1]["u"] - 1, 1), (0, 0), (0, 0))
            for part in range(3):
                for code in codes:
                    vlc.emit(*code[part])
            # MagSgn.
            for q in quads:
                for j in range(4):
                    if not q["rho"] >> j & 1:
                        continue
                    m = q["U"] - (q["ek"] >> j & 1)
                    ms.emit(q["samples"][j][2], m)
        sig_prev, e_prev = sig_cur, e_cur
    mel.term()
    msb = ms.term_ms()
    # termMELandVLCPackers
    mel.tmp = (mel.tmp << mel.rem) & 0xFF
    mel_mask = (0xFF << mel.rem) & 0xFF
    vlc_mask = 0xFF >> (8 - vlc.bits) if vlc.bits else 0
    if mel_mask | vlc_mask:
        fuse = mel.tmp | vlc.tmp
        if ((fuse ^ mel.tmp) & mel_mask) | ((fuse ^ vlc.tmp) & vlc_mask) == 0 and fuse != 0xFF:
            mel.buf.append(fuse)
        else:
            mel.buf.append(mel.tmp)
            vlc.buf.append(vlc.tmp)
    seg = bytearray(msb + bytes(mel.buf) + bytes(reversed(vlc.buf)))
    scup = len(mel.buf) + len(vlc.buf)
    assert 2 <= scup <= 4079, scup
    seg[-1] = scup >> 4
    seg[-2] = (seg[-2] & 0xF0) | (scup & 0x0F)
    return bytes(seg)


def ht_refinement(mags, signs, w, h, magref=True, vsc=False):
    """HT refinement segment for the bit-plane below the cleanup's: `mags`
    are the magnitudes at that lower plane (the cleanup's times two plus
    the new bit)."""
    sig = [1 if m >> 1 else 0 for m in mags]
    r = [0] * (w * h)
    sp = _Stuffed()

    def sigma(x, y):
        return sig[y * w + x] if 0 <= x < w and 0 <= y < h else 0

    def newly(x, y):
        return r[y * w + x] if 0 <= x < w and 0 <= y < h else 0

    for y0 in range(0, h, 4):
        y1 = min(y0 + 4, h)
        for x0 in range(0, w, 4):
            x1 = min(x0 + 4, w)
            visited = []
            for x in range(x0, x1):
                for y in range(y0, y1):
                    if sig[y * w + x]:
                        continue
                    mbr = 0
                    for dx, dy in ((-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0)):
                        mbr |= sigma(x + dx, y + dy)
                    if not (vsc and y == y0 + 3):
                        for dx in (-1, 0, 1):
                            mbr |= sigma(x + dx, y + 1)
                    mbr |= newly(x - 1, y - 1) | newly(x - 1, y) | newly(x, y - 1)
                    if y + 1 < y1:
                        mbr |= newly(x - 1, y + 1)
                    if y == y0:
                        mbr |= newly(x + 1, y - 1)
                    if mbr:
                        bit = mags[y * w + x] & 1
                        sp.emit(bit, 1)
                        if bit:
                            r[y * w + x] = 1
                            visited.append((x, y))
            for x in range(x0, x1):
                for y in range(y0, y1):
                    if r[y * w + x]:
                        sp.emit(signs[y * w + x], 1)
    if not magref:
        if sp.tmp != 0:
            sp.buf.append(sp.tmp)
            sp.max = 7 if sp.tmp == 0xFF else 8
        if sp.max == 7:
            sp.buf.append(0)
        return bytes(sp.buf)
    mr = _Backward(False)
    for y0 in range(0, h, 4):
        for x in range(w):
            for y in range(y0, min(y0 + 4, h)):
                if sig[y * w + x]:
                    mr.emit(mags[y * w + x] & 1, 1)
    # termSPandMRPackers
    sp_mask = 0xFF >> (8 - sp.bits) if sp.bits else 0
    sp_mask |= (1 << sp.max) & 0x80
    mr_mask = 0xFF >> (8 - mr.bits) if mr.bits else 0
    if sp_mask | mr_mask:
        fuse = sp.tmp | mr.tmp
        if ((fuse ^ sp.tmp) & sp_mask) | ((fuse ^ mr.tmp) & mr_mask) == 0:
            sp.buf.append(fuse)
        else:
            sp.buf.append(sp.tmp)
            mr.buf.append(mr.tmp)
    return bytes(sp.buf) + bytes(reversed(mr.buf))


def ht_block(values, w, h, plan, vsc=False):
    """Coding passes of an HT code-block: values are the signed quantised
    samples, `plan` a dict with p0 (placeholder sets), sets (HT sets) and
    z (passes in the last set, 1 to 3), and refine_all (whether earlier
    sets carry refinement segments). Returns the number of coded
    bit-planes (Mb less the missing ones) and the bytes of each pass (a
    segment's bytes all in its first pass)."""
    sets = plan.get("sets", 1)
    z = plan.get("z", 1)
    p0 = plan.get("p0", 0)
    mags = [abs(v) for v in values]
    signs = [1 if v < 0 else 0 for v in values]
    base = 1 if z > 1 else 0
    passes = [b""] * (3 * p0)
    for s in range(sets):
        plane = base + (sets - 1 - s)
        passes.append(ht_cleanup([m >> plane for m in mags], signs, w, h))
        last = s == sets - 1
        if last and z == 1:
            break
        if plane == 0:
            # Nothing below plane 0 to refine.
            passes += [b"", b""]
            continue
        nz = z if last else 3
        if not last and not plan.get("refine_all"):
            passes += [b"", b""]
            continue
        ref = ht_refinement([m >> (plane - 1) for m in mags], signs, w, h, magref=nz == 3, vsc=vsc)
        passes.append(ref)
        if nz == 3:
            passes.append(b"")
    # The last set's cleanup is at plane `base`: numbps - 1 - P0 - s.
    return base + sets + p0, passes


# ------------------------------------------------- Part 1 (MQ) block coder

QE = [
    (0x5601, 1, 1, 1), (0x3401, 2, 6, 0), (0x1801, 3, 9, 0), (0x0AC1, 4, 12, 0), (0x0521, 5, 29, 0),
    (0x0221, 38, 33, 0), (0x5601, 7, 6, 1), (0x5401, 8, 14, 0), (0x4801, 9, 14, 0), (0x3801, 10, 14, 0),
    (0x3001, 11, 17, 0), (0x2401, 12, 18, 0), (0x1C01, 13, 20, 0), (0x1601, 29, 21, 0), (0x5601, 15, 14, 1),
    (0x5401, 16, 14, 0), (0x5101, 17, 15, 0), (0x4801, 18, 16, 0), (0x3801, 19, 17, 0), (0x3401, 20, 18, 0),
    (0x3001, 21, 19, 0), (0x2801, 22, 19, 0), (0x2401, 23, 20, 0), (0x2201, 24, 21, 0), (0x1C01, 25, 22, 0),
    (0x1801, 26, 23, 0), (0x1601, 27, 24, 0), (0x1401, 28, 25, 0), (0x1201, 29, 26, 0), (0x1101, 30, 27, 0),
    (0x0AC1, 31, 28, 0), (0x09C1, 32, 29, 0), (0x08A1, 33, 30, 0), (0x0521, 34, 31, 0), (0x0441, 35, 32, 0),
    (0x02A1, 36, 33, 0), (0x0221, 37, 34, 0), (0x0141, 38, 35, 0), (0x0111, 39, 36, 0), (0x0085, 40, 37, 0),
    (0x0049, 41, 38, 0), (0x0025, 42, 39, 0), (0x0015, 43, 40, 0), (0x0009, 44, 41, 0), (0x0005, 45, 42, 0),
    (0x0001, 45, 43, 0), (0x5601, 46, 46, 0),
]


class Mq:
    """MQ encoder (T.800 C.2)."""

    def __init__(self):
        self.a = 0x8000
        self.c = 0
        self.ct = 12
        self.out = bytearray([0])  # out[0] stands for the byte before the data
        self.reset()

    def reset(self):
        self.st = [0] * 19
        self.mps = [0] * 19
        self.st[0] = 4
        self.st[17] = 3
        self.st[18] = 46

    def _byteout(self):
        if self.out[-1] == 0xFF:
            self.out.append((self.c >> 20) & 0xFF)
            self.c &= 0xFFFFF
            self.ct = 7
        elif self.c & 0x8000000 == 0:
            self.out.append((self.c >> 19) & 0xFF)
            self.c &= 0x7FFFF
            self.ct = 8
        else:
            self.out[-1] += 1
            if self.out[-1] == 0xFF:
                self.c &= 0x7FFFFFF
                self.out.append((self.c >> 20) & 0xFF)
                self.c &= 0xFFFFF
                self.ct = 7
            else:
                self.out.append((self.c >> 19) & 0xFF)
                self.c &= 0x7FFFF
                self.ct = 8

    def _renorm(self):
        while self.a & 0x8000 == 0:
            self.a <<= 1
            self.c <<= 1
            self.ct -= 1
            if self.ct == 0:
                self._byteout()

    def encode(self, cx, d):
        qe, nmps, nlps, switch = QE[self.st[cx]]
        self.a -= qe
        if d == self.mps[cx]:
            if self.a & 0x8000 == 0:
                if self.a < qe:
                    self.a = qe
                else:
                    self.c += qe
                self.st[cx] = nmps
                self._renorm()
            else:
                self.c += qe
        else:
            if self.a < qe:
                self.c += qe
            else:
                self.a = qe
            if switch:
                self.mps[cx] ^= 1
            self.st[cx] = nlps
            self._renorm()

    def flush(self):
        temp = self.c + self.a
        self.c |= 0xFFFF
        if self.c >= temp:
            self.c -= 0x8000
        self.c <<= self.ct
        self._byteout()
        self.c <<= self.ct
        self._byteout()
        assert self.out[0] == 0
        data = bytes(self.out[1:])
        # The first byte out stands for the byte before the data (a carry
        # into it cannot happen) and a trailing FF is dropped.
        if data.endswith(b"\xff"):
            data = data[:-1]
        return data


def _zc(h, v, d, orient):
    if orient == 1:
        h, v = v, h
    if orient == 3:
        hv = h + v
        if d >= 3:
            return 8
        if d == 2:
            return 7 if hv >= 1 else 6
        if d == 1:
            return 5 if hv >= 2 else 4 if hv == 1 else 3
        return 2 if hv >= 2 else 1 if hv == 1 else 0
    if h == 2:
        return 8
    if h == 1:
        return 7 if v >= 1 else 6 if d >= 1 else 5
    if v == 2:
        return 4
    if v == 1:
        return 3
    return 2 if d >= 2 else 1 if d == 1 else 0


class RawBits:
    """Raw (bypassed) coding passes (T.800 D.6): bits MSB first, only
    seven in the byte after an FF, the last byte padded with zeros."""

    def __init__(self):
        self.out = bytearray()
        self.c = 0
        self.ct = 8

    def bit(self, b):
        self.ct -= 1
        self.c |= b << self.ct
        if self.ct == 0:
            self.out.append(self.c)
            self.ct = 7 if self.c == 0xFF else 8
            self.c = 0

    def flush(self):
        if self.ct < 7 or (self.ct == 7 and not (self.out and self.out[-1] == 0xFF)):
            self.out.append(self.c)
        return bytes(self.out)


def part1_block(values, w, h, orient, vsc=False):
    """All coding passes of a Part 1 code-block in one codeword segment:
    (bit-planes coded, number of passes, bytes)."""
    nbp, passes, _ = part1_segments(values, w, h, orient, vsc)
    return nbp, len(passes), b"".join(passes)


def part1_segments(values, w, h, orient, vsc=False, bypass=None):
    """The coding passes of a Part 1 code-block: (bit-planes coded, bytes
    per pass, indices of the passes that end codeword segments). With
    `bypass` (the passes coded before selective arithmetic coding bypass:
    10, or Part 2 Annex P's 1, 4 or 7) the later significance and
    refinement passes are raw, in segments of their own; a segment's bytes
    go with its last pass."""
    mags = [abs(v) for v in values]
    neg = [1 if v < 0 else 0 for v in values]
    top = max(mags)
    nbp = bitlen(top)
    if nbp == 0:
        return 0, 0, b""
    sig = [0] * (w * h)
    refined = [0] * (w * h)
    mq = Mq()

    def s_at(x, y, y0):
        if not (0 <= x < w and 0 <= y < h):
            return 0
        if vsc and y >= y0 + 4:
            return 0
        return sig[y * w + x]

    def ctx(x, y, y0):
        hh = s_at(x - 1, y, y0) + s_at(x + 1, y, y0)
        vv = s_at(x, y - 1, y0) + s_at(x, y + 1, y0)
        dd = s_at(x - 1, y - 1, y0) + s_at(x + 1, y - 1, y0) + s_at(x - 1, y + 1, y0) + s_at(x + 1, y + 1, y0)
        return hh, vv, dd

    def sc(x, y, y0):
        def contrib(xx, yy):
            if not s_at(xx, yy, y0):
                return 0
            return -1 if neg[yy * w + xx] else 1
        hc = max(-1, min(1, contrib(x - 1, y) + contrib(x + 1, y)))
        vc = max(-1, min(1, contrib(x, y - 1) + contrib(x, y + 1)))
        xor = 0
        if hc < 0 or (hc == 0 and vc < 0):
            hc, vc, xor = -hc, -vc, 1
        c = (9 if vc == 0 else 10) if hc == 0 else (11 if vc == -1 else 12 if vc == 0 else 13)
        return c, xor

    raw = None

    def code_sig(x, y, y0, p, cx_known=None):
        i = y * w + x
        bit = (mags[i] >> p) & 1
        if raw is not None:
            raw.bit(bit)
            if bit:
                raw.bit(neg[i])
                sig[i] = 1
            return bit
        if cx_known is None:
            hh, vv, dd = ctx(x, y, y0)
            mq.encode(_zc(hh, vv, dd, orient), bit)
        if bit:
            c, xor = sc(x, y, y0)
            mq.encode(c, neg[i] ^ xor)
            sig[i] = 1
        return bit

    passes = []
    ends = set()

    def end_pass():
        """Ends pass len(passes), and its segment when bypass says so."""
        nonlocal mq, raw
        k = len(passes)
        last = bypass is not None and (k == bypass - 1 if k < bypass else (k - bypass) % 3 != 0)
        if not last:
            passes.append(b"")
            return
        if raw is not None:
            passes.append(raw.flush())
        else:
            passes.append(mq.flush())
            nxt = Mq()
            nxt.st, nxt.mps = mq.st, mq.mps
            mq = nxt
        ends.add(k)
        k += 1
        # The next pass: raw unless it is a cleanup pass.
        raw = RawBits() if k >= bypass and (k - bypass) % 3 != 2 else None

    npasses = 0
    for p in range(nbp - 1, -1, -1):
        visited = [0] * (w * h)
        if p != nbp - 1:
            for y0 in range(0, h, 4):
                for x in range(w):
                    for y in range(y0, min(y0 + 4, h)):
                        i = y * w + x
                        if sig[i]:
                            continue
                        if sum(ctx(x, y, y0)) == 0:
                            continue
                        code_sig(x, y, y0, p)
                        visited[i] = 1
            npasses += 1
            end_pass()
            for y0 in range(0, h, 4):
                for x in range(w):
                    for y in range(y0, min(y0 + 4, h)):
                        i = y * w + x
                        if not sig[i] or visited[i]:
                            continue
                        if raw is not None:
                            raw.bit((mags[i] >> p) & 1)
                        else:
                            if refined[i]:
                                c = 16
                            else:
                                c = 15 if sum(ctx(x, y, y0)) else 14
                            mq.encode(c, (mags[i] >> p) & 1)
                        refined[i] = 1
            npasses += 1
            end_pass()
        for y0 in range(0, h, 4):
            for x in range(w):
                y = y0
                if y0 + 4 <= h and all(not sig[yy * w + x] and not visited[yy * w + x] and sum(ctx(x, yy, y0)) == 0 for yy in range(y0, y0 + 4)):
                    first = next((r for r in range(4) if (mags[(y0 + r) * w + x] >> p) & 1), None)
                    if first is None:
                        mq.encode(17, 0)
                        continue
                    mq.encode(17, 1)
                    mq.encode(18, first >> 1)
                    mq.encode(18, first & 1)
                    i = (y0 + first) * w + x
                    c, xor = sc(x, y0 + first, y0)
                    mq.encode(c, neg[i] ^ xor)
                    sig[i] = 1
                    y = y0 + first + 1
                while y < min(y0 + 4, h):
                    i = y * w + x
                    if not sig[i] and not visited[i]:
                        code_sig(x, y, y0, p)
                    y += 1
        npasses += 1
        end_pass()
    # The last segment ends with the last pass.
    if passes and (len(passes) - 1) not in ends:
        passes[-1] = raw.flush() if raw is not None else mq.flush()
        ends.add(len(passes) - 1)
    return nbp, passes, ends


# ------------------------------------------------------------ tier 2

class HeaderBits:
    """Packet header bits (T.800 B.10.1): MSB first, a 0 bit stuffed
    after an FF byte."""

    def __init__(self):
        self.out = bytearray()
        self.acc = 0
        self.n = 0
        self.cap = 8

    def bit(self, b):
        self.acc = (self.acc << 1) | b
        self.n += 1
        if self.n == self.cap:
            self.out.append(self.acc)
            self.cap = 7 if self.acc == 0xFF else 8
            self.acc = 0
            self.n = 0

    def bits(self, v, n):
        for i in reversed(range(n)):
            self.bit((v >> i) & 1)

    def flush(self):
        if self.n:
            self.out.append(self.acc << (self.cap - self.n))
            self.cap = 7 if self.out[-1] == 0xFF else 8
        if self.out and self.out[-1] == 0xFF:
            self.out.append(0)
        return bytes(self.out)


class TagTree:
    def __init__(self, w, h, values):
        self.levels = []
        lw, lh, vals = w, h, list(values)
        while True:
            self.levels.append({"w": lw, "h": lh, "v": vals, "low": [0] * len(vals), "known": [False] * len(vals)})
            if lw == 1 and lh == 1:
                break
            nw, nh = (lw + 1) // 2, (lh + 1) // 2
            nv = []
            for y in range(nh):
                for x in range(nw):
                    nv.append(min(vals[yy * lw + xx] for yy in (2 * y, 2 * y + 1) for xx in (2 * x, 2 * x + 1) if yy < lh and xx < lw))
            lw, lh, vals = nw, nh, nv

    def encode(self, out, x, y, threshold):
        path = []
        for lv in self.levels:
            path.append((lv, y * lv["w"] + x))
            x >>= 1
            y >>= 1
        low = 0
        for lv, i in reversed(path):
            if low > lv["low"][i]:
                lv["low"][i] = low
            else:
                low = lv["low"][i]
            while low < threshold:
                if low >= lv["v"][i]:
                    if not lv["known"][i]:
                        out.bit(1)
                        lv["known"][i] = True
                    break
                out.bit(0)
                low += 1
            lv["low"][i] = low


def num_passes(out, n):
    assert 1 <= n <= 164, n
    if n == 1:
        out.bit(0)
    elif n == 2:
        out.bits(0b10, 2)
    elif n <= 5:
        out.bits(0b11, 2)
        out.bits(n - 3, 2)
    elif n <= 36:
        out.bits(0b1111, 4)
        out.bits(n - 6, 5)
    else:
        out.bits(0b111111111, 9)
        out.bits(n - 37, 7)


def floor_log2(n):
    return n.bit_length() - 1


class Block:
    """A code-block's contribution plan: passes (bytes per pass, empty
    for passes whose bytes are in an earlier pass's segment), the
    boundaries of its codeword segments, the layer of each pass, and the
    number of missing bit-planes."""

    def __init__(self, missing, passes, ends, layers, ht=False, mixed_ht=False):
        self.missing = missing
        self.passes = passes
        self.ends = ends
        self.layers = layers
        self.ht = ht
        self.mixed_ht = mixed_ht
        self.lblock = 3
        self.included = False
        self.ht_started = False


def ht_ends(npasses, p0):
    """Indices of passes that end HT segments (T.814 B.2)."""
    out = set()
    k = 0
    while True:
        t = 3 * p0 + (3 * k + 1) // 2
        if t >= npasses:
            break
        out.add(t)
        k += 1
    return out


def packet(blocks_by_band, layer, sop=None):
    """One packet: header bytes and body bytes. blocks_by_band holds
    (grid width, grid height, blocks) per band; a block is None if it has
    no data at all."""
    hb = HeaderBits()
    body = bytearray()
    contrib = []
    any_data = False
    for gw, gh, blocks, trees in blocks_by_band:
        for b in blocks:
            if b is not None and any(l == layer for l in b.layers):
                any_data = True
    if not any_data:
        hb.bit(0)
        return hb.flush(), b""
    hb.bit(1)
    for gw, gh, blocks, trees in blocks_by_band:
        incl, zbp = trees
        for j in range(gh):
            for i in range(gw):
                b = blocks[j * gw + i]
                mine = [k for k, l in enumerate(b.layers) if l == layer] if b is not None else []
                if b is None or not b.included:
                    incl.encode(hb, i, j, layer + 1)
                    if not mine:
                        continue
                    t = 0
                    while True:
                        t += 1
                        zbp.encode(hb, i, j, t)
                        if zbp.levels[0]["known"][j * gw + i]:
                            break
                    b.included = True
                else:
                    hb.bit(1 if mine else 0)
                    if not mine:
                        continue
                n = len(mine)
                num_passes(hb, n)
                # Codeword segments of this contribution.
                segs = []
                start = mine[0]
                for k in mine:
                    if k in b.ends or k == mine[-1]:
                        data = b"".join(b.passes[start:k + 1])
                        segs.append((k + 1 - start, data))
                        start = k + 1
                need = b.lblock
                for np_, data in segs:
                    while bitlen(len(data)) > need + floor_log2(np_):
                        need += 1
                if b.mixed_ht and not b.ht_started:
                    # The first non-empty length field starts with a 0 and
                    # Lblock is above 3 (T.814 A.4).
                    first = next(((np_, d) for np_, d in segs if d), None)
                    if first is not None:
                        need = max(need, 4)
                        while bitlen(len(first[1])) >= need + floor_log2(first[0]):
                            need += 1
                        b.ht_started = True
                hb.bits((1 << (need - b.lblock)) - 1, need - b.lblock)
                hb.bit(0)
                b.lblock = need
                for np_, data in segs:
                    hb.bits(len(data), need + floor_log2(np_))
                    body += data
    return hb.flush(), bytes(body)


# --------------------------------------------------------- codestream

def marker(m, body):
    return struct.pack(">BBH", 0xFF, m, len(body) + 2) + body


def siz(w, h, comps, rsiz=0, wide=False):
    """comps: [(prec, signed, dx, dy)]."""
    body = struct.pack(">HIIIIIIIIH", rsiz, w, h, 0, 0, w, h, 0, 0, len(comps))
    for prec, signed, dx, dy in comps:
        body += bytes([(prec - 1) | (0x80 if signed else 0), dx, dy])
    return marker(0x51, body)


def cap(ccap15):
    """CAP with Part 15 capabilities only (Pcap bit 17 from the MSB)."""
    return marker(0x50, struct.pack(">IH", 1 << (32 - 15), ccap15))


def cod(levels, xcb, ycb, cblk, transform, mct=0, layers=1, order=0, levels_byte=None):
    lv = levels if levels_byte is None else levels_byte
    return marker(0x52, struct.pack(">BBHBBBBBB", 0, order, layers, mct, lv, xcb - 2, ycb - 2, cblk, transform))


def qcd_reversible(exponents, guard=2):
    return marker(0x5C, bytes([guard << 5]) + bytes(e << 3 for e in exponents))


def qcd_expounded(steps, guard=2):
    """steps: (exponent, mantissa) per band."""
    return marker(0x5C, bytes([(guard << 5) | 2]) + b"".join(struct.pack(">H", e << 11 | m) for e, m in steps))


def codestream(main_segments, tile_data):
    out = b"\xff\x4f" + b"".join(main_segments)
    psot = 12 + 2 + len(tile_data)
    out += struct.pack(">HHHIBB", 0xFF90, 10, 0, psot, 0, 1) + b"\xff\x93" + tile_data
    return out + b"\xff\xd9"


def blocks_of(band_w, band_h, xcb, ycb):
    """Code-block rectangles of a band anchored at 0: (x0, y0, x1, y1)
    in raster order, with the grid size."""
    cw, ch = 1 << xcb, 1 << ycb
    gw = (band_w + cw - 1) // cw if band_w else 0
    gh = (band_h + ch - 1) // ch if band_h else 0
    rects = []
    for j in range(gh):
        for i in range(gw):
            rects.append((i * cw, j * ch, min(band_w, (i + 1) * cw), min(band_h, (j + 1) * ch)))
    return gw, gh, rects


def tile_packets(resolutions, layers, xcb, ycb, coder):
    """Packets of one tile in LRCP order. resolutions[r][c] lists the
    bands of resolution r of component c as (orient, Mb, rows); coder(c, r,
    band index, orient, Mb, values, w, h, block index) returns a Block or
    None."""
    nres = len(resolutions)
    ncomp = len(resolutions[0])
    prec = {}
    for r in range(nres):
        for c in range(ncomp):
            bands = []
            for bi, (orient, mb, rows) in enumerate(resolutions[r][c]):
                bh = len(rows)
                bw = len(rows[0]) if bh else 0
                gw, gh, rects = blocks_of(bw, bh, xcb, ycb)
                blocks = []
                for k, (x0, y0, x1, y1) in enumerate(rects):
                    vals = [rows[y][x] for y in range(y0, y1) for x in range(x0, x1)]
                    blocks.append(coder(c, r, bi, orient, mb, vals, x1 - x0, y1 - y0, k))
                inc = [min(blk.layers) if blk is not None and blk.layers else layers for blk in blocks]
                zb = [blk.missing if blk is not None else 0 for blk in blocks]
                bands.append((gw, gh, blocks, (TagTree(gw, gh, inc), TagTree(gw, gh, zb))) if gw and gh else None)
            prec[r, c] = [b for b in bands if b is not None]
    out = bytearray()
    for l in range(layers):
        for r in range(nres):
            for c in range(ncomp):
                hdr, body = packet(prec[r, c], l)
                out += hdr + body
    return bytes(out)


# ------------------------------------------------------------ wavelets

def fwd53(x):
    """Forward reversible 5/3 lifting of a 1-D signal starting at an even
    index: (low, high)."""
    n = len(x)
    if n == 1:
        return [x[0]], []

    def ext(i):
        if i < 0:
            i = -i
        if i >= n:
            i = 2 * (n - 1) - i
        return x[i]

    d = [x[2 * k + 1] - ((ext(2 * k) + ext(2 * k + 2)) >> 1) for k in range(n // 2)]

    def dext(k):
        if k < 0:
            k = -k - 1
        if k >= len(d):
            k = 2 * len(d) - 1 - k
        return d[k]

    s = [x[2 * k] + ((dext(k - 1) + dext(k) + 2) >> 2) for k in range((n + 1) // 2)]
    return s, d


def _columns(rows, fwd):
    """(low rows, high rows) of the vertical transform of rows."""
    if not rows or not rows[0]:
        return [], []
    lo_cols, hi_cols = [], []
    for col in zip(*rows):
        lo, hi = fwd(list(col))
        lo_cols.append(lo)
        hi_cols.append(hi)
    lo_rows = [list(r) for r in zip(*lo_cols)] if lo_cols[0] else []
    hi_rows = [list(r) for r in zip(*hi_cols)] if hi_cols[0] else []
    return lo_rows, hi_rows


def _rows(rows, fwd):
    lo, hi = [], []
    for row in rows:
        a, b = fwd(row)
        lo.append(a)
        hi.append(b)
    if lo and not lo[0]:
        lo = []
    if hi and not hi[0]:
        hi = []
    return lo, hi


def dwt2(plane, levels, fwd=fwd53):
    """Dyadic decomposition of a plane (list of rows), each level
    vertical then horizontal (the inverse of T.800 F.3.2). Returns the
    resolutions as lists of (orient, rows): resolution 0 is [LL], each
    other [HL, LH, HH]."""
    out = []
    ll = [list(r) for r in plane]
    for _ in range(levels):
        lo, hi = _columns(ll, fwd)
        LL, HL = _rows(lo, fwd)
        LH, HH = _rows(hi, fwd)
        out.append([(1, HL), (2, LH), (3, HH)])
        ll = LL
    out.append([(0, ll)])
    return list(reversed(out))


# ------------------------------------------------------------ drivers

def rct(planes):
    """Forward reversible component transform (T.800 G.2)."""
    r, g, b = planes
    h, w = len(r), len(r[0])
    y = [[(r[j][i] + 2 * g[j][i] + b[j][i]) >> 2 for i in range(w)] for j in range(h)]
    u = [[b[j][i] - g[j][i] for i in range(w)] for j in range(h)]
    v = [[r[j][i] - g[j][i] for i in range(w)] for j in range(h)]
    return [y, u, v]


GAIN = {0: 0, 1: 1, 2: 1, 3: 2}


def reversible(planes, prec, levels, xcb=6, ycb=6, cblk=0x40, plan=None, layers=1, mct=False, part1=None, ccap=0):
    """A lossless codestream of unsigned planes with the 5/3 wavelet.
    cblk is the code-block style: 0 for Part 1 code-blocks, 0x40 for HT
    ones, 0xC0 for both, with part1(c, r, band, block) choosing. plan(c,
    r, band, block) gives an HT code-block's plan (see ht_block) and the
    layer of each pass: plan["layers"](number of passes)."""
    h, w = len(planes[0]), len(planes[0][0])
    comps = [[[v - (1 << (prec - 1)) for v in row] for row in p] for p in planes]
    if mct:
        comps = rct(comps)
    res = [dwt2(c, levels) for c in comps]
    exps = [prec + GAIN[o] + (1 if mct else 0) for r in range(levels + 1) for o, _ in res[0][r]]
    resolutions = []
    for r in range(levels + 1):
        resolutions.append([[(o, 1 + exps[0 if r == 0 else 1 + 3 * (r - 1) + bi], rows)
                             for bi, (o, rows) in enumerate(res[c][r])] for c in range(len(comps))])

    def coder(c, r, bi, orient, mb, vals, bw, bh, k):
        if not any(vals):
            return None
        assert max(abs(v) for v in vals) < 1 << mb
        if part1 is not None and part1(c, r, bi, k):
            nbp, npasses, data = part1_block(vals, bw, bh, orient, vsc=bool(cblk & 8))
            return Block(mb - nbp, [data] + [b""] * (npasses - 1), set(), [0] * npasses)
        pl = plan(c, r, bi, k) if plan else {}
        numbps, passes = ht_block(vals, bw, bh, pl, vsc=bool(cblk & 8))
        assert numbps <= mb, (numbps, mb)
        lay = pl["layers"](len(passes)) if "layers" in pl else [0] * len(passes)
        return Block(mb - numbps, passes, ht_ends(len(passes), pl.get("p0", 0)), lay, ht=True, mixed_ht=cblk & 0xC0 == 0xC0)

    data = tile_packets(resolutions, layers, xcb, ycb, coder)
    main = [siz(w, h, [(prec, False, 1, 1)] * len(planes), rsiz=0x4000 if cblk & 0x40 else 0)]
    if cblk & 0x40:
        main.append(cap(ccap))
    main += [cod(levels, xcb, ycb, cblk, 1, mct=1 if mct else 0, layers=layers), qcd_reversible(exps)]
    return codestream(main, data)


def set_layers(p0, first_layer=0):
    """Layers for an HT code-block's passes: the placeholders in one, then
    each HT set in the next."""
    def layers(n):
        return [first_layer + (0 if i < 3 * p0 else (1 if p0 else 0) + (i - 3 * p0) // 3) for i in range(n)]
    return layers


# ------------------------------------------------------------ Part 2

class Kernel:
    """A lifting kernel the way jpx.zig keeps it: steps in the order the
    decoder applies them, each (taps [(offset, coefficient)], epsilon,
    beta), the first step updating samples of parity minit."""

    def __init__(self, steps, rev, k=1.0, minit=0, ws=True):
        self.steps, self.rev, self.k, self.minit, self.ws = steps, rev, k, minit, ws


def _sym(a):
    return [(-1, a), (1, a)]


K53 = Kernel([(_sym(1), 2, 2), (_sym(-1), 1, 1)], True)
K97 = Kernel([(_sym(0.443506852043971), 0, 0), (_sym(0.882911075530934), 0, 0),
              (_sym(-0.052980118572961), 0, 0), (_sym(-1.586134342059924), 0, 0)], False, k=1.230174104914001)


def ext_index(ws, e, n):
    """The sample extended index e stands for (T.801 H.2.4)."""
    if 0 <= e < n:
        return e
    if ws:
        period = 2 * (n - 1)
        m = e % period
        return period - m if m >= n else m
    if e < 0:
        return 0 if e % 2 == 0 else 1
    return n - 1 if (e - (n - 1)) % 2 == 0 else n - 2


def pseo(i, lo, hi):
    if hi - lo <= 1:
        return lo
    period = 2 * (hi - lo - 1)
    m = (i - lo) % period
    return lo + min(m, period - m)


def _b_values(k):
    """B_s of T.801 G-1, s in the standard's (analysis) order."""
    out, p2, p1 = [], 1.0, 1.0
    for taps, _, _ in reversed(k.steps):
        b = sum(a for _, a in taps) * p1 + p2
        out.append(b)
        p2, p1 = p1, b
    return out


def lift_fwd(x, start, k, dc=0):
    """Analysis of one line of samples whose first is at index `start`:
    (low, high). The inverse of jpx.zig's Wide.line, SSO cells dc wide."""
    n = len(x)
    cas = start & 1
    if n == 1:
        return ([x[0]], []) if cas == 0 else ([], [2 * x[0]])
    v = list(x)
    bs = None if k.rev or not dc else _b_values(k)
    ns = len(k.steps)
    for j in reversed(range(ns)):
        taps, eps, beta = k.steps[j]
        m = k.minit ^ (j & 1)
        src = list(v)
        for i in range(m ^ cas, n, 2):
            a = start + i
            if dc:
                if a % dc == 0:
                    if bs is not None and a % 2 == 0:
                        s = ns - 1 - j
                        v[i] = v[i] * (bs[s] / (bs[s - 2] if s >= 2 else 1.0))
                    continue
                c0 = a // dc * dc
                lo, hi = max(start, c0), min(start + n - 1, c0 + dc) + 1
                vals = [src[pseo(a + d, lo, hi) - start] for d, _ in taps]
            else:
                vals = [src[ext_index(k.ws, i + d, n)] for d, _ in taps]
            s = sum(c * w for (_, c), w in zip(taps, vals))
            if k.rev:
                v[i] += (int(s) + beta) >> eps
            else:
                v[i] += s
    if not k.rev:
        v = [s / k.k if (i + cas) % 2 == 0 else s * k.k for i, s in enumerate(v)]
    return [v[i] for i in range(n) if (i + cas) % 2 == 0], [v[i] for i in range(n) if (i + cas) % 2 == 1]


def _split_children(n, how, prime):
    """The children of a node of jpx.zig's Decomposer (T.801 F.1.4):
    dicts with coordinates, layout offset, orientation, gain and n_b."""
    lx0, lx1, ly0, ly1 = (n["x0"] + 1) >> 1, (n["x1"] + 1) >> 1, (n["y0"] + 1) >> 1, (n["y1"] + 1) >> 1
    wl, hl = lx1 - lx0, ly1 - ly0
    out = []
    for j in range({"hv": 4, "h": 2, "v": 2}[how]):
        hh = (j & 1 == 1) if how == "hv" else (j == 1 and how == "h")
        vh = (j >= 2) if how == "hv" else (j == 1 and how == "v")
        hor, ver = how != "v", how != "h"
        c = {
            "x0": n["x0"] if not hor else (n["x0"] >> 1 if hh else lx0),
            "x1": n["x1"] if not hor else (n["x1"] >> 1 if hh else lx1),
            "y0": n["y0"] if not ver else (n["y0"] >> 1 if vh else ly0),
            "y1": n["y1"] if not ver else (n["y1"] >> 1 if vh else ly1),
            "ox": n["ox"] + (wl if hh else 0), "oy": n["oy"] + (hl if vh else 0),
            "orient": n["orient"], "gain": n["gain"] + (j + 1) // 2,
            "nb2": n["nb2"] + (2 if how == "hv" else 1), "split": None, "kids": [],
        }
        if prime:
            c["orient"] = 3 if hh and vh else 1 if hh else 2 if vh else 0
        out.append(c)
    n["split"], n["kids"] = how, out
    return out


SPLITS = {0: None, 1: "hv", 2: "h", 3: "v"}


def decompose_tree(x0, y0, x1, y1, levels, dfs=(), theta=(), ds=()):
    """The sub-band tree of T.801 F.2.5 as jpx.zig builds it: (resolution
    nodes from the lowest, root)."""
    root = {"x0": x0, "y0": y0, "x1": x1, "y1": y1, "ox": 0, "oy": 0, "orient": 0, "gain": 0, "nb2": 0, "split": None, "kids": []}
    state = {"is": 0}

    def sub(node, cnt, mx):
        if cnt >= mx:
            return
        how = "hv"
        if ds:
            if state["is"] >= len(ds):
                return
            how = SPLITS[ds[state["is"]]]
            state["is"] += 1
        if how is None:
            return
        kids = _split_children(node, how, False)
        for kid in reversed(kids):
            sub(kid, cnt + 1, mx)

    rnodes = [None] * (levels + 1)
    node = root
    for lev in range(1, levels + 1):
        rnodes[levels + 1 - lev] = node
        ilast = state["is"]
        how = SPLITS[dfs[min(lev - 1, len(dfs) - 1)]] if dfs else "hv"
        how = how or "hv"
        kids = _split_children(node, how, True)
        th = theta[min(lev - 1, len(theta) - 1)] if theta else 1
        th = th or 1
        for kid in reversed(kids[1:]):
            sub(kid, 1, th)
        if ds and state["is"] >= len(ds):
            state["is"] = ilast
        node = kids[0]
    rnodes[0] = node
    return rnodes, root


def leaves(node):
    if node["split"] is None:
        return [node]
    return [l for kid in node["kids"] for l in leaves(kid)]


def bands_of(rnodes):
    """Sub-bands per resolution in packet order (T.801 F.2.4)."""
    out = [[rnodes[0]]]
    for r in range(1, len(rnodes)):
        out.append([l for kid in rnodes[r]["kids"][1:] for l in leaves(kid)])
    return out


def forward_tree(plane, rnodes, k, sso=None):
    """Analysis of every level, from the full resolution down."""
    levels = len(rnodes) - 1
    xc, yc = sso if sso else (0, 0)

    def cell(e, lev):
        d = e - (lev - 1)
        return 1 if d <= 0 else 1 << d

    def node(n, lev):
        if n["split"] is None:
            return
        w, h = n["x1"] - n["x0"], n["y1"] - n["y0"]
        if w and h:
            if n["split"] != "h":
                for q in range(w):
                    col = [plane[n["oy"] + r][n["ox"] + q] for r in range(h)]
                    lo, hi = lift_fwd(col, n["y0"], k, cell(yc, lev) if sso else 0)
                    for r, v in enumerate(lo + hi):
                        plane[n["oy"] + r][n["ox"] + q] = v
            if n["split"] != "v":
                for r in range(h):
                    row = plane[n["oy"] + r][n["ox"]:n["ox"] + w]
                    lo, hi = lift_fwd(row, n["x0"], k, cell(xc, lev) if sso else 0)
                    plane[n["oy"] + r][n["ox"]:n["ox"] + w] = lo + hi
        for kid in n["kids"][1:] if n.get("res") else n["kids"]:
            node(kid, lev)

    for r in range(levels, 0, -1):
        rnodes[r]["res"] = True
        node(rnodes[r], levels - r + 1)
    return plane


def atk(index, steps, rev, k=1.0, minit=0, ws=True, ext_ws=True, typ=None):
    """An ATK marker segment (T.801 A.3.5) and its Kernel. steps, in the
    order of the marker segment (the decoder's): dicts with coefs, and
    off (ARB), eps and beta (reversible)."""
    typ = typ if typ is not None else (1 if rev else 2)
    fmt = {0: ">b", 1: ">h", 2: ">f", 3: ">d"}[typ]
    satk = index | typ << 8 | (ws << 11) | (rev << 12) | (minit << 13) | ((1 if ext_ws and not ws else 0) << 14)
    body = struct.pack(">H", satk)
    exact = lambda v: struct.unpack(fmt, struct.pack(fmt, v))[0]
    if not rev:
        body += struct.pack(fmt, k)
        k = exact(k)
    body += bytes([len(steps)])
    ksteps = []
    for j, st in enumerate(steps):
        m = minit ^ (j & 1)
        if not ws:
            body += struct.pack(">b", st.get("off", 0))
        if rev:
            body += bytes([st["eps"]]) + struct.pack(fmt, st["beta"])
        body += bytes([len(st["coefs"])]) + b"".join(struct.pack(fmt, c) for c in st["coefs"])
        coefs = [exact(c) for c in st["coefs"]]
        if ws:
            taps = [t for i, c in enumerate(coefs) for t in ((-(2 * i + 1), c), (2 * i + 1, c))]
        else:
            taps = [(1 - 2 * m + 2 * (i + st.get("off", 0)), c) for i, c in enumerate(coefs)]
        ksteps.append((taps, st.get("eps", 0), st.get("beta", 0)))
    return marker(0x79, body), Kernel(ksteps, rev, k, minit, ws or ext_ws)


def two_bits(vals):
    out = bytearray((len(vals) + 3) // 4)
    for i, v in enumerate(vals):
        out[i // 4] |= v << (6 - 2 * (i % 4))
    return bytes(out)


def dfs(index, d):
    return marker(0x72, struct.pack(">HB", index, len(d)) + two_bits(d))


def ads(index, theta, ds):
    return marker(0x73, bytes([index, len(theta)]) + two_bits(theta) + bytes([len(ds)]) + two_bits(ds))


def _tcq_recon(q, state):
    """jpx.zig's trellis reconstruction of index q in units of the step."""
    a1 = state in (2, 3, 6, 7)
    if a1 and q in (1, -1):
        q = -q
    if q == 0:
        return 0.0, q
    r = (2 * q if q > 0 else 2 * q + 1) if a1 else (2 * q - 1 if q > 0 else 2 * q)
    adj = 0.125 if abs(q) <= 2 else 0.0
    return (r - adj if r > 0 else r + adj) / 2.0, q


TCQ_NEXT = [(0, 4), (4, 0), (1, 5), (5, 1), (6, 2), (2, 6), (7, 3), (3, 7)]


def tcq_block(vals, w, h):
    """Trellis coded quantisation of a code-block (T.801 D.4) by a greedy
    walk: each value (in steps) gets the index the current state
    reconstructs closest."""
    out = list(vals)
    state = 0
    for y0 in range(0, h, 4):
        for x in range(w):
            for y in range(y0, min(y0 + 4, h)):
                v = vals[y * w + x]
                c = int(round(v))
                best = None
                for q in range(c - 3, c + 4):
                    rec, qk = _tcq_recon(q, state)
                    if best is None or abs(rec - v) < best[0]:
                        best = (abs(rec - v), q, qk)
                out[y * w + x] = best[1]
                state = TCQ_NEXT[state][best[2] & 1]
    return out


def _half(v, rev):
    if not rev:
        return v * 0.5
    return -((-v) // 2) if v < 0 else v // 2


def lift_inv(y, start, k, dc=0):
    """Synthesis of one line in sub-band order (low then high), the way
    jpx.zig's Wide.line computes it: the model the lossy references use."""
    n = len(y)
    cas = start & 1
    if n == 0:
        return []
    if n == 1:
        return [_half(y[0], k.rev)] if cas else [y[0]]
    sn = sum(1 for i in range(n) if (i + cas) % 2 == 0)
    v = [0] * n
    v[cas::2] = y[:sn]
    v[1 - cas::2] = y[sn:]
    if not k.rev:
        v = [s * k.k if (i + cas) % 2 == 0 else s / k.k for i, s in enumerate(v)]
    ns = len(k.steps)
    bs = None if k.rev or not dc else _b_values(k)
    for j, (taps, eps, beta) in enumerate(k.steps):
        m = k.minit ^ (j & 1)
        src = list(v)
        for i in range(m ^ cas, n, 2):
            a = start + i
            if dc:
                if a % dc == 0:
                    if bs is not None and a % 2 == 0:
                        s = ns - 1 - j
                        v[i] = v[i] / (bs[s] / (bs[s - 2] if s >= 2 else 1.0))
                    continue
                c0 = a // dc * dc
                lo, hi = max(start, c0), min(start + n - 1, c0 + dc) + 1
                vals = [src[pseo(a + d, lo, hi) - start] for d, _ in taps]
            else:
                vals = [src[ext_index(k.ws, i + d, n)] for d, _ in taps]
            s = sum(c * w for (_, c), w in zip(taps, vals))
            if k.rev:
                v[i] -= (int(s) + beta) >> eps
            else:
                v[i] -= s
    return v


def _cell(e, lev):
    d = e - (lev - 1)
    return 1 if d <= 0 else 1 << d


def _inner_post(n):
    if n["split"] is None:
        return []
    out = []
    for kid in n["kids"]:
        out += _inner_post(kid)
    return out + [n]


def inverse_tree(plane, rnodes, k, sso=None, upto=None):
    """Synthesis of a tile-component's sub-band layout, in place, up to
    resolution `upto` (all of them by default)."""
    levels = len(rnodes) - 1
    xc, yc = sso if sso else (0, 0)
    for r in range(1, (levels if upto is None else upto) + 1):
        lev = levels - r + 1
        top = rnodes[r]
        nodes = [m for kid in top["kids"][1:] for m in _inner_post(kid)] + [top]
        for n in nodes:
            w, h = n["x1"] - n["x0"], n["y1"] - n["y0"]
            if not w or not h:
                continue
            if n["split"] != "v":
                for q in range(h):
                    row = plane[n["oy"] + q][n["ox"]:n["ox"] + w]
                    plane[n["oy"] + q][n["ox"]:n["ox"] + w] = lift_inv(row, n["x0"], k, _cell(xc, lev) if sso else 0)
            if n["split"] != "h":
                for q in range(w):
                    col = [plane[n["oy"] + i][n["ox"] + q] for i in range(h)]
                    for i, v in enumerate(lift_inv(col, n["y0"], k, _cell(yc, lev) if sso else 0)):
                        plane[n["oy"] + i][n["ox"] + q] = v
    return plane


def roi_mask(rnodes, x0, y0, x1, y1, rois, k, sso=None, sub=(1, 1)):
    """The largest scaling value of the regions [(shift, ellipse, xa, ya,
    xb, yb)] each coefficient of the sub-band layout needs (T.801 L.3),
    as jpx.zig spreads them."""
    w, h = x1 - x0, y1 - y0
    out = [[0] * w for _ in range(h)]
    levels = len(rnodes) - 1
    xc, yc = sso if sso else (0, 0)

    def spread(v, start, dc):
        n = len(v)
        if n < 2:
            return v
        cas = start & 1
        for j in reversed(range(len(k.steps))):
            mm = k.minit ^ (j & 1)
            for i in range(mm ^ cas, n, 2):
                if not v[i]:
                    continue
                a = start + i
                if dc:
                    if a % dc == 0:
                        continue
                    c0 = a // dc * dc
                    lo, hi = max(start, c0), min(start + n - 1, c0 + dc) + 1
                    for d, _ in k.steps[j][0]:
                        v[pseo(a + d, lo, hi) - start] = 1
                else:
                    for d, _ in k.steps[j][0]:
                        v[ext_index(k.ws, i + d, n)] = 1
        return [v[i] for i in range(n) if (i + cas) % 2 == 0] + [v[i] for i in range(n) if (i + cas) % 2 == 1]

    for shift, ellipse, xa, ya, xb, yb in rois:
        m = [[0] * w for _ in range(h)]
        for y in range(h):
            for x in range(w):
                gx, gy = (x0 + x) * sub[0], (y0 + y) * sub[1]
                if ellipse:
                    inside = yb * yb * (gx - xa) ** 2 + xb * xb * (gy - ya) ** 2 <= xb * xb * yb * yb
                else:
                    inside = xa <= gx < xa + xb and ya <= gy < ya + yb
                m[y][x] = 1 if inside else 0
        for r in range(levels, 0, -1):
            lev = levels - r + 1
            top = rnodes[r]
            nodes = [n for kid in top["kids"][1:] for n in _inner_post(kid)] + [top]
            for n in reversed(nodes):
                nw, nh = n["x1"] - n["x0"], n["y1"] - n["y0"]
                if not nw or not nh:
                    continue
                if n["split"] != "h":
                    for q in range(nw):
                        col = spread([m[n["oy"] + i][n["ox"] + q] for i in range(nh)], n["y0"], _cell(yc, lev) if sso else 0)
                        for i, v in enumerate(col):
                            m[n["oy"] + i][n["ox"] + q] = v
                if n["split"] != "v":
                    for q in range(nh):
                        m[n["oy"] + q][n["ox"]:n["ox"] + nw] = spread(m[n["oy"] + q][n["ox"]:n["ox"] + nw], n["x0"], _cell(xc, lev) if sso else 0)
        for y in range(h):
            for x in range(w):
                if m[y][x]:
                    out[y][x] = max(out[y][x], shift)
    return out


def _vms(plane, b, vms, prec, step, mb, zxy, cb, forward):
    """Visual masking of sub-band b in the layout (T.801 E.3): forward
    (approximately: the encoder's own guess of the neighbourhood) or
    inverse exactly as jpx.zig does it."""
    minlevel, bounds, win, bits, alpha, beta = vms
    bw, bh = b["x1"] - b["x0"], b["y1"] - b["y0"]
    g = float(1 << b["gain"])
    an = (1000.0 / (1 << (prec - 1))) ** beta
    keep = ~0 if bits >= mb else ~((1 << (mb - bits)) - 1)
    cw, ch = cb
    nb = [0.0] * (bw * bh)
    for y in range(bh):
        for x in range(bw):
            xl, xr, yt = max(0, x - win), min(x + win, bw - 1), max(0, y - win)
            if bounds:
                cx0 = (b["x0"] + x - zxy[0]) // cw * cw + zxy[0] - b["x0"]
                cy0 = (b["y0"] + y - zxy[1]) // ch * ch + zxy[1] - b["y0"]
                xl, xr, yt = max(xl, max(cx0, 0)), min(xr, max(cx0 + cw - 1, 0)), max(yt, max(cy0, 0))
            s, phi = 0.0, 0
            for yy in range(yt, y):
                s += sum(nb[yy * bw + xl:yy * bw + xr + 1])
                phi += xr - xl + 1
            s += sum(nb[y * bw + xl:y * bw + x])
            phi += x - xl
            factor = 1 + (an * s / phi if phi else 0)
            v = plane[b["oy"] + y][b["ox"] + x]
            if forward:
                z = (abs(v) / g) ** alpha * g / factor
                z = -z if v < 0 else z
                plane[b["oy"] + y][b["ox"] + x] = z
            else:
                z = v
                mag = (abs(z) / g * factor) ** (1 / alpha) * g
                plane[b["oy"] + y][b["ox"] + x] = -mag if z < 0 else mag
            qh = int(abs(z) / step) & keep
            xh = (qh * step / g * factor) ** (1 / alpha) * g
            nb[y * bw + x] = (xh / g) ** beta


def _block_rects(b, xcb, ycb, zxy):
    """Code-blocks of a sub-band anchored at zxy: grid size and
    rectangles (sub-band coordinates) in raster order."""
    x0, y0, x1, y1 = b["x0"], b["y0"], b["x1"], b["y1"]
    cw, ch = 1 << xcb, 1 << ycb
    zx, zy = zxy
    gx0, gy0 = (x0 - zx) // cw, (y0 - zy) // ch
    gx1, gy1 = -((zx - x1) // cw), -((zy - y1) // ch)
    rects = []
    for j in range(gy0, gy1):
        for i in range(gx0, gx1):
            rects.append((max(x0, zx + i * cw), max(y0, zy + j * ch), min(x1, zx + (i + 1) * cw), min(y1, zy + (j + 1) * ch)))
    return gx1 - gx0, gy1 - gy0, rects


def tile_bounds(p, q, tw, th, W, H, X0, Y0, tsso=None):
    if tsso is None:
        return max(p * tw, X0), max(q * th, Y0), min((p + 1) * tw, W), min((q + 1) * th, H)
    oh, ov = tsso
    return (max(p * tw - (1 - oh), X0), max(q * th - (1 - ov), Y0),
            min((p + 1) * tw + oh, W), min((q + 1) * th + ov, H))


def encode_p2(comps, precs, levels, kernel=K53, transform=None, signed=False, xcb=4, ycb=4, cblk=0x40, origin=(0, 0),
              zxy=(0, 0), dfs_d=(), ads_td=None, sso=None, tsso=None, tile=None, steps=3, vsq=None, tcq=False, vms=None,
              rois=None, qpd=None, mct=0, main_extra=(), tile_extra=(), rsiz_bits=0, sot12=False, headroom=1, guard=None, reduce=(),
              sxcod=None):
    """A Part 2 codestream of codestream components: rows of numbers, the
    DC offsets and component transforms already applied (integers for
    reversible kernels). Returns the codestream and the model decoding of
    each component (jpx.zig's samples before the component transforms).

    kernel and transform: the wavelet (an ATK marker segment in main_extra
    when transform >= 2); dfs_d the DFS string (main header), ads_td
    (theta, ds) an ADS in a tile-part header; zxy the code-block anchor;
    sso (XC, YC exponents) single sample overlap, tsso (Hovlp, Vovlp)
    overlapping tiles of size tile; irreversible coefficients are
    quantised with steps of 2^-steps sample units, with vsq a deadzone
    num_nzb, tcq trellis coding, vms (minlevel, block bounds, window,
    bits retained, alpha, beta) visual masking, qpd an exponent change for
    resolution 1 (QPD); rois [(shift, ellipse, xa, ya, xb, yb)] arbitrary
    regions. reduce lists resolution levels to drop for the third result:
    the model decodings at those sizes (single tiles only). sxcod: block
    coder extensions (Part 2 Annex P), the SXcod value, which with the
    bypass style (cblk 1) starts raw passes at bit-plane 1 + sxcod."""
    nc = len(comps)
    h, w = len(comps[0]), len(comps[0][0])
    X0, Y0 = origin
    W, H = X0 + w, Y0 + h
    rev = kernel.rev
    if vms:
        # Alpha and beta are signalled in 1/128ths.
        vms = vms[:4] + (int(vms[4] * 128) / 128.0, int(vms[5] * 128) / 128.0)
    if dfs_d:
        # NL is the DFS string's length.
        dfs_d = (list(dfs_d) + [dfs_d[-1]] * levels)[:levels]
    tw, th = tile if tile else (W, H)
    ntx, nty = -(-W // tw), -(-H // th)
    if guard is None:
        guard = 2 if rev else 3
    rsiz = 0x8000 | rsiz_bits
    if transform is None:
        transform = 1 if kernel is K53 else 0
    if transform >= 2:
        rsiz |= 0x40
    if dfs_d or ads_td:
        rsiz |= 0x20 if ads_td else 0
        rsiz |= 0x80 if dfs_d else 0
    if sso or tsso:
        rsiz |= 0x10
    if vsq is not None:
        rsiz |= 0x2
    if tcq:
        rsiz |= 0x4
    if vms:
        rsiz |= 0x8
    if rois:
        rsiz |= 0x400
    if qpd is not None:
        rsiz |= 0x800
    if zxy != (0, 0):
        rsiz |= 0x80
    model = [[[0.0] * w for _ in range(h)] for _ in range(nc)]
    reduced = {r: [None] * nc for r in reduce}
    tiles = []
    comp_exps = {}
    for q in range(nty):
        for p in range(ntx):
            tx0, ty0, tx1, ty1 = tile_bounds(p, q, tw, th, W, H, X0, Y0, tsso)
            packets = bytearray()
            per_comp = []
            for c in range(nc):
                plane = [list(row[tx0 - X0:tx1 - X0]) for row in comps[c][ty0 - Y0:ty1 - Y0]]
                theta, ds = ads_td if ads_td else ((), ())
                rnodes, root = decompose_tree(tx0, ty0, tx1, ty1, levels, dfs_d, theta, ds)
                forward_tree(plane, rnodes, kernel, sso)
                rmap = roi_mask(rnodes, tx0, ty0, tx1, ty1, rois, kernel, sso) if rois else None
                rec = [row[:] for row in plane]
                res_bands = []
                exps = []
                for r, bl in enumerate(bands_of(rnodes)):
                    bands = []
                    for b in bl:
                        bw, bh = b["x1"] - b["x0"], b["y1"] - b["y0"]
                        if rev:
                            exp = precs[c] + b["gain"] + headroom + 2 - guard
                            step = 1.0
                        else:
                            exp = precs[c] + b["gain"] + steps + 3 - guard
                            step = 2.0 ** (precs[c] + b["gain"] - exp)
                            if qpd is not None and r == 1:
                                exp += qpd
                                step = 2.0 ** (precs[c] + b["gain"] - exp)
                        mb = guard + exp - 1
                        exps.append((r, exp))
                        if vms and not rev and r >= vms[0]:
                            _vms(plane, b, vms, precs[c], step, mb, zxy, (1 << xcb, 1 << ycb), True)
                        gw, gh, rects = _block_rects(b, xcb, ycb, zxy)
                        blocks = []
                        for bx0, by0, bx1, by1 in rects:
                            bbw, bbh = bx1 - bx0, by1 - by0
                            at = [(b["oy"] + y - b["y0"], b["ox"] + x - b["x0"]) for y in range(by0, by1) for x in range(bx0, bx1)]
                            vals = [plane[yy][xx] for yy, xx in at]
                            if rev:
                                idx = [int(v) for v in vals]
                                recon = idx
                            elif tcq:
                                idx = tcq_block([v / step for v in vals], bbw, bbh)
                                if cblk & 0x40:
                                    # HT code-blocks are taken as incomplete (D.4.2).
                                    recon = [0.0 if i == 0 else (1 if i > 0 else -1) * ((abs(i) & ~1) + 0.5) * step for i in idx]
                                else:
                                    recon = _tcq_dequant(idx, bbw, bbh, step)
                            else:
                                nz = (vsq or 0) / 32768.0
                                idx = [(1 if v >= 0 else -1) * int(abs(v) / step + nz) for v in vals]
                                recon = [0.0 if i == 0 else (1 if i > 0 else -1) * (abs(i) + 0.5 - nz) * step for i in idx]
                            for (yy, xx), v in zip(at, recon):
                                rec[yy][xx] = v
                            sblock = 0
                            if rmap:
                                ms = [rmap[yy][xx] for yy, xx in at]
                                smin = min(ms)
                                sblock = max(ms) - smin
                                idx = [(1 if v >= 0 else -1) * (abs(v) << (m - smin)) for v, m in zip(idx, ms)]
                            bmb = mb + sblock
                            if not any(idx):
                                blocks.append(None)
                                continue
                            assert max(abs(v) for v in idx) < 1 << bmb, (max(abs(v) for v in idx), bmb)
                            if cblk & 0x40:
                                numbps, passes = ht_block(idx, bbw, bbh, {}, vsc=bool(cblk & 8))
                                blocks.append(Block(bmb - numbps, passes, ht_ends(len(passes), 0), [0] * len(passes), ht=True))
                            else:
                                bypass = (1 + 3 * (sxcod - 1) if sxcod else 10) if cblk & 1 else None
                                nbp, passes, ends = part1_segments(idx, bbw, bbh, b["orient"], vsc=bool(cblk & 8), bypass=bypass)
                                blocks.append(Block(bmb - nbp, passes, ends, [0] * len(passes)))
                        if vms and not rev and r >= vms[0]:
                            _vms(rec, b, vms, precs[c], step, mb, zxy, (1 << xcb, 1 << ycb), False)
                        if gw and gh:
                            inc = [0 if blk is not None else 1 for blk in blocks]
                            zb = [blk.missing if blk is not None else 0 for blk in blocks]
                            bands.append((gw, gh, blocks, (TagTree(gw, gh, inc), TagTree(gw, gh, zb))))
                    res_bands.append(bands)
                for rr in reduce:
                    part = [row[:] for row in rec]
                    inverse_tree(part, rnodes, kernel, sso, upto=levels - rr)
                    n = rnodes[levels - rr]
                    reduced[rr][c] = [row[:n["x1"] - n["x0"]] for row in part[:n["y1"] - n["y0"]]]
                inverse_tree(rec, rnodes, kernel, sso)
                # The samples this tile wins (TSSO overlaps, I.4.3).
                wx0, wy0, wx1, wy1 = tx0, ty0, tx1, ty1
                if tsso:
                    if tsso[0] == 0 and p > 0:
                        wx0 = tile_bounds(p - 1, q, tw, th, W, H, X0, Y0, tsso)[2]
                    elif tsso[0] == 1 and p + 1 < ntx:
                        wx1 = tile_bounds(p + 1, q, tw, th, W, H, X0, Y0, tsso)[0]
                    if tsso[1] == 0 and q > 0:
                        wy0 = tile_bounds(p, q - 1, tw, th, W, H, X0, Y0, tsso)[3]
                    elif tsso[1] == 1 and q + 1 < nty:
                        wy1 = tile_bounds(p, q + 1, tw, th, W, H, X0, Y0, tsso)[1]
                for y in range(wy0, wy1):
                    for x in range(wx0, wx1):
                        model[c][y - Y0][x - X0] = rec[y - ty0][x - tx0]
                per_comp.append(res_bands)
                comp_exps.setdefault(c, exps)
            for r in range(levels + 1):
                for c in range(nc):
                    hdr, body = packet(per_comp[c][r], 0)
                    packets += hdr + body
            segs = list(tile_extra)
            if ads_td:
                segs = [marker(0x52, _cod_body(levels, xcb, ycb, cblk, transform, mct, zxy, sso, tsso, 0x81, sxcod)), ads(1, *ads_td)] + segs
            tiles.append((p + q * ntx, b"".join(segs), bytes(packets)))
    body = struct.pack(">HIIIIIIIIH", rsiz, W, H, X0, Y0, tw, th, 0, 0, nc)
    for prec in precs:
        body += bytes([(prec - 1) | (0x80 if signed else 0), 1, 1])
    main = [marker(0x51, body)]
    if cblk & 0x40:
        main.append(cap(0))
    main.append(marker(0x52, _cod_body(levels, xcb, ycb, cblk, transform, mct, zxy, sso, tsso, 0x81 if dfs_d else None, sxcod)))
    if dfs_d:
        main.append(dfs(1, dfs_d))
    for c in range(nc):
        qcd_exps = comp_exps[c]
        if c > 0 and qcd_exps == comp_exps[0]:
            continue
        m, pre = (0x5C, b"") if c == 0 else (0x5D, struct.pack(">H", c) if nc > 256 else bytes([c]))
        if rev:
            main.append(marker(m, pre + bytes([guard << 5]) + bytes(e << 3 for _, e in qcd_exps)))
        elif vsq is not None:
            main.append(marker(m, pre + bytes([(guard << 5) | 4]) + struct.pack(">h", vsq) + b"".join(struct.pack(">H", e << 11) for _, e in qcd_exps)))
        else:
            style = 10 if tcq else 2
            base = [e - (qpd if qpd is not None and r == 1 else 0) for r, e in qcd_exps]
            main.append(marker(m, pre + bytes([(guard << 5) | style]) + b"".join(struct.pack(">H", e << 11) for e in base)))
            if qpd is not None and c == 0:
                ex1 = [e for r, e in qcd_exps if r == 1]
                main.append(marker(0x5A, bytes([1, 0, (guard << 5) | style]) + b"".join(struct.pack(">H", e << 11) for e in ex1)))
    if vms:
        minlevel, bounds, win, bits, alpha, beta = vms
        main.append(marker(0x71, struct.pack(">HBBBBB", 65535, minlevel | (0x80 if bounds else 0), win, bits, int(alpha * 128), int(beta * 128))))
    for shift, ellipse, xa, ya, xb, yb in rois or ():
        main.append(marker(0x5E, struct.pack(">BBBIIII", 0, 2 if ellipse else 1, shift, xa, ya, xb, yb)))
    main += list(main_extra)
    out = b"\xff\x4f" + b"".join(main)
    for ti, hdr, data in tiles:
        if sot12:
            out += struct.pack(">HHHIHH", 0xFF90, 12, ti, 14 + len(hdr) + 2 + len(data), 0, 1)
        else:
            out += struct.pack(">HHHIBB", 0xFF90, 10, ti, 12 + len(hdr) + 2 + len(data), 0, 1)
        out += hdr + b"\xff\x93" + data
    out += b"\xff\xd9"
    return (out, model, reduced) if reduce else (out, model)


def _cod_body(levels, xcb, ycb, cblk, transform, mct, zxy, sso, tsso, levels_byte, sxcod=None):
    scod = (zxy[0] << 3) | (zxy[1] << 4) | (0x20 if sxcod is not None else 0)
    lv = levels if levels_byte is None else levels_byte
    body = struct.pack(">BBHB", scod, 0, 1, mct) + bytes([lv, xcb - 2, ycb - 2, cblk, transform])
    if sso or tsso:
        v = 0
        if sso:
            v |= 0x8000 | sso[0] | sso[1] << 4
        if tsso:
            v |= 0x4000 | tsso[0] << 12 | tsso[1] << 13
        body += struct.pack(">H", v)
    if sxcod is not None:
        body += struct.pack(">H", sxcod)
    return body


def _tcq_dequant(idx, w, h, step):
    """jpx.zig's trellis dequantisation (D.4.1) of a complete code-block."""
    out = [0.0] * (w * h)
    state = 0
    for y0 in range(0, h, 4):
        for x in range(w):
            for y in range(y0, min(y0 + 4, h)):
                rec, qk = _tcq_recon(idx[y * w + x], state)
                out[y * w + x] = rec * step
                state = TCQ_NEXT[state][qk & 1]
    return out


# ------------------------------------------- multiple component transforms

def mct(index, kind, values, typ=3):
    """An MCT marker segment (T.801 A.3.7): kind 0 dependency, 1
    decorrelation, 2 offset; typ 0 i16, 1 i32, 2 f32, 3 f64."""
    fmt = {0: ">h", 1: ">i", 2: ">f", 3: ">d"}[typ]
    return marker(0x74, struct.pack(">HHH", 0, index | kind << 8 | typ << 10, 0) + b"".join(struct.pack(fmt, v) for v in values))


def _indices(lst):
    wide = max(lst) > 255
    return struct.pack(">H", len(lst) | (0x8000 if wide else 0)) + b"".join(struct.pack(">H" if wide else ">B", i) for i in lst)


def mcc(index, collections):
    """An MCC marker segment (T.801 A.3.8). collections: dicts with kind
    (0 dependency, 1 decorrelation, 3 wavelet), inputs, outputs, matrix
    (or kernel), offset, reversible, levels and origin (wavelet)."""
    body = struct.pack(">HBHH", 0, index, 0, len(collections))
    for c in collections:
        body += bytes([c["kind"]]) + _indices(c["inputs"]) + _indices(c["outputs"])
        if c["kind"] == 3:
            t = c["matrix"] | c.get("offset", 0) << 8 | c["levels"] << 16
            body += t.to_bytes(3, "big") + struct.pack(">I", c.get("origin", 0))
        else:
            t = c.get("matrix", 0) | c.get("offset", 0) << 8 | (1 << 16 if c.get("reversible") else 0)
            body += t.to_bytes(3, "big")
    return marker(0x75, body)


def mco(stages):
    return marker(0x77, bytes([len(stages)] + list(stages)))


def cbd(depths):
    """CBD: (precision, signed) of each output component."""
    return marker(0x78, struct.pack(">H", len(depths)) + bytes((p - 1) | (0x80 if s else 0) for p, s in depths))


def nlt(comp, depth, typ, params=b""):
    p, s = depth
    return marker(0x76, struct.pack(">HBB", comp, (p - 1) | (0x80 if s else 0), typ) + params)


def nlt_gamma(e, s, t, a, b):
    """Type 1 parameters: each an integer byte and a 16-bit fraction."""
    out = b""
    for v in (e, s, t, a, b):
        i = int(v)
        out += bytes([i]) + struct.pack(">H", int(round((v - i) * 65535)))
    return out


def nlt_lut(dmin, dmax, bits, values):
    size = 1 if bits <= 8 else 2 if bits <= 16 else 4
    fmt = {1: ">B", 2: ">H", 4: ">I"}[size]
    return (struct.pack(">HII", len(values) - 1, int(dmin * 4294967295), int(dmax * 4294967295)) + bytes([bits]) +
            b"".join(struct.pack(fmt, v) for v in values))


def dco(offsets, typ=1):
    fmt = {0: ">B", 1: ">h", 2: ">f", 3: ">d"}[typ]
    return marker(0x70, bytes([typ]) + b"".join(struct.pack(fmt, v) for v in offsets))


def _floor_div(a, b):
    return a // b


def rev_decorrelation_fwd(pv, t, n):
    """The forward of jpx.zig's reversible decorrelation (T.801 J-4 to
    J-6) for one pixel: integers in, integers out."""
    pv = list(pv)
    for l in reversed(range(n + 1)):
        col = n - 1 - l if l < n else n - 1
        td = int(t[l * n + col])
        if td == 0:
            continue
        s = sum(int(t[l * n + i]) * pv[i] for i in range(n) if i != col)
        fl = (2 * s + td) // (2 * td)
        pv[col] = pv[col] + fl if l < n else (1 if td > 0 else -1) * pv[col] + fl
    return pv


def rev_decorrelation_inv(pv, t, n):
    pv = list(pv)
    for l in range(n + 1):
        col = n - 1 - l if l < n else n - 1
        td = int(t[l * n + col])
        if td == 0:
            continue
        s = sum(int(t[l * n + i]) * pv[i] for i in range(n) if i != col)
        fl = (2 * s + td) // (2 * td)
        pv[col] = pv[col] - fl if l < n else (1 if td > 0 else -1) * (pv[col] - fl)
    return pv


def rev_dependency_fwd(w, t, off):
    """C from W for jpx.zig's reversible dependency transform (J-14, J-15)."""
    c = []
    for j in range(len(w)):
        if j == 0:
            c.append(w[j] - off[j])
            continue
        row = j * (j + 1) // 2 - 1
        tjj = int(t[row + j])
        s = tjj // 2 + sum(int(t[row + i]) * w[i] for i in range(j))
        c.append(w[j] - (s // tjj if tjj else 0) - off[j])
    return c


def irr_dependency_fwd(w, t, off):
    """C from W for the irreversible dependency transform (J-11, J-12)."""
    return [w[j] - off[j] - sum(t[j * (j - 1) // 2 + i] * w[i] for i in range(j)) for j in range(len(w))]


def irr_dependency_inv(c, t, off):
    w = []
    for j in range(len(c)):
        w.append(c[j] + off[j] + sum(t[j * (j - 1) // 2 + i] * w[i] for i in range(j)))
    return w


def wavelet_mct_fwd(v, k, levels, origin):
    """Forward of jpx.zig's wavelet-based transform (J.3.2) of one pixel's
    components."""
    m = len(v)
    o0, o1 = origin, origin + m
    v = list(v)
    for lev in range(1, levels + 1):
        first = -(-o0 // (1 << (lev - 1)))
        n = -(-o1 // (1 << (lev - 1))) - first
        lo, hi = lift_fwd(v[:n], first, k)
        v[:n] = lo + hi
    return v


def wavelet_mct_inv(v, k, levels, origin):
    m = len(v)
    o0, o1 = origin, origin + m
    v = list(v)
    for lev in range(levels, 0, -1):
        first = -(-o0 // (1 << (lev - 1)))
        n = -(-o1 // (1 << (lev - 1))) - first
        v[:n] = lift_inv(v[:n], first, k)
    return v
