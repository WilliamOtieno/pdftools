//! Simple-font encodings and glyph names.
//!
//!   standard, win_ansi, mac_roman, pdf_doc, symbol: [256]u21 code -> Unicode (0 = undefined)
//!   glyphToUnicode("Aacute") -> 0xC1, also uniXXXX, uXXXX[XX], "f_i", "a.sc", TeX names
//!   glyphToUtf8(buf, name) -> UTF-8 (handles ligature names that map to several chars)
//!   winAnsiCode(cp) -> WinAnsiEncoding byte for a code point (for width lookups)
const std = @import("std");
const textstr = @import("textstr.zig");

pub const Table = [256]u21;

fn asciiBase() Table {
    var t: Table = @splat(0);
    for (32..127) |c| t[c] = @intCast(c);
    return t;
}

/// StandardEncoding (Type 1 default).
pub const standard: Table = blk: {
    var t = asciiBase();
    t[39] = 0x2019; // quoteright
    t[96] = 0x2018; // quoteleft
    const hi = [_]struct { u8, u21 }{
        .{ 161, 0xA1 },   .{ 162, 0xA2 },   .{ 163, 0xA3 },   .{ 164, 0x2044 }, .{ 165, 0xA5 },
        .{ 166, 0x192 },  .{ 167, 0xA7 },   .{ 168, 0xA4 },   .{ 169, 0x27 },   .{ 170, 0x201C },
        .{ 171, 0xAB },   .{ 172, 0x2039 }, .{ 173, 0x203A }, .{ 174, 0xFB01 }, .{ 175, 0xFB02 },
        .{ 177, 0x2013 }, .{ 178, 0x2020 }, .{ 179, 0x2021 }, .{ 180, 0xB7 },   .{ 182, 0xB6 },
        .{ 183, 0x2022 }, .{ 184, 0x201A }, .{ 185, 0x201E }, .{ 186, 0x201D }, .{ 187, 0xBB },
        .{ 188, 0x2026 }, .{ 189, 0x2030 }, .{ 191, 0xBF },   .{ 193, 0x60 },   .{ 194, 0xB4 },
        .{ 195, 0x2C6 },  .{ 196, 0x2DC },  .{ 197, 0xAF },   .{ 198, 0x2D8 },  .{ 199, 0x2D9 },
        .{ 200, 0xA8 },   .{ 202, 0x2DA },  .{ 203, 0xB8 },   .{ 205, 0x2DD },  .{ 206, 0x2DB },
        .{ 207, 0x2C7 },  .{ 208, 0x2014 }, .{ 225, 0xC6 },   .{ 227, 0xAA },   .{ 232, 0x141 },
        .{ 233, 0xD8 },   .{ 234, 0x152 },  .{ 235, 0xBA },   .{ 241, 0xE6 },   .{ 245, 0x131 },
        .{ 248, 0x142 },  .{ 249, 0xF8 },   .{ 250, 0x153 },  .{ 251, 0xDF },
    };
    for (hi) |e| t[e[0]] = e[1];
    break :blk t;
};

const cp1252_80 = [32]u21{
    0x20AC, 0,      0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0,      0x017D, 0,
    0,      0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0,      0x017E, 0x0178,
};

/// WinAnsiEncoding (Windows code page 1252).
pub const win_ansi: Table = blk: {
    var t = asciiBase();
    for (0..32) |i| t[0x80 + i] = cp1252_80[i];
    for (0xA0..0x100) |c| t[c] = @intCast(c);
    t[0x7F] = 0x2022;
    // Undefined codes render as bullets in Acrobat.
    for ([_]u8{ 0x81, 0x8D, 0x8F, 0x90, 0x9D }) |c| t[c] = 0x2022;
    break :blk t;
};

/// MacRomanEncoding (Mac OS Roman; 0xDB is the currency sign as in PDF).
pub const mac_roman: Table = blk: {
    var t = asciiBase();
    const hi = [128]u21{
        0xC4,   0xC5,   0xC7,   0xC9,   0xD1,   0xD6,   0xDC,   0xE1,   0xE0,   0xE2,   0xE4,   0xE3,  0xE5,   0xE7,   0xE9,   0xE8,
        0xEA,   0xEB,   0xED,   0xEC,   0xEE,   0xEF,   0xF1,   0xF3,   0xF2,   0xF4,   0xF6,   0xF5,  0xFA,   0xF9,   0xFB,   0xFC,
        0x2020, 0xB0,   0xA2,   0xA3,   0xA7,   0x2022, 0xB6,   0xDF,   0xAE,   0xA9,   0x2122, 0xB4,  0xA8,   0x2260, 0xC6,   0xD8,
        0x221E, 0xB1,   0x2264, 0x2265, 0xA5,   0xB5,   0x2202, 0x2211, 0x220F, 0x3C0,  0x222B, 0xAA,  0xBA,   0x3A9,  0xE6,   0xF8,
        0xBF,   0xA1,   0xAC,   0x221A, 0x192,  0x2248, 0x2206, 0xAB,   0xBB,   0x2026, 0xA0,   0xC0,  0xC3,   0xD5,   0x152,  0x153,
        0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0xF7,   0x25CA, 0xFF,   0x178,  0x2044, 0xA4,  0x2039, 0x203A, 0xFB01, 0xFB02,
        0x2021, 0xB7,   0x201A, 0x201E, 0x2030, 0xC2,   0xCA,   0xC1,   0xCB,   0xC8,   0xCD,   0xCE,  0xCF,   0xCC,   0xD3,   0xD4,
        0xF8FF, 0xD2,   0xDA,   0xDB,   0xD9,   0x131,  0x2C6,  0x2DC,  0xAF,   0x2D8,  0x2D9,  0x2DA, 0xB8,   0x2DD,  0x2DB,  0x2C7,
    };
    for (0..128) |i| t[0x80 + i] = hi[i];
    break :blk t;
};

