#!/usr/bin/env python3
"""Generate src/pdf/js/unicode.zig: the Unicode tables of the JavaScript
interpreter (identifier characters, case mapping, Cased and
Case_Ignorable, simple case folding, canonical combining classes,
decompositions and compositions), from the Unicode database of this Python (unicodedata),
so they follow its Unicode version. Offline: the stable sets the
database does not expose (Other_ID_Start, Other_ID_Continue,
Pattern_Syntax, Pattern_White_Space, the word-break classes of
Case_Ignorable) are written out below.

    python3 scripts/gen-js-unicode.py | zig fmt --stdin > src/pdf/js/unicode.zig
"""
import sys
import unicodedata

MAX = 0x110000

OTHER_ID_START = [0x1885, 0x1886, 0x2118, 0x212E, 0x309B, 0x309C]
OTHER_ID_CONTINUE = [0x00B7, 0x0387, *range(0x1369, 0x1372), 0x19DA, 0x200C, 0x200D, 0x30FB, 0xFF65]
PATTERN_SYNTAX = [(0x21, 0x2F), (0x3A, 0x40), (0x5B, 0x5E), (0x60, 0x60), (0x7B, 0x7E), (0xA1, 0xA7), (0xA9, 0xA9),
                  (0xAB, 0xAC), (0xAE, 0xAE), (0xB0, 0xB1), (0xB6, 0xB6), (0xBB, 0xBB), (0xBF, 0xBF), (0xD7, 0xD7),
                  (0xF7, 0xF7), (0x2010, 0x2027), (0x2030, 0x203E), (0x2041, 0x2053), (0x2055, 0x205E),
                  (0x2190, 0x245F), (0x2500, 0x2775), (0x2794, 0x2BFF), (0x2E00, 0x2E7F), (0x3001, 0x3003),
                  (0x3008, 0x3020), (0x3030, 0x3030), (0xFD3E, 0xFD3F), (0xFE45, 0xFE46)]
PATTERN_WHITE_SPACE = [(0x09, 0x0D), (0x20, 0x20), (0x85, 0x85), (0x200E, 0x200F), (0x2028, 0x2029)]
# Word_Break MidLetter, MidNumLet and Single_Quote.
WORD_BREAK_MID = [0x27, 0x2E, 0x3A, 0xB7, 0x387, 0x55F, 0x5F4, 0x2018, 0x2019, 0x2024, 0x2027, 0xFE13, 0xFE52,
                  0xFE55, 0xFF07, 0xFF0E, 0xFF1A]


def in_ranges(cp, ranges):
    return any(a <= cp <= b for a, b in ranges)


def id_sets():
    start, cont = set(), set()
    for cp in range(MAX):
        cat = unicodedata.category(chr(cp))
        if cat in ("Lu", "Ll", "Lt", "Lm", "Lo", "Nl") or cp in OTHER_ID_START:
            start.add(cp)
    cont = set(start)
    for cp in range(MAX):
        cat = unicodedata.category(chr(cp))
        if cat in ("Mn", "Mc", "Nd", "Pc") or cp in OTHER_ID_CONTINUE:
            cont.add(cp)
    excl = lambda cp: in_ranges(cp, PATTERN_SYNTAX) or in_ranges(cp, PATTERN_WHITE_SPACE)
    return {c for c in start if not excl(c)}, {c for c in cont if not excl(c)}


def case_sets():
    """Cased (Lowercase, Uppercase, Lt; str.islower and str.isupper of
    one character follow the derived properties) and Case_Ignorable."""
    cased, ignorable = set(), set()
    for cp in range(MAX):
        c = chr(cp)
        cat = unicodedata.category(c)
        if c.islower() or c.isupper() or cat == "Lt":
            cased.add(cp)
        if cat in ("Mn", "Me", "Cf", "Lm", "Sk") or cp in WORD_BREAK_MID:
            ignorable.add(cp)
    return cased, ignorable


