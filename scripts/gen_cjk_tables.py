#!/usr/bin/env python3
"""Generate the CJK text extraction tables in src/pdf/cjk/ (python3 stdlib only).

Sources, both from Adobe under the BSD-3-Clause license (src/pdf/cjk/LICENSE):
  - mapping-resources-pdf, pdf2unicode/Adobe-{Japan1,GB1,CNS1,Korea1}-UCS2:
    CID -> Unicode for the four Adobe CJK character collections;
  - cmap-resources: the predefined CMaps of ISO 32000-1 table 118 (character
    code -> CID) and the UniXX-UTF32-H CMaps, which say which CIDs are
    vertical presentation forms.

Outputs:
  src/pdf/cjk/tables.bin  zlib streams, one per table
  src/pdf/cjk/index.zig   where each table is, and what each CMap is
  src/pdf/cjk/LICENSE     the upstream license texts

Table formats (all integers are LEB128 varints, "zz" means zigzag-encoded):
  CID -> Unicode: count of CIDs, then per CID a tag: 0 = no mapping;
    1 = a sequence, followed by its length and its code points; t >= 2 = a
    single code point, zz(t - 2) away from the previous single code point.
  CMap: codespace count, then per range its byte length, low and high code;
    range count, then per range (sorted by length, then code) its byte
    length, zz(low - previous high), high - low, and zz(CID - previous end
    CID). A CMap that builds on another one (index.zig names the parent)
    holds only the codes that differ from the parent. The Unicode CMaps
    (UniXX-UCS2/UTF16) hold only their codespace and the codes the -V and -HW
    variants send to other CIDs than their Unicode value would: text
    extraction reads the other codes as UTF-16.

Usage: python3 scripts/gen_cjk_tables.py [--cache DIR]
  The pinned archives are downloaded to DIR (default: a temporary directory)
  unless they are already there, and checked against their SHA-256.
"""
import hashlib
import io
import os
import re
import sys
import tarfile
import tempfile
import urllib.request
import zlib

SOURCES = {
    "cmap-resources": (
        "https://github.com/adobe-type-tools/cmap-resources/archive/refs/tags/20231115.tar.gz",
        "a88c3beee8d2f139b47f9d7e932ec198be24991dd46fcaef2961b4b5ea855ea2",
        "cmap-resources-20231115",
    ),
    "mapping-resources-pdf": (
        "https://github.com/adobe-type-tools/mapping-resources-pdf/archive/refs/tags/20230118.tar.gz",
        "a94b66aaa851ae5de9427904e6fd1a8be2246d66572fa38104bf8fc1d7f5593a",
        "mapping-resources-pdf-20230118",
    ),
}

# Collection order is cjk.Collection's.
COLLECTIONS = [
    ("Japan1", "Adobe-Japan1-7", "UniJIS"),
    ("GB1", "Adobe-GB1-6", "UniGB"),
    ("CNS1", "Adobe-CNS1-7", "UniCNS"),
    ("Korea1", "Adobe-Korea1-2", "UniKS"),
]