/// PDFDocEncoding.
pub const pdf_doc: Table = blk: {
    var t: Table = @splat(0);
    for (0..256) |c| t[c] = textstr.pdfDocToCodepoint(@intCast(c));
    for (0..0x18) |c| t[c] = 0;
    break :blk t;
};

/// Built-in encoding of the Symbol font.
pub const symbol: Table = blk: {
    var t: Table = @splat(0);
    const lo = [95]u21{
        0x20,   0x21,  0x2200, 0x23,  0x2203, 0x25,  0x26,  0x220B, 0x28,  0x29,  0x2217, 0x2B,  0x2C,   0x2212, 0x2E,   0x2F,
        0x30,   0x31,  0x32,   0x33,  0x34,   0x35,  0x36,  0x37,   0x38,  0x39,  0x3A,   0x3B,  0x3C,   0x3D,   0x3E,   0x3F,
        0x2245, 0x391, 0x392,  0x3A7, 0x394,  0x395, 0x3A6, 0x393,  0x397, 0x399, 0x3D1,  0x39A, 0x39B,  0x39C,  0x39D,  0x39F,
        0x3A0,  0x398, 0x3A1,  0x3A3, 0x3A4,  0x3A5, 0x3C2, 0x3A9,  0x39E, 0x3A8, 0x396,  0x5B,  0x2234, 0x5D,   0x22A5, 0x5F,
        0xF8E5, 0x3B1, 0x3B2,  0x3C7, 0x3B4,  0x3B5, 0x3C6, 0x3B3,  0x3B7, 0x3B9, 0x3D5,  0x3BA, 0x3BB,  0x3BC,  0x3BD,  0x3BF,
        0x3C0,  0x3B8, 0x3C1,  0x3C3, 0x3C4,  0x3C5, 0x3D6, 0x3C9,  0x3BE, 0x3C8, 0x3B6,  0x7B,  0x7C,   0x7D,   0x223C,
    };
    for (0..95) |i| t[0x20 + i] = lo[i];
    const hi = [_]struct { u8, u21 }{
        .{ 0xA0, 0x20AC }, .{ 0xA1, 0x3D2 },  .{ 0xA2, 0x2032 }, .{ 0xA3, 0x2264 }, .{ 0xA4, 0x2044 },
        .{ 0xA5, 0x221E }, .{ 0xA6, 0x192 },  .{ 0xA7, 0x2663 }, .{ 0xA8, 0x2666 }, .{ 0xA9, 0x2665 },
        .{ 0xAA, 0x2660 }, .{ 0xAB, 0x2194 }, .{ 0xAC, 0x2190 }, .{ 0xAD, 0x2191 }, .{ 0xAE, 0x2192 },
        .{ 0xAF, 0x2193 }, .{ 0xB0, 0xB0 },   .{ 0xB1, 0xB1 },   .{ 0xB2, 0x2033 }, .{ 0xB3, 0x2265 },
        .{ 0xB4, 0xD7 },   .{ 0xB5, 0x221D }, .{ 0xB6, 0x2202 }, .{ 0xB7, 0x2022 }, .{ 0xB8, 0xF7 },
        .{ 0xB9, 0x2260 }, .{ 0xBA, 0x2261 }, .{ 0xBB, 0x2248 }, .{ 0xBC, 0x2026 }, .{ 0xBD, 0x23D0 },
        .{ 0xBE, 0x23AF }, .{ 0xBF, 0x21B5 }, .{ 0xC0, 0x2135 }, .{ 0xC1, 0x2111 }, .{ 0xC2, 0x211C },
        .{ 0xC3, 0x2118 }, .{ 0xC4, 0x2297 }, .{ 0xC5, 0x2295 }, .{ 0xC6, 0x2205 }, .{ 0xC7, 0x2229 },
        .{ 0xC8, 0x222A }, .{ 0xC9, 0x2283 }, .{ 0xCA, 0x2287 }, .{ 0xCB, 0x2284 }, .{ 0xCC, 0x2282 },
        .{ 0xCD, 0x2286 }, .{ 0xCE, 0x2208 }, .{ 0xCF, 0x2209 }, .{ 0xD0, 0x2220 }, .{ 0xD1, 0x2207 },
        .{ 0xD2, 0xAE },   .{ 0xD3, 0xA9 },   .{ 0xD4, 0x2122 }, .{ 0xD5, 0x220F }, .{ 0xD6, 0x221A },
        .{ 0xD7, 0x22C5 }, .{ 0xD8, 0xAC },   .{ 0xD9, 0x2227 }, .{ 0xDA, 0x2228 }, .{ 0xDB, 0x21D4 },
        .{ 0xDC, 0x21D0 }, .{ 0xDD, 0x21D1 }, .{ 0xDE, 0x21D2 }, .{ 0xDF, 0x21D3 }, .{ 0xE0, 0x25CA },
        .{ 0xE1, 0x2329 }, .{ 0xE2, 0xAE },   .{ 0xE3, 0xA9 },   .{ 0xE4, 0x2122 }, .{ 0xE5, 0x2211 },
        .{ 0xF1, 0x232A }, .{ 0xF2, 0x222B }, .{ 0xF3, 0x2320 }, .{ 0xF5, 0x2321 },
    };
    for (hi) |e| t[e[0]] = e[1];
    break :blk t;
};

