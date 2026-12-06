#!/usr/bin/env python3
"""Generate src/pdf/std14.zig (standard-14 font metrics) from Adobe AFM files.

The AFM files ship inside pdftk-java's jar (iText's font resources):
    unzip -j $(brew --prefix pdftk-java)/libexec/pdftk-all.jar '*/fonts/*.afm' -d afm/
    python3 scripts/gen_std14_forms.py afm/ src/pdf/std14.zig

Only the region between the "BEGIN GENERATED" / "END GENERATED" markers of
the target file is rewritten; the hand-written code around it is kept.

Text fonts get widths for every WinAnsiEncoding code; Symbol and
ZapfDingbats get widths for their built-in encoding.
"""
import os
import sys

# WinAnsiEncoding glyph names, codes 32..255 (None = undefined).
WINANSI = {}
ascii_names = (
    "space exclam quotedbl numbersign dollar percent ampersand quotesingle parenleft parenright asterisk plus comma "
    "hyphen period slash zero one two three four five six seven eight nine colon semicolon less equal greater question "
    "at A B C D E F G H I J K L M N O P Q R S T U V W X Y Z bracketleft backslash bracketright asciicircum underscore "
    "grave a b c d e f g h i j k l m n o p q r s t u v w x y z braceleft bar braceright asciitilde"
).split()
for i, n in enumerate(ascii_names):
    WINANSI[32 + i] = n
high = {
    128: "Euro", 130: "quotesinglbase", 131: "florin", 132: "quotedblbase", 133: "ellipsis", 134: "dagger",
    135: "daggerdbl", 136: "circumflex", 137: "perthousand", 138: "Scaron", 139: "guilsinglleft", 140: "OE",
    142: "Zcaron", 145: "quoteleft", 146: "quoteright", 147: "quotedblleft", 148: "quotedblright", 149: "bullet",
    150: "endash", 151: "emdash", 152: "tilde", 153: "trademark", 154: "scaron", 155: "guilsinglright", 156: "oe",
    158: "zcaron", 159: "Ydieresis",
}
WINANSI.update(high)
latin1 = (
    "space exclamdown cent sterling currency yen brokenbar section dieresis copyright ordfeminine guillemotleft "
    "logicalnot hyphen registered macron degree plusminus twosuperior threesuperior acute mu paragraph periodcentered "
    "cedilla onesuperior ordmasculine guillemotright onequarter onehalf threequarters questiondown Agrave Aacute "
    "Acircumflex Atilde Adieresis Aring AE Ccedilla Egrave Eacute Ecircumflex Edieresis Igrave Iacute Icircumflex "
    "Idieresis Eth Ntilde Ograve Oacute Ocircumflex Otilde Odieresis multiply Oslash Ugrave Uacute Ucircumflex "
    "Udieresis Yacute Thorn germandbls agrave aacute acircumflex atilde adieresis aring ae ccedilla egrave eacute "
    "ecircumflex edieresis igrave iacute icircumflex idieresis eth ntilde ograve oacute ocircumflex otilde odieresis "
    "divide oslash ugrave uacute ucircumflex udieresis yacute thorn ydieresis"
).split()
for i, n in enumerate(latin1):
    WINANSI[160 + i] = n

FONTS = [
    "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique",
    "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic",
    "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique",
    "Symbol", "ZapfDingbats",
]


def parse_afm(path):
    m = {"by_name": {}, "by_code": {}}
    with open(path, encoding="latin-1") as f:
        for line in f:
            parts = line.split()
            if not parts:
                continue
            k = parts[0]
            if k in ("Ascender", "Descender", "CapHeight", "XHeight"):
                m[k] = int(float(parts[1]))
            elif k == "FontBBox":
                m[k] = [int(float(x)) for x in parts[1:5]]
            elif k == "C":
                fields = {}
                for item in line.split(";"):
                    t = item.split()
                    if len(t) >= 2:
                        fields[t[0]] = t[1]
                code = int(fields["C"])
                wx = int(float(fields.get("WX", "0")))
                name = fields.get("N")
                if name:
                    m["by_name"][name] = wx
                if code >= 0:
                    m["by_code"][code] = wx
    return m


def main():
    d = sys.argv[1]
    out = []
    w = out.append
    for name in FONTS:
        m = parse_afm(os.path.join(d, name + ".afm"))
        widths = [0] * 256
        if name in ("Symbol", "ZapfDingbats"):
            for c, wx in m["by_code"].items():
                if 0 <= c < 256:
                    widths[c] = wx
        else:
            for c, gname in WINANSI.items():
                widths[c] = m["by_name"].get(gname, 0)
            # Unused WinAnsi codes render as bullets in most viewers.
            for c in (127, 129, 141, 143, 144, 157):
                widths[c] = m["by_name"].get("bullet", 0)
        bbox = m["FontBBox"]
        asc = m.get("Ascender", bbox[3])
        desc = m.get("Descender", bbox[1])
        cap = m.get("CapHeight", asc)
        ident = name.replace("-", "_").lower()
        w("pub const %s: Metrics = .{" % ident)
        w("    .name = \"%s\"," % name)
        w("    .ascent = %d," % asc)
        w("    .descent = %d," % desc)
        w("    .cap_height = %d," % cap)
        w("    .bbox = .{ %d, %d, %d, %d }," % tuple(bbox))
        w("    .widths = .{")
        for row in range(0, 256, 16):
            w("        " + ", ".join(str(x) for x in widths[row:row + 16]) + ",")
        w("    },")
        w("};")
        w("")
    w("pub const all = [_]*const Metrics{")
    for name in FONTS:
        w("    &%s," % name.replace("-", "_").lower())
    w("};")
    target = sys.argv[2]
    with open(target) as f:
        src = f.read()
    begin = "// BEGIN GENERATED (scripts/gen_std14_forms.py)\n"
    end = "// END GENERATED\n"
    i = src.index(begin) + len(begin)
    j = src.index(end)
    with open(target, "w") as f:
        # Keep zig fmt from re-aligning the width tables.
        f.write(src[:i] + "// zig fmt: off\n" + "\n".join(out) + "\n// zig fmt: on\n" + src[j:])

main()