# ISO 32000-1 table 118, without Identity-H/V. CMaps they build on
# (usecmap) are added automatically.
TABLE_118 = {
    "GB1": "GB-EUC-H GB-EUC-V GBpc-EUC-H GBpc-EUC-V GBK-EUC-H GBK-EUC-V GBKp-EUC-H GBKp-EUC-V GBK2K-H GBK2K-V",
    "CNS1": "B5pc-H B5pc-V HKscs-B5-H HKscs-B5-V ETen-B5-H ETen-B5-V ETenms-B5-H ETenms-B5-V CNS-EUC-H CNS-EUC-V",
    "Japan1": "83pv-RKSJ-H 90ms-RKSJ-H 90ms-RKSJ-V 90msp-RKSJ-H 90msp-RKSJ-V 90pv-RKSJ-H Add-RKSJ-H Add-RKSJ-V "
    "EUC-H EUC-V Ext-RKSJ-H Ext-RKSJ-V H V",
    "Korea1": "KSC-EUC-H KSC-EUC-V KSCms-UHC-H KSCms-UHC-V KSCms-UHC-HW-H KSCms-UHC-HW-V KSCpc-EUC-H",
}
# Unicode CMaps: table 118's, plus the JIS2004 and Pro variants that
# Japanese producers (pTeX's dvipdfmx, for one) name.
UNICODE = {
    "GB1": "UniGB-UCS2-H UniGB-UCS2-V UniGB-UTF16-H UniGB-UTF16-V",
    "CNS1": "UniCNS-UCS2-H UniCNS-UCS2-V UniCNS-UTF16-H UniCNS-UTF16-V",
    "Japan1": "UniJIS-UCS2-H UniJIS-UCS2-V UniJIS-UCS2-HW-H UniJIS-UCS2-HW-V UniJIS-UTF16-H UniJIS-UTF16-V "
    "UniJIS2004-UTF16-H UniJIS2004-UTF16-V UniJISPro-UCS2-V UniJISPro-UCS2-HW-V",
    "Korea1": "UniKS-UCS2-H UniKS-UCS2-V UniKS-UTF16-H UniKS-UTF16-V",
}


def fetch(cache):
    """{source name: {member path relative to the archive root: bytes}}"""
    out = {}
    for name, (url, sha, root) in SOURCES.items():
        path = os.path.join(cache, os.path.basename(root) + ".tar.gz")
        if not os.path.exists(path):
            print("downloading", url, file=sys.stderr)
            with urllib.request.urlopen(url) as r:
                data = r.read()
            with open(path, "wb") as f:
                f.write(data)
        data = open(path, "rb").read()
        got = hashlib.sha256(data).hexdigest()
        if got != sha:
            sys.exit("%s: SHA-256 %s, expected %s" % (path, got, sha))
        files = {}
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
            for m in tf.getmembers():
                if m.isfile() and m.name.startswith(root + "/"):
                    f = tf.extractfile(m)
                    assert f is not None
                    files[m.name[len(root) + 1:]] = f.read()
        out[name] = files
    return out


TOKEN = re.compile(rb"<([0-9a-fA-F]*)>|(-?\d+)|/([^\s/<>\[\]()%]+)|([A-Za-z]+)|(\[)|(\])|%[^\n]*")


def tokens(data):
    for m in TOKEN.finditer(data):
        if m.group(1) is not None:
            yield ("hex", m.group(1).decode())
        elif m.group(2) is not None:
            yield ("int", int(m.group(2)))
        elif m.group(3) is not None:
            yield ("name", m.group(3).decode())
        elif m.group(4) is not None:
            yield ("kw", m.group(4).decode())
        elif m.group(5) is not None:
            yield ("[", None)
        elif m.group(6) is not None:
            yield ("]", None)


class CMap:
    def __init__(self):
        self.parent: str | None = None
        self.wmode = 0
        self.codespace = []  # (len, lo, hi)
        self.cids = {}  # (len, code) -> cid
        self.uni = {}  # src code -> list of code points (bfchar/bfrange)


def utf16_points(h):
    units = [int(h[i:i + 4], 16) for i in range(0, len(h), 4)]
    out = []
    i = 0
    while i < len(units):
        u = units[i]
        if 0xD800 <= u < 0xDC00 and i + 1 < len(units) and 0xDC00 <= units[i + 1] < 0xE000:
            out.append(0x10000 + ((u - 0xD800) << 10) + (units[i + 1] - 0xDC00))
            i += 2
        else:
            out.append(u)
            i += 1
    return out