/// TeX OT1 (cmr) text encoding, for fonts whose glyphs are only known by
/// code (pdfTeX bitmap Type 3 fonts name them `a<code>`).
pub const tex_ot1: Table = blk: {
    var t = asciiBase();
    const lo = [32]u21{
        0x393, 0x394, 0x398, 0x39B, 0x39E, 0x3A0, 0x3A3, 0x3A5, 0x3A6, 0x3A8, 0x3A9, 0xFB00, 0xFB01, 0xFB02, 0xFB03, 0xFB04,
        0x131, 0x237, 0x60,  0xB4,  0x2C7, 0x2D8, 0xAF,  0x2DA, 0xB8,  0xDF,  0xE6,  0x153,  0xF8,   0xC6,   0x152,  0xD8,
    };
    for (0..32) |i| t[i] = lo[i];
    t[0x20] = 0; // "suppress" (the stroke of Ł)
    t[0x22] = 0x201D;
    t[0x27] = 0x2019;
    t[0x3C] = 0xA1;
    t[0x3E] = 0xBF;
    t[0x5C] = 0x201C;
    t[0x5E] = 0x2C6;
    t[0x5F] = 0x2D9;
    t[0x60] = 0x2018;
    t[0x7B] = 0x2013;
    t[0x7C] = 0x2014;
    t[0x7D] = 0x2DD;
    t[0x7E] = 0x2DC;
    t[0x7F] = 0xA8;
    break :blk t;
};

/// TeX T1 (Cork) encoding.
pub const tex_t1: Table = blk: {
    var t = asciiBase();
    const lo = [32]u21{
        0x60,   0xB4,   0x2C6,  0x2DC, 0xA8, 0x2DD,  0x2DA,  0x2C7, 0x2D8, 0xAF,  0x2D9, 0xB8,   0x2DB,  0x201A, 0x2039, 0x203A,
        0x201C, 0x201D, 0x201E, 0xAB,  0xBB, 0x2013, 0x2014, 0,     0,     0x131, 0x237, 0xFB00, 0xFB01, 0xFB02, 0xFB03, 0xFB04,
    };
    for (0..32) |i| t[i] = lo[i];
    t[0x20] = 0x20; // visible space
    t[0x27] = 0x2019;
    t[0x60] = 0x2018;
    t[0x7F] = 0x2D;
    const hi = [64]u21{
        0x102, 0x104, 0x106, 0x10C, 0x10E, 0x11A, 0x118, 0x11E, 0x139, 0x13D, 0x141, 0x143, 0x147, 0x14A, 0x150, 0x154,
        0x158, 0x15A, 0x160, 0x15E, 0x164, 0x162, 0x170, 0x16E, 0x178, 0x179, 0x17D, 0x17B, 0x132, 0x130, 0x111, 0xA7,
        0x103, 0x105, 0x107, 0x10D, 0x10F, 0x11B, 0x119, 0x11F, 0x13A, 0x13E, 0x142, 0x144, 0x148, 0x14B, 0x151, 0x155,
        0x159, 0x15B, 0x161, 0x15F, 0x165, 0x163, 0x171, 0x16F, 0xFF,  0x17A, 0x17E, 0x17C, 0x133, 0xA1,  0xBF,  0xA3,
    };
    for (0..64) |i| t[0x80 + i] = hi[i];
    for (0xC0..0x100) |c| t[c] = @intCast(c);
    t[0xD7] = 0x152;
    t[0xDF] = 0x1E9E;
    t[0xF7] = 0x153;
    t[0xFF] = 0xDF;
    break :blk t;
};

pub const BaseEncoding = enum { standard, win_ansi, mac_roman, pdf_doc, symbol, mac_expert };

pub fn table(e: BaseEncoding) *const Table {
    return switch (e) {
        .standard, .mac_expert => &standard,
        .win_ansi => &win_ansi,
        .mac_roman => &mac_roman,
        .pdf_doc => &pdf_doc,
        .symbol => &symbol,
    };
}

pub fn baseFromName(name: []const u8) ?BaseEncoding {
    if (std.mem.eql(u8, name, "WinAnsiEncoding")) return .win_ansi;
    if (std.mem.eql(u8, name, "MacRomanEncoding")) return .mac_roman;
    if (std.mem.eql(u8, name, "StandardEncoding")) return .standard;
    if (std.mem.eql(u8, name, "PDFDocEncoding")) return .pdf_doc;
    if (std.mem.eql(u8, name, "MacExpertEncoding")) return .mac_expert;
    return null;
}

/// WinAnsiEncoding code for a code point (inverse of `win_ansi`).
pub fn winAnsiCode(cp: u21) ?u8 {
    if (cp >= 0x20 and cp < 0x7F) return @intCast(cp);
    if (cp >= 0xA0 and cp <= 0xFF) return @intCast(cp);
    for (cp1252_80, 0..) |c, i| if (c == cp and c != 0) return @intCast(0x80 + i);
    return null;
}

// Glyph names