def ranges_of(cps):
    out = []
    for cp in sorted(cps):
        if out and out[-1][1] == cp - 1:
            out[-1][1] = cp
        else:
            out.append([cp, cp])
    return out


def case_tables(upper):
    """Single mappings as runs (first, last, delta, stride) and the
    multi-character ones."""
    single, multi = {}, []
    for cp in range(MAX):
        if 0xD800 <= cp < 0xE000:
            continue
        m = chr(cp).upper() if upper else chr(cp).lower()
        if m == chr(cp):
            continue
        if len(m) == 1:
            single[cp] = ord(m)
        else:
            multi.append((cp, [ord(c) for c in m]))
    runs = []
    for cp in sorted(single):
        d = single[cp] - cp
        if runs:
            r = runs[-1]
            stride = cp - r[1]
            if r[2] == d and (r[3] == stride or (r[0] == r[1] and stride in (1, 2))):
                r[1] = cp
                r[3] = stride
                continue
        runs.append([cp, cp, d, 1])
    return runs, multi


def canon(cp, upper_runs, upper_multi):
    """ES5 Canonicalize of a code unit (non-unicode, ignoreCase)."""
    m = chr(cp).upper()
    if len(m) != 1:
        return cp
    u = ord(m)
    if u > 0xFFFF or (cp >= 128 and u < 128):
        return cp
    return u


# Status S foldings that are not lowercase mappings (CaseFolding.txt;
# Unicode 14 made these pairs equivalent).
SIMPLE_FOLD_EXTRA = {0x1FD3: 0x0390, 0x1FE3: 0x03B0, 0xFB05: 0xFB06}


def simple_fold(cp):
    """Simple case folding (CaseFolding.txt, statuses C and S): the
    one-character full folding, else a one-character lowercase that
    status S gives where the full folding has more characters."""
    if cp in SIMPLE_FOLD_EXTRA:
        return SIMPLE_FOLD_EXTRA[cp]
    c = chr(cp)
    f = c.casefold()
    if len(f) == 1:
        return ord(f)
    lo = c.lower()
    if len(lo) == 1:
        return ord(lo)
    return cp


def is_hangul(cp):
    return 0xAC00 <= cp <= 0xD7A3


def normalization():
    """Canonical combining classes as ranges, and the full canonical
    decompositions (NFD) of the characters that have one, Hangul
    syllables aside (their decomposition is arithmetic)."""
    ccc = []
    decomp = []
    for cp in range(MAX):
        if 0xD800 <= cp < 0xE000:
            continue
        k = unicodedata.combining(chr(cp))
        if k:
            if ccc and ccc[-1][1] == cp - 1 and ccc[-1][2] == k:
                ccc[-1][1] = cp
            else:
                ccc.append([cp, cp, k])
        if is_hangul(cp):
            continue
        d = unicodedata.normalize("NFD", chr(cp))
        if d != chr(cp):
            decomp.append((cp, [ord(x) for x in d]))
    return ccc, decomp


def compatibility():
    """The compatibility decompositions (NFKD) that differ from the
    canonical ones: single characters as runs of one offset, the others
    in full."""
    runs, multi = [], []
    for cp in range(MAX):
        if 0xD800 <= cp < 0xE000 or is_hangul(cp):
            continue
        c = chr(cp)
        k = unicodedata.normalize("NFKD", c)
        if k == unicodedata.normalize("NFD", c):
            continue
        if len(k) == 1:
            t = ord(k)
            if runs and runs[-1][1] == cp - 1 and runs[-1][2] == t - cp:
                runs[-1][1] = cp
            else:
                runs.append([cp, cp, t - cp])
        else:
            multi.append((cp, [ord(x) for x in k]))
    return runs, multi