def parse_cmap(data):
    m = CMap()
    toks = list(tokens(data))
    i = 0

    def block(n):
        nonlocal i
        items = []
        i += 1
        while i < len(toks) and toks[i][0] in ("hex", "int", "[", "name"):
            if toks[i][0] == "[":
                arr = []
                i += 1
                while toks[i][0] != "]":
                    arr.append(toks[i][1])
                    i += 1
                items.append(("arr", arr))
            else:
                items.append(toks[i])
            i += 1
        return [items[k:k + n] for k in range(0, len(items) - n + 1, n)]

    while i < len(toks):
        t = toks[i]
        if t == ("kw", "usecmap"):
            m.parent = str(toks[i - 1][1])
        elif t == ("name", "WMode") and toks[i + 1][0] == "int":
            m.wmode = int(toks[i + 1][1])
        elif t == ("kw", "begincodespacerange"):
            for lo, hi in block(2):
                m.codespace.append((len(lo[1]) // 2, int(lo[1], 16), int(hi[1], 16)))
            continue
        elif t == ("kw", "begincidrange"):
            for lo, hi, cid in block(3):
                n = len(lo[1]) // 2
                for k in range(int(lo[1], 16), int(hi[1], 16) + 1):
                    m.cids[(n, k)] = cid[1] + k - int(lo[1], 16)
            continue
        elif t == ("kw", "begincidchar"):
            for src, cid in block(2):
                m.cids[(len(src[1]) // 2, int(src[1], 16))] = cid[1]
            continue
        elif t == ("kw", "beginbfchar"):
            for src, dst in block(2):
                m.uni[int(src[1], 16)] = utf16_points(dst[1])
            continue
        elif t == ("kw", "beginbfrange"):
            for lo, hi, dst in block(3):
                lo_c, hi_c = int(lo[1], 16), int(hi[1], 16)
                for k in range(lo_c, hi_c + 1):
                    if dst[0] == "arr":
                        m.uni[k] = utf16_points(dst[1][k - lo_c])
                    else:
                        base = utf16_points(dst[1])
                        m.uni[k] = base[:-1] + [base[-1] + k - lo_c]
            continue
        i += 1
    return m


def varint(v, out):
    assert v >= 0
    while v >= 0x80:
        out.append((v & 0x7F) | 0x80)
        v >>= 7
    out.append(v)


def zz(v):
    return v << 1 if v >= 0 else ((-v) << 1) - 1


def is_variation_selector(c):
    return 0xFE00 <= c <= 0xFE0F or 0xE0100 <= c <= 0xE01EF


def is_vertical_form(c):
    return 0xFE10 <= c <= 0xFE19 or 0xFE30 <= c <= 0xFE4F


def cid_to_unicode(ucs2, utf32_h):
    """CID -> list of code points. The UCS2 map gives vertical-form CIDs
    their base character; when the Unicode CMap sends a vertical
    presentation form (U+FE10-FE19, U+FE30-FE4F) to the CID, that form is
    used instead, like poppler's tables. Variation selectors are dropped:
    extracted text carries the base character."""
    table = {}
    for cid, cps in ucs2.uni.items():
        cps = [c for c in cps if not is_variation_selector(c)]
        if cps and cps != [0xFFFD]:
            table[cid] = cps
    for (_, code), cid in utf32_h.cids.items():
        if is_vertical_form(code) and cid != 0:
            table[cid] = [code]
    return table


def encode_cid_table(table):
    out = bytearray()
    count = max(table) + 1
    varint(count, out)
    prev = 0
    for cid in range(count):
        cps = table.get(cid)
        if not cps:
            varint(0, out)
        elif len(cps) == 1:
            varint(zz(cps[0] - prev) + 2, out)
            prev = cps[0]
        else:
            varint(1, out)
            varint(len(cps), out)
            for c in cps:
                varint(c, out)
    return bytes(out)


def ranges_of(cids):
    """{(len, code): cid} -> [(len, lo, hi, cid)] with maximal runs."""
    out = []
    for (n, code) in sorted(cids):
        cid = cids[(n, code)]
        if out and out[-1][0] == n and out[-1][2] + 1 == code and out[-1][3] + code - out[-1][1] == cid:
            out[-1][2] = code
        else:
            out.append([n, code, code, cid])
    return out


def encode_cmap(codespace, cids):
    out = bytearray()
    varint(len(codespace), out)
    for n, lo, hi in codespace:
        varint(n, out)
        varint(lo, out)
        varint(hi, out)
    rs = ranges_of(cids)
    varint(len(rs), out)
    prev_hi = 0
    prev_end = 0
    for n, lo, hi, cid in rs:
        varint(n, out)
        varint(zz(lo - prev_hi), out)
        varint(hi - lo, out)
        varint(zz(cid - prev_end), out)
        prev_hi = hi
        prev_end = cid + hi - lo
    return bytes(out)


def full_map(name, cmaps):
    m = cmaps[name]
    base = full_map(m.parent, cmaps) if m.parent else {}
    return {**base, **m.cids}


def main():
    args = sys.argv[1:]
    cache = None
    if args[:1] == ["--cache"]:
        cache = args[1]
        os.makedirs(cache, exist_ok=True)
    tmp = None
    if cache is None:
        tmp = tempfile.TemporaryDirectory()
        cache = tmp.name
    src = fetch(cache)
    res = src["cmap-resources"]
    maps = src["mapping-resources-pdf"]
    here = os.path.dirname(os.path.abspath(__file__))
    outdir = os.path.join(here, "..", "src", "pdf", "cjk")
    os.makedirs(outdir, exist_ok=True)

    blob = bytearray()

    def add(payload):
        z = zlib.compress(payload, 9)
        off = len(blob)
        blob.extend(z)
        return off, len(z), len(payload)

    cid_chunks = []
    cmap_entries = []  # (name, coll index, vertical, unicode, parent name, chunk)
    for ci, (coll, folder, uni_prefix) in enumerate(COLLECTIONS):
        ucs2 = parse_cmap(maps["pdf2unicode/Adobe-%s-UCS2" % coll])
        utf32 = parse_cmap(res["%s/CMap/%s-UTF32-H" % (folder, uni_prefix)])
        table = cid_to_unicode(ucs2, utf32)
        chunk = add(encode_cid_table(table))
        cid_chunks.append(chunk)
        print("%-7s CID->Unicode: %5d CIDs, %6d bytes" % (coll, max(table) + 1, chunk[1]), file=sys.stderr)

        # Encoding CMaps and everything they build on.
        cmaps = {}
        todo = TABLE_118[coll].split() + UNICODE[coll].split()
        while todo:
            name = todo.pop()
            if name in cmaps:
                continue
            cmaps[name] = parse_cmap(res["%s/CMap/%s" % (folder, name)])
            if cmaps[name].parent:
                todo.append(cmaps[name].parent)
        unicode_names = {n for n in cmaps if n.startswith("Uni")}

        # A standalone CMap that differs from another one in a few codes is
        # stored as that one plus the differences.
        full = {n: full_map(n, cmaps) for n in cmaps if n not in unicode_names}
        for name in sorted(full):
            m = cmaps[name]
            if m.parent:
                continue
            best = None
            for other in sorted(full):
                if other == name or cmaps[other].parent == name:
                    continue
                # No cycles: the other CMap must not build on this one.
                p = other
                while p and p != name:
                    p = cmaps[p].parent
                if p == name:
                    continue
                if not set(full[other]) <= set(full[name]):
                    continue
                diff = {k: v for k, v in full[name].items() if full[other].get(k) != v}
                cost = len(ranges_of(diff))
                if best is None or cost < best[0]:
                    best = (cost, other, diff)
            if best and best[0] * 2 < len(ranges_of(m.cids)):
                m.parent = best[1]
                m.cids = best[2]

        for name in sorted(cmaps):
            m = cmaps[name]
            codespace = m.codespace
            p = m
            while not codespace and p.parent:
                p = cmaps[p.parent]
                codespace = p.codespace
            vertical = m.wmode == 1 or name.endswith("-V")
            if name in unicode_names:
                # Keep only the codes that do not go to the CID of their own
                # Unicode value through the -H CMap (vertical and half-width
                # forms): those are read as UTF-16.
                if m.parent:
                    base = parse_cmap(res["%s/CMap/%s" % (folder, m.parent)])
                    cids = {k: v for k, v in m.cids.items() if base.cids.get(k) != v}
                else:
                    cids = {}
                chunk = add(encode_cmap(codespace, cids))
            else:
                chunk = add(encode_cmap(codespace, m.cids))
            cmap_entries.append((name, ci, vertical, name in unicode_names, m.parent, chunk))

    cmap_entries.sort(key=lambda e: e[0])
    index = {e[0]: k for k, e in enumerate(cmap_entries)}
    print("%d CMaps, %d bytes" % (len(cmap_entries), sum(e[5][1] for e in cmap_entries)), file=sys.stderr)
    print("tables.bin: %d bytes" % len(blob), file=sys.stderr)

    with open(os.path.join(outdir, "tables.bin"), "wb") as f:
        f.write(blob)
    coll_names = ["japan1", "gb1", "cns1", "korea1"]
    lines = [
        "//! Generated by scripts/gen_cjk_tables.py from Adobe's mapping-resources-pdf",
        "//! (20230118) and cmap-resources (20231115); do not edit. The table formats",
        "//! are described in the script.",
        "",
        "/// A zlib stream in tables.bin and the size of its decompressed data.",
        "pub const Chunk = struct { offset: u32, len: u32, raw_len: u32 };",
        "",
        "pub const CMap = struct {",
        "    name: []const u8,",
        "    collection: enum { japan1, gb1, cns1, korea1 },",
        "    vertical: bool,",
        "    /// Unicode CMap: codes are UTF-16; the table holds only the codes",
        "    /// that go elsewhere (vertical and half-width forms).",
        "    unicode: bool,",
        "    /// Index of the CMap this one builds on: its codes apply where this",
        "    /// one's do not.",
        "    parent: ?u8,",
        "    chunk: Chunk,",
        "};",
        "",
        "/// CID -> Unicode for Adobe-Japan1, Adobe-GB1, Adobe-CNS1 and Adobe-Korea1.",
        "pub const cid_to_unicode = [_]Chunk{",
    ]
    for off, n, raw in cid_chunks:
        lines.append("    .{ .offset = %d, .len = %d, .raw_len = %d }," % (off, n, raw))
    lines += ["};", "", "/// Predefined CMaps, sorted by name.", "pub const cmaps = [_]CMap{"]
    for name, ci, vertical, uni, parent, (off, n, raw) in cmap_entries:
        lines.append(
            '    .{ .name = "%s", .collection = .%s, .vertical = %s, .unicode = %s, .parent = %s, .chunk = .{ .offset = %d, .len = %d, .raw_len = %d } },'
            % (name, coll_names[ci], str(vertical).lower(), str(uni).lower(), index[parent] if parent else "null", off, n, raw)
        )
    lines += ["};", ""]
    with open(os.path.join(outdir, "index.zig"), "w") as f:
        f.write("\n".join(lines))
    with open(os.path.join(outdir, "LICENSE"), "wb") as f:
        f.write(b"Tables derived from Adobe's mapping-resources-pdf\n")
        f.write(b"(https://github.com/adobe-type-tools/mapping-resources-pdf):\n\n")
        f.write(maps["LICENSE.txt"].rstrip() + b"\n\n")
        f.write(b"Tables derived from Adobe's cmap-resources\n")
        f.write(b"(https://github.com/adobe-type-tools/cmap-resources):\n\n")
        f.write(res["LICENSE.md"].rstrip() + b"\n")
    if tmp:
        tmp.cleanup()


if __name__ == "__main__":
    main()