const KV = struct { []const u8, u21 };

/// Entries for consecutive code points starting at `start`; "-" skips one.
fn seq(comptime start: u21, comptime names: []const u8) []const KV {
    @setEvalBranchQuota(100_000);
    comptime var list: []const KV = &.{};
    comptime var cp: u21 = start;
    comptime var it = std.mem.tokenizeAny(u8, names, " \n");
    inline while (comptime it.next()) |n| {
        if (!std.mem.eql(u8, n, "-")) list = list ++ [_]KV{.{ n, cp }};
        cp += 1;
    }
    return list;
}

const latin1 = seq(0xA1,
    \\exclamdown cent sterling currency yen brokenbar section dieresis copyright ordfeminine
    \\guillemotleft logicalnot sfthyphen registered macron degree plusminus twosuperior threesuperior
    \\acute mu paragraph periodcentered cedilla onesuperior ordmasculine guillemotright onequarter
    \\onehalf threequarters questiondown Agrave Aacute Acircumflex Atilde Adieresis Aring AE Ccedilla
    \\Egrave Eacute Ecircumflex Edieresis Igrave Iacute Icircumflex Idieresis Eth Ntilde Ograve Oacute
    \\Ocircumflex Otilde Odieresis multiply Oslash Ugrave Uacute Ucircumflex Udieresis Yacute Thorn
    \\germandbls agrave aacute acircumflex atilde adieresis aring ae ccedilla egrave eacute ecircumflex
    \\edieresis igrave iacute icircumflex idieresis eth ntilde ograve oacute ocircumflex otilde
    \\odieresis divide oslash ugrave uacute ucircumflex udieresis yacute thorn ydieresis
);

const latin_ext_a = seq(0x100,
    \\Amacron amacron Abreve abreve Aogonek aogonek Cacute cacute Ccircumflex ccircumflex Cdotaccent
    \\cdotaccent Ccaron ccaron Dcaron dcaron Dcroat dcroat Emacron emacron Ebreve ebreve Edotaccent
    \\edotaccent Eogonek eogonek Ecaron ecaron Gcircumflex gcircumflex Gbreve gbreve Gdotaccent
    \\gdotaccent Gcommaaccent gcommaaccent Hcircumflex hcircumflex Hbar hbar Itilde itilde Imacron
    \\imacron Ibreve ibreve Iogonek iogonek Idotaccent dotlessi IJ ij Jcircumflex jcircumflex
    \\Kcommaaccent kcommaaccent kgreenlandic Lacute lacute Lcommaaccent lcommaaccent Lcaron lcaron
    \\Ldot ldot Lslash lslash Nacute nacute Ncommaaccent ncommaaccent Ncaron ncaron napostrophe Eng
    \\eng Omacron omacron Obreve obreve Ohungarumlaut ohungarumlaut OE oe Racute racute Rcommaaccent
    \\rcommaaccent Rcaron rcaron Sacute sacute Scircumflex scircumflex Scedilla scedilla Scaron scaron
    \\Tcommaaccent tcommaaccent Tcaron tcaron Tbar tbar Utilde utilde Umacron umacron Ubreve ubreve
    \\Uring uring Uhungarumlaut uhungarumlaut Uogonek uogonek Wcircumflex wcircumflex Ycircumflex
    \\ycircumflex Ydieresis Zacute zacute Zdotaccent zdotaccent Zcaron zcaron longs
);

const greek_upper = seq(0x391,
    \\Alpha Beta Gamma Delta Epsilon Zeta Eta Theta Iota Kappa Lambda Mu Nu Xi Omicron Pi Rho -
    \\Sigma Tau Upsilon Phi Chi Psi Omega
);

const greek_lower = seq(0x3B1,
    \\alpha beta gamma delta epsilon zeta eta theta iota kappa lambda - nu xi omicron pi rho sigma1
    \\sigma tau upsilon phi chi psi omega
);

const digits = seq('0', "zero one two three four five six seven eight nine");