def compositions():
    """The canonical compositions: a starter and the character after it,
    and what the two compose to (the composition exclusions, which NFC
    never makes, left out), sorted by the pair."""
    pairs = []
    for cp in range(MAX):
        if 0xD800 <= cp < 0xE000 or is_hangul(cp):
            continue
        raw = unicodedata.decomposition(chr(cp))
        if not raw or raw.startswith("<"):
            continue
        parts = [int(x, 16) for x in raw.split()]
        if len(parts) == 2 and unicodedata.normalize("NFC", chr(parts[0]) + chr(parts[1])) == chr(cp):
            pairs.append((parts[0], parts[1], cp))
    pairs.sort()
    return pairs


def main():
    out = sys.stdout
    start, cont = id_sets()
    up_runs, up_multi = case_tables(True)
    lo_runs, lo_multi = case_tables(False)
    pairs = []
    for cp in range(0x10000):
        if 0xD800 <= cp < 0xE000:
            continue
        c = canon(cp, up_runs, up_multi)
        if c != cp:
            pairs.append((c, cp))
    pairs.sort()
    out.write("//! Unicode tables of the JavaScript interpreter (Unicode %s), made by\n" % unicodedata.unidata_version)
    out.write("//! scripts/gen-js-unicode.py: do not edit.\n\n")
    out.write("pub const version = \"%s\";\n\n" % unicodedata.unidata_version)

    def write_ranges(name, rs):
        out.write("pub const %s = [_][2]u21{\n" % name)
        for i in range(0, len(rs), 6):
            out.write("    " + " ".join(".{ 0x%X, 0x%X }," % (a, b) for a, b in rs[i:i + 6]) + "\n")
        out.write("};\n\n")

    write_ranges("id_start", ranges_of(start))
    write_ranges("id_continue", ranges_of(cont - start))
    cased, ignorable = case_sets()
    write_ranges("cased", ranges_of(cased))
    write_ranges("case_ignorable", ranges_of(ignorable))

    def write_runs(name, runs):
        out.write("/// first, last, delta, stride\n")
        out.write("pub const %s = [_]Run{\n" % name)
        for i in range(0, len(runs), 4):
            out.write("    " + " ".join(".{ .first = 0x%X, .last = 0x%X, .delta = %d, .stride = %d }," % tuple(r) for r in runs[i:i + 4]) + "\n")
        out.write("};\n\n")

    def write_multi(name, multi):
        out.write("pub const %s = [_]Multi{\n" % name)
        for cp, m in multi:
            ms = m + [0] * (3 - len(m))
            out.write("    .{ .cp = 0x%X, .len = %d, .to = .{ 0x%X, 0x%X, 0x%X } },\n" % (cp, len(m), *ms))
        out.write("};\n\n")

    out.write("pub const Run = struct { first: u21, last: u21, delta: i32, stride: u8 };\n")
    out.write("pub const Multi = struct { cp: u21, len: u8, to: [3]u21 };\n\n")
    write_runs("upper_runs", up_runs)
    write_multi("upper_multi", up_multi)
    write_runs("lower_runs", lo_runs)
    write_multi("lower_multi", lo_multi)
    out.write("/// (canonical, unit) for every code unit whose ES5 Canonicalize\n")
    out.write("/// differs from itself, by canonical value.\n")
    out.write("pub const canon_inverse = [_][2]u16{\n")
    for i in range(0, len(pairs), 8):
        out.write("    " + " ".join(".{ 0x%X, 0x%X }," % p for p in pairs[i:i + 8]) + "\n")
    out.write("};\n\n")

    # Simple case folding, for regular expressions with the i and u flags.
    fold = {}
    for cp in range(MAX):
        if 0xD800 <= cp < 0xE000:
            continue
        f = simple_fold(cp)
        if f != cp:
            fold[cp] = f
    runs = []
    for cp in sorted(fold):
        d = fold[cp] - cp
        if runs:
            r = runs[-1]
            stride = cp - r[1]
            if r[2] == d and (r[3] == stride or (r[0] == r[1] and stride in (1, 2))):
                r[1] = cp
                r[3] = stride
                continue
        runs.append([cp, cp, d, 1])
    write_runs("fold_runs", runs)
    inv = sorted((f, cp) for cp, f in fold.items())
    out.write("/// (folded, character) for every character whose simple case\n")
    out.write("/// folding differs from itself, by folded value.\n")
    out.write("pub const fold_inverse = [_][2]u21{\n")
    for i in range(0, len(inv), 8):
        out.write("    " + " ".join(".{ 0x%X, 0x%X }," % p for p in inv[i:i + 8]) + "\n")
    out.write("};\n\n")

    ccc, decomp = normalization()
    out.write("pub const Ccc = struct { first: u21, last: u21, class: u8 };\n\n")
    out.write("/// The canonical combining classes other than 0.\n")
    out.write("pub const ccc = [_]Ccc{\n")
    for i in range(0, len(ccc), 4):
        out.write("    " + " ".join(".{ .first = 0x%X, .last = 0x%X, .class = %d }," % tuple(r) for r in ccc[i:i + 4]) + "\n")
    out.write("};\n\n")
    data = []
    index = []
    for cp, d in decomp:
        index.append((cp, len(data), len(d)))
        data.extend(d)
    out.write("pub const Decomp = struct { cp: u21, off: u16, len: u8 };\n\n")
    out.write("/// The full canonical decomposition (NFD) of each character that has\n")
    out.write("/// one, Hangul syllables aside: decomp_data[off..][0..len].\n")
    out.write("pub const decomp = [_]Decomp{\n")
    for i in range(0, len(index), 4):
        out.write("    " + " ".join(".{ .cp = 0x%X, .off = %d, .len = %d }," % r for r in index[i:i + 4]) + "\n")
    out.write("};\n\n")
    out.write("pub const decomp_data = [_]u21{\n")
    for i in range(0, len(data), 10):
        out.write("    " + " ".join("0x%X," % x for x in data[i:i + 10]) + "\n")
    out.write("};\n\n")

    crun, cmulti = compatibility()
    out.write("/// Compatibility decompositions (NFKD) to one character that differ\n")
    out.write("/// from the canonical ones: first...last map to cp + delta.\n")
    out.write("pub const compat_runs = [_]Run{\n")
    for i in range(0, len(crun), 3):
        out.write("    " + " ".join(".{ .first = 0x%X, .last = 0x%X, .delta = %d, .stride = 1 }," % tuple(r) for r in crun[i:i + 3]) + "\n")
    out.write("};\n\n")
    cdata = []
    cindex = []
    for cp, d in cmulti:
        cindex.append((cp, len(cdata), len(d)))
        cdata.extend(d)
    out.write("/// The other compatibility decompositions that differ from the\n")
    out.write("/// canonical ones, in full: compat_data[off..][0..len].\n")
    out.write("pub const compat = [_]Decomp{\n")
    for i in range(0, len(cindex), 4):
        out.write("    " + " ".join(".{ .cp = 0x%X, .off = %d, .len = %d }," % r for r in cindex[i:i + 4]) + "\n")
    out.write("};\n\n")
    out.write("pub const compat_data = [_]u21{\n")
    for i in range(0, len(cdata), 10):
        out.write("    " + " ".join("0x%X," % x for x in cdata[i:i + 10]) + "\n")
    out.write("};\n\n")
    comp = compositions()
    out.write("/// Canonical compositions (NFC), Hangul aside: a starter, the\n")
    out.write("/// character after it, and their composite; sorted by the pair.\n")
    out.write("pub const compose = [_][3]u21{\n")
    for i in range(0, len(comp), 6):
        out.write("    " + " ".join(".{ 0x%X, 0x%X, 0x%X }," % p for p in comp[i:i + 6]) + "\n")
    out.write("};\n")
    print("fold %d runs %d, ccc ranges %d, decompositions %d (%d code points), compatibility %d runs %d more (%d code points), compositions %d" %
          (len(fold), len(runs), len(ccc), len(decomp), len(data), len(crun), len(cmulti), len(cdata), len(comp)), file=sys.stderr)


main()
