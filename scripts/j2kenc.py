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


def part1_block(values, w, h, orient, vsc=False):
    """All coding passes of a Part 1 code-block in one codeword segment:
    (bit-planes coded, number of passes, bytes)."""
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

    def code_sig(x, y, y0, p, cx_known=None):
        i = y * w + x
        bit = (mags[i] >> p) & 1
        if cx_known is None:
            hh, vv, dd = ctx(x, y, y0)
            mq.encode(_zc(hh, vv, dd, orient), bit)
        if bit:
            c, xor = sc(x, y, y0)
            mq.encode(c, neg[i] ^ xor)
            sig[i] = 1
        return bit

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
            for y0 in range(0, h, 4):
                for x in range(w):
                    for y in range(y0, min(y0 + 4, h)):
                        i = y * w + x
                        if not sig[i] or visited[i]:
                            continue
                        if refined[i]:
                            c = 16
                        else:
                            c = 15 if sum(ctx(x, y, y0)) else 14
                        mq.encode(c, (mags[i] >> p) & 1)
                        refined[i] = 1
            npasses += 1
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
    return nbp, npasses, mq.flush()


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