const misc = [_]KV{
    // ASCII punctuation
    .{ "space", 0x20 },               .{ "exclam", 0x21 },              .{ "quotedbl", 0x22 },
    .{ "numbersign", 0x23 },          .{ "dollar", 0x24 },              .{ "percent", 0x25 },
    .{ "ampersand", 0x26 },           .{ "quotesingle", 0x27 },         .{ "parenleft", 0x28 },
    .{ "parenright", 0x29 },          .{ "asterisk", 0x2A },            .{ "plus", 0x2B },
    .{ "comma", 0x2C },               .{ "hyphen", 0x2D },              .{ "period", 0x2E },
    .{ "slash", 0x2F },               .{ "colon", 0x3A },               .{ "semicolon", 0x3B },
    .{ "less", 0x3C },                .{ "equal", 0x3D },               .{ "greater", 0x3E },
    .{ "question", 0x3F },            .{ "at", 0x40 },                  .{ "bracketleft", 0x5B },
    .{ "backslash", 0x5C },           .{ "bracketright", 0x5D },        .{ "asciicircum", 0x5E },
    .{ "underscore", 0x5F },          .{ "grave", 0x60 },               .{ "braceleft", 0x7B },
    .{ "bar", 0x7C },                 .{ "braceright", 0x7D },          .{ "asciitilde", 0x7E },
    .{ "nbspace", 0xA0 },             .{ "nonbreakingspace", 0xA0 },    .{ "quoteleft", 0x2018 },
    .{ "quoteright", 0x2019 },        .{ "quotesinglbase", 0x201A },    .{ "quotereversed", 0x201B },
    .{ "quotedblleft", 0x201C },      .{ "quotedblright", 0x201D },     .{ "quotedblbase", 0x201E },
    .{ "dagger", 0x2020 },            .{ "daggerdbl", 0x2021 },         .{ "bullet", 0x2022 },
    .{ "onedotenleader", 0x2024 },    .{ "twodotenleader", 0x2025 },    .{ "ellipsis", 0x2026 },
    .{ "perthousand", 0x2030 },       .{ "minute", 0x2032 },            .{ "second", 0x2033 },
    .{ "guilsinglleft", 0x2039 },     .{ "guilsinglright", 0x203A },    .{ "exclamdbl", 0x203C },
    .{ "fraction", 0x2044 },          .{ "Euro", 0x20AC },              .{ "euro", 0x20AC },
    .{ "trademark", 0x2122 },         .{ "endash", 0x2013 },            .{ "emdash", 0x2014 },
    .{ "figuredash", 0x2012 },        .{ "horizontalbar", 0x2015 },     .{ "dbllowline", 0x2017 },
    .{ "florin", 0x192 },             .{ "circumflex", 0x2C6 },         .{ "caron", 0x2C7 },
    .{ "breve", 0x2D8 },              .{ "dotaccent", 0x2D9 },          .{ "ring", 0x2DA },
    .{ "ogonek", 0x2DB },             .{ "tilde", 0x2DC },              .{ "hungarumlaut", 0x2DD },
    .{ "dotlessj", 0x237 },           .{ "uni0237", 0x237 },            .{ "Schwa", 0x18F },
    .{ "schwa", 0x259 },              .{ "Ohorn", 0x1A0 },              .{ "ohorn", 0x1A1 },
    .{ "Uhorn", 0x1AF },              .{ "uhorn", 0x1B0 },              .{ "Gcaron", 0x1E6 },
    .{ "gcaron", 0x1E7 },             .{ "Aringacute", 0x1FA },         .{ "aringacute", 0x1FB },
    .{ "AEacute", 0x1FC },            .{ "aeacute", 0x1FD },            .{ "Oslashacute", 0x1FE },
    .{ "oslashacute", 0x1FF },        .{ "Scommaaccent", 0x218 },       .{ "scommaaccent", 0x219 },
    .{ "Tcommaaccent", 0x162 },       .{ "afii61289", 0x2113 },         .{ "lscript", 0x2113 },
    .{ "Wgrave", 0x1E80 },            .{ "wgrave", 0x1E81 },            .{ "Wacute", 0x1E82 },
    .{ "wacute", 0x1E83 },            .{ "Wdieresis", 0x1E84 },         .{ "wdieresis", 0x1E85 },
    .{ "Ygrave", 0x1EF2 },            .{ "ygrave", 0x1EF3 },            .{ "Ng", 0x14A },
    .{ "ng", 0x14B },                 .{ "Dslash", 0x110 },             .{ "dslash", 0x111 },
    .{ "Lcommaaccent", 0x13B },       .{ "kcedilla", 0x137 },           .{ "Kcedilla", 0x136 },
    .{ "Ncedilla", 0x145 },           .{ "ncedilla", 0x146 },           .{ "Rcedilla", 0x156 },
    .{ "rcedilla", 0x157 },           .{ "Gcedilla", 0x122 },           .{ "gcedilla", 0x123 },
    .{ "Lcedilla", 0x13B },           .{ "lcedilla", 0x13C },           .{ "Tcedilla", 0x162 },
    .{ "tcedilla", 0x163 },           .{ "Idot", 0x130 },               .{ "Zdot", 0x17B },
    .{ "zdot", 0x17C },               .{ "Edot", 0x116 },               .{ "edot", 0x117 },
    .{ "Gdot", 0x120 },               .{ "gdot", 0x121 },               .{ "Cdot", 0x10A },
    .{ "cdot", 0x10B },               .{ "Odblacute", 0x150 },          .{ "odblacute", 0x151 },
    .{ "Udblacute", 0x170 },          .{ "udblacute", 0x171 },          .{ "dotlessI", 0x49 },
    // Ligatures
    .{ "ff", 0xFB00 },                .{ "fi", 0xFB01 },                .{ "fl", 0xFB02 },
    .{ "ffi", 0xFB03 },               .{ "ffl", 0xFB04 },               .{ "longst", 0xFB05 },
    .{ "st", 0xFB06 },
    // Greek extras / TeX math italic variants
                   .{ "mugreek", 0x3BC },            .{ "theta1", 0x3D1 },
    .{ "Upsilon1", 0x3D2 },           .{ "phi1", 0x3D5 },               .{ "omega1", 0x3D6 },
    .{ "pi1", 0x3D6 },                .{ "rho1", 0x3F1 },               .{ "epsilon1", 0x3F5 },
    .{ "kappa1", 0x3F0 },             .{ "sigmafinal", 0x3C2 },         .{ "Ohm", 0x2126 },
    .{ "Omegagreek", 0x3A9 },         .{ "Deltagreek", 0x394 },         .{ "increment", 0x2206 },
    .{ "Alphatonos", 0x386 },         .{ "alphatonos", 0x3AC },         .{ "epsilontonos", 0x3AD },
    .{ "etatonos", 0x3AE },           .{ "iotatonos", 0x3AF },          .{ "omicrontonos", 0x3CC },
    .{ "upsilontonos", 0x3CD },       .{ "omegatonos", 0x3CE },         .{ "iotadieresis", 0x3CA },
    .{ "upsilondieresis", 0x3CB },
    // Math and symbols
       .{ "minus", 0x2212 },             .{ "minusplus", 0x2213 },
    .{ "asteriskmath", 0x2217 },      .{ "divisionslash", 0x2215 },     .{ "bulletoperator", 0x2219 },
    .{ "radical", 0x221A },           .{ "proportional", 0x221D },      .{ "infinity", 0x221E },
    .{ "angle", 0x2220 },             .{ "logicaland", 0x2227 },        .{ "logicalor", 0x2228 },
    .{ "intersection", 0x2229 },      .{ "union", 0x222A },             .{ "integral", 0x222B },
    .{ "contourintegral", 0x222E },   .{ "therefore", 0x2234 },         .{ "because", 0x2235 },
    .{ "similar", 0x223C },           .{ "tildeoperator", 0x223C },     .{ "congruent", 0x2245 },
    .{ "approxequal", 0x2248 },       .{ "similarequal", 0x2243 },      .{ "notequal", 0x2260 },
    .{ "equivalence", 0x2261 },       .{ "equivasymptotic", 0x224D },   .{ "lessequal", 0x2264 },
    .{ "greaterequal", 0x2265 },      .{ "lessmuch", 0x226A },          .{ "greatermuch", 0x226B },
    .{ "precedes", 0x227A },          .{ "follows", 0x227B },           .{ "precedesequal", 0x2AAF },
    .{ "followsequal", 0x2AB0 },      .{ "propersubset", 0x2282 },      .{ "propersuperset", 0x2283 },
    .{ "notsubset", 0x2284 },         .{ "reflexsubset", 0x2286 },      .{ "reflexsuperset", 0x2287 },
    .{ "circleplus", 0x2295 },        .{ "circleminus", 0x2296 },       .{ "circlemultiply", 0x2297 },
    .{ "circledivide", 0x2298 },      .{ "circledot", 0x2299 },         .{ "perpendicular", 0x22A5 },
    .{ "dotmath", 0x22C5 },           .{ "universal", 0x2200 },         .{ "existential", 0x2203 },
    .{ "partialdiff", 0x2202 },       .{ "emptyset", 0x2205 },          .{ "gradient", 0x2207 },
    .{ "nabla", 0x2207 },             .{ "element", 0x2208 },           .{ "notelement", 0x2209 },
    .{ "suchthat", 0x220B },          .{ "owner", 0x220B },             .{ "product", 0x220F },
    .{ "coproduct", 0x2210 },         .{ "summation", 0x2211 },         .{ "aleph", 0x2135 },
    .{ "Ifraktur", 0x2111 },          .{ "Rfraktur", 0x211C },          .{ "Ifractur", 0x2111 },
    .{ "Rfractur", 0x211C },          .{ "weierstrass", 0x2118 },       .{ "angleleft", 0x2329 },
    .{ "angleright", 0x232A },        .{ "angbracketleft", 0x27E8 },    .{ "angbracketright", 0x27E9 },
    .{ "lozenge", 0x25CA },           .{ "spade", 0x2660 },             .{ "club", 0x2663 },
    .{ "heart", 0x2665 },             .{ "diamond", 0x2666 },           .{ "spadesuitblack", 0x2660 },
    .{ "clubsuitblack", 0x2663 },     .{ "heartsuitblack", 0x2665 },    .{ "diamondsuitblack", 0x2666 },
    .{ "diamondmath", 0x22C4 },       .{ "arrowleft", 0x2190 },         .{ "arrowup", 0x2191 },
    .{ "arrowright", 0x2192 },        .{ "arrowdown", 0x2193 },         .{ "arrowboth", 0x2194 },
    .{ "arrowupdn", 0x2195 },         .{ "arrowbothv", 0x2195 },        .{ "arrownorthwest", 0x2196 },
    .{ "arrownortheast", 0x2197 },    .{ "arrowsoutheast", 0x2198 },    .{ "arrowsouthwest", 0x2199 },
    .{ "arrowdblleft", 0x21D0 },      .{ "arrowdblup", 0x21D1 },        .{ "arrowdblright", 0x21D2 },
    .{ "arrowdbldown", 0x21D3 },      .{ "arrowdblboth", 0x21D4 },      .{ "arrowdblbothv", 0x21D5 },
    .{ "carriagereturn", 0x21B5 },    .{ "arrowhookleft", 0x21A9 },     .{ "arrowhookright", 0x21AA },
    .{ "mapsto", 0x21A6 },            .{ "arrowlefttophalf", 0x21BC },  .{ "arrowleftbothalf", 0x21BD },
    .{ "arrowrighttophalf", 0x21C0 }, .{ "arrowrightbothalf", 0x21C1 }, .{ "negationslash", 0x338 },
    .{ "prime", 0x2032 },             .{ "triangle", 0x25B3 },          .{ "triangleinv", 0x25BD },
    .{ "triangleright", 0x25B7 },     .{ "triangleleft", 0x25C1 },      .{ "star", 0x22C6 },
    .{ "openbullet", 0x25E6 },        .{ "latticetop", 0x22A4 },        .{ "turnstileleft", 0x22A2 },
    .{ "turnstileright", 0x22A3 },    .{ "floorleft", 0x230A },         .{ "floorright", 0x230B },
    .{ "ceilingleft", 0x2308 },       .{ "ceilingright", 0x2309 },      .{ "bardbl", 0x2016 },
    .{ "wreathproduct", 0x2240 },     .{ "unionmulti", 0x228E },        .{ "unionsq", 0x2294 },
    .{ "intersectionsq", 0x2293 },    .{ "subsetsqequal", 0x2291 },     .{ "supersetsqequal", 0x2292 },
    .{ "flat", 0x266D },              .{ "natural", 0x266E },           .{ "sharp", 0x266F },
    .{ "circlecopyrt", 0xA9 },        .{ "visiblespace", 0x2423 },      .{ "visualspace", 0x2423 },
    .{ "dotlessjmath", 0x237 },       .{ "logicalnot", 0xAC },          .{ "registersans", 0xAE },
    .{ "copyrightsans", 0xA9 },       .{ "trademarksans", 0x2122 },     .{ "registerserif", 0xAE },
    .{ "copyrightserif", 0xA9 },      .{ "trademarkserif", 0x2122 },    .{ "degreesign", 0xB0 },
    .{ "centigrade", 0x2103 },        .{ "estimated", 0x212E },         .{ "numero", 0x2116 },
    .{ "careof", 0x2105 },            .{ "onethird", 0x2153 },          .{ "twothirds", 0x2154 },
    .{ "oneeighth", 0x215B },         .{ "threeeighths", 0x215C },      .{ "fiveeighths", 0x215D },
    .{ "seveneighths", 0x215E },      .{ "foursuperior", 0x2074 },      .{ "zerosuperior", 0x2070 },
    .{ "nsuperior", 0x207F },         .{ "zeroinferior", 0x2080 },      .{ "oneinferior", 0x2081 },
    .{ "twoinferior", 0x2082 },       .{ "threeinferior", 0x2083 },     .{ "fourinferior", 0x2084 },
    .{ "house", 0x2302 },             .{ "filledbox", 0x25A0 },         .{ "H22073", 0x25A1 },
    .{ "H18543", 0x25AA },            .{ "H18551", 0x25AB },            .{ "filledrect", 0x25AC },
    .{ "triagup", 0x25B2 },           .{ "triagrt", 0x25BA },           .{ "triagdn", 0x25BC },
    .{ "triaglf", 0x25C4 },           .{ "circle", 0x25CB },            .{ "H18533", 0x25CF },
    .{ "invbullet", 0x25D8 },         .{ "invcircle", 0x25D9 },         .{ "smileface", 0x263A },
    .{ "invsmileface", 0x263B },      .{ "sun", 0x263C },               .{ "female", 0x2640 },
    .{ "male", 0x2642 },              .{ "musicalnote", 0x266A },       .{ "musicalnotedbl", 0x266B },
    .{ "checkmark", 0x2713 },         .{ "check", 0x2713 },             .{ "cross", 0x2717 },
    .{ "dieresistonos", 0x385 },      .{ "tonos", 0x384 },              .{ "anoteleia", 0x387 },
    .{ "middot", 0xB7 },              .{ "overscore", 0xAF },           .{ "macronmodifier", 0x2C9 },
    .{ "commaaccent", 0x326 },        .{ "gravecomb", 0x300 },          .{ "acutecomb", 0x301 },
    .{ "tildecomb", 0x303 },          .{ "hookabovecomb", 0x309 },      .{ "dotbelowcomb", 0x323 },
    .{ "cwm", 0x200C },               .{ "compwordmark", 0x200C },      .{ "zerowidthspace", 0x200B },
    .{ "enspace", 0x2002 },           .{ "emspace", 0x2003 },           .{ "thinspace", 0x2009 },
    .{ "hairspace", 0x200A },         .{ "uni00A0", 0xA0 },             .{ "perthousandzero", 0x2030 },
    .{ "quotedblbase.cm", 0x201E },   .{ "Germandbls", 0x1E9E },        .{ "SS", 0x1E9E },
    .{ "IJacute", 0x132 },
};

const glyph_map = std.StaticStringMap(u21).initComptime(misc ++ latin1 ++ latin_ext_a ++ greek_upper ++ greek_lower ++ digits);

fn hexValue(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    const v = std.fmt.parseInt(u32, s, 16) catch return null;
    if (v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return null;
    return @intCast(v);
}

/// Unicode for one glyph-name component (no ligature splitting, no suffixes).
fn singleGlyph(name: []const u8) ?u21 {
    if (name.len == 1) {
        const c = name[0];
        if (std.ascii.isAlphabetic(c)) return c;
    }
    if (glyph_map.get(name)) |cp| return cp;
    // uniXXXX (single code point form)
    if (name.len == 7 and std.mem.startsWith(u8, name, "uni")) return hexValue(name[3..]);
    // uXXXX .. uXXXXXX
    if (name.len >= 5 and name.len <= 7 and name[0] == 'u') return hexValue(name[1..]);
    return null;
}

/// Unicode for a glyph name, or null when unknown. Ligature names map to
/// their first character here; use `glyphToUtf8` for full expansions.
pub fn glyphToUnicode(name: []const u8) ?u21 {
    var buf: [32]u8 = undefined;
    const s = glyphToUtf8(&buf, name) orelse return null;
    return std.unicode.utf8Decode(s[0 .. std.unicode.utf8ByteSequenceLength(s[0]) catch return null]) catch null;
}

/// TeX extensible/size variants ("parenleftbig", "summationdisplay", ...).
const strip_suffixes = [_][]const u8{
    "display", "text", "Bigg", "bigg", "Big", "big", "bt", "tp", "mid", "ex", "small", "oldstyle",
};

/// UTF-8 for a glyph name, written to `buf`. Handles `a.suffix`,
/// `f_f_i`, `uniXXXXYYYY` sequences, plain AGL names and TeX math variants.
pub fn glyphToUtf8(buf: []u8, name_in: []const u8) ?[]const u8 {
    var name = name_in;
    if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
        if (dot == 0) return null; // .notdef etc.
        name = name[0..dot];
    }
    if (name.len == 0) return null;
    var w: usize = 0;
    // uniXXXXYYYY...: several code points.
    if (name.len > 7 and std.mem.startsWith(u8, name, "uni") and (name.len - 3) % 4 == 0) {
        var i: usize = 3;
        while (i < name.len) : (i += 4) {
            const cp = hexValue(name[i .. i + 4]) orelse return null;
            w += std.unicode.utf8Encode(cp, buf[w..]) catch return null;
            if (w + 4 > buf.len) break;
        }
        return buf[0..w];
    }
    if (std.mem.indexOfScalar(u8, name, '_') != null) {
        var it = std.mem.splitScalar(u8, name, '_');
        while (it.next()) |part| {
            const cp = singleGlyph(part) orelse return null;
            if (w + 4 > buf.len) break;
            w += std.unicode.utf8Encode(cp, buf[w..]) catch return null;
        }
        return if (w == 0) null else buf[0..w];
    }
    const cp = singleGlyph(name) orelse blk: {
        for (strip_suffixes) |suf| {
            if (name.len > suf.len and std.mem.endsWith(u8, name, suf)) {
                if (singleGlyph(name[0 .. name.len - suf.len])) |c| break :blk c;
            }
        }
        return null;
    };
    if (buf.len < 4) return null;
    w = std.unicode.utf8Encode(cp, buf) catch return null;
    return buf[0..w];
}

test "glyph names" {
    try std.testing.expectEqual(@as(?u21, 0xC1), glyphToUnicode("Aacute"));
    try std.testing.expectEqual(@as(?u21, 0x17E), glyphToUnicode("zcaron"));
    try std.testing.expectEqual(@as(?u21, 0x3A9), glyphToUnicode("Omega"));
    try std.testing.expectEqual(@as(?u21, 0x3C9), glyphToUnicode("omega"));
    try std.testing.expectEqual(@as(?u21, 0xFB03), glyphToUnicode("ffi"));
    try std.testing.expectEqual(@as(?u21, 0x20AC), glyphToUnicode("uni20AC"));
    try std.testing.expectEqual(@as(?u21, 0x1F600), glyphToUnicode("u1F600"));
    try std.testing.expectEqual(@as(?u21, 'a'), glyphToUnicode("a.sc"));
    try std.testing.expectEqual(@as(?u21, '7'), glyphToUnicode("seven"));
    try std.testing.expectEqual(@as(?u21, 0x28), glyphToUnicode("parenleftbig"));
    try std.testing.expectEqual(@as(?u21, 0x2211), glyphToUnicode("summationdisplay"));
    try std.testing.expectEqual(@as(?u21, null), glyphToUnicode(".notdef"));
    try std.testing.expectEqual(@as(?u21, null), glyphToUnicode("g123"));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ffi", glyphToUtf8(&buf, "f_f_i").?);
    try std.testing.expectEqualStrings("\u{20AC}A", glyphToUtf8(&buf, "uni20AC0041").?);
}

test "tex encodings" {
    try std.testing.expectEqual(@as(u21, 0xFB03), tex_t1[0x1E]);
    try std.testing.expectEqual(@as(u21, 0xDF), tex_t1[0xFF]);
    try std.testing.expectEqual(@as(u21, 0xE9), tex_t1[0xE9]);
    try std.testing.expectEqual(@as(u21, 0xFB01), tex_ot1[0x0C]);
    try std.testing.expectEqual(@as(u21, 0x201C), tex_ot1[0x5C]);
}

test "encoding tables" {
    try std.testing.expectEqual(@as(u21, 0x2019), standard['\'']);
    try std.testing.expectEqual(@as(u21, 0xFB01), standard[174]);
    try std.testing.expectEqual(@as(u21, 0x20AC), win_ansi[0x80]);
    try std.testing.expectEqual(@as(u21, 0xE9), win_ansi[0xE9]);
    try std.testing.expectEqual(@as(u21, 0xE9), mac_roman[0x8E]);
    try std.testing.expectEqual(@as(u21, 0x3B1), symbol['a']);
    try std.testing.expectEqual(@as(?u8, 0x96), winAnsiCode(0x2013));
    // Sequence tables line up with Unicode.
    try std.testing.expectEqual(@as(?u21, 0xFF), glyphToUnicode("ydieresis"));
    try std.testing.expectEqual(@as(?u21, 0x17F), glyphToUnicode("longs"));
    try std.testing.expectEqual(@as(?u21, 0x3A3), glyphToUnicode("Sigma"));
    try std.testing.expectEqual(@as(?u21, 0x3C3), glyphToUnicode("sigma"));
}
