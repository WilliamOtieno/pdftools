//! Code -> glyph name tables for the predefined simple-font encodings
//! (ISO 32000-1 Annex D) and the built-in encodings of the Symbol and
//! ZapfDingbats fonts.
//!
//! Every table maps a byte code to a glyph name, or null when the code is
//! undefined in that encoding. The tables follow Annex D exactly: the
//! nonbreaking space (WinAnsi 0xA0, MacRoman 0xCA) and soft hyphen (WinAnsi
//! 0xAD) duplicates are included, but the bullets Acrobat shows for unused
//! WinAnsi codes (Annex D note 5) and the Mac OS Roman math symbols that are
//! not part of the Adobe standard Latin character set are left undefined.
//!
//!   fromName("WinAnsiEncoding") -> &win_ansi
//!   standard[0x41] -> "A"

const std = @import("std");

pub const Table = [256]?[]const u8;

/// A run of consecutive codes starting at `start`, names separated by
/// spaces; "-" marks an undefined code.
const Run = struct { start: u8, names: []const u8 };

fn build(comptime runs: []const Run) Table {
    @setEvalBranchQuota(100_000);
    var t: Table = @splat(null);
    for (runs) |r| {
        var code: usize = r.start;
        var it = std.mem.tokenizeScalar(u8, r.names, ' ');
        while (it.next()) |n| : (code += 1) {
            if (code > 255) @compileError("encoding run past code 255");
            if (!std.mem.eql(u8, n, "-")) t[code] = n;
        }
    }
    return t;
}

/// Codes 0x20-0x7E shared by StandardEncoding, apart from 0x27 and 0x60.
const ascii_20 = "space exclam quotedbl numbersign dollar percent ampersand";
const ascii_28 = "parenleft parenright asterisk plus comma hyphen period slash " ++
    "zero one two three four five six seven eight nine colon semicolon less equal greater question " ++
    "at A B C D E F G H I J K L M N O P Q R S T U V W X Y Z bracketleft backslash bracketright asciicircum underscore";
const ascii_61 = "a b c d e f g h i j k l m n o p q r s t u v w x y z braceleft bar braceright asciitilde";

/// ASCII range as used by WinAnsiEncoding and MacRomanEncoding.
const ascii_runs = [_]Run{
    .{ .start = 0x20, .names = ascii_20 ++ " quotesingle " ++ ascii_28 ++ " grave " ++ ascii_61 },
};

/// StandardEncoding (Adobe standard Latin; the Type 1 default).
pub const standard: Table = build(&.{
    .{ .start = 0x20, .names = ascii_20 ++ " quoteright " ++ ascii_28 ++ " quoteleft " ++ ascii_61 },
    .{ .start = 0xA1, .names = "exclamdown cent sterling fraction yen florin section currency quotesingle " ++
        "quotedblleft guillemotleft guilsinglleft guilsinglright fi fl - endash dagger daggerdbl periodcentered - " ++
        "paragraph bullet quotesinglbase quotedblbase quotedblright guillemotright ellipsis perthousand - questiondown" },
    .{ .start = 0xC1, .names = "grave acute circumflex tilde macron breve dotaccent dieresis - ring cedilla - " ++
        "hungarumlaut ogonek caron emdash" },
    .{ .start = 0xE1, .names = "AE - ordfeminine - - - - Lslash Oslash OE ordmasculine" },
    .{ .start = 0xF1, .names = "ae - - - dotlessi - - lslash oslash oe germandbls" },
});

/// Latin-1 range 0xA0-0xFF of WinAnsiEncoding.
const latin1_a0 = "space exclamdown cent sterling currency yen brokenbar section dieresis copyright " ++
    "ordfeminine guillemotleft logicalnot hyphen registered macron degree plusminus twosuperior threesuperior " ++
    "acute mu paragraph periodcentered cedilla onesuperior ordmasculine guillemotright onequarter onehalf " ++
    "threequarters questiondown " ++
    "Agrave Aacute Acircumflex Atilde Adieresis Aring AE Ccedilla Egrave Eacute Ecircumflex Edieresis " ++
    "Igrave Iacute Icircumflex Idieresis Eth Ntilde Ograve Oacute Ocircumflex Otilde Odieresis multiply " ++
    "Oslash Ugrave Uacute Ucircumflex Udieresis Yacute Thorn germandbls " ++
    "agrave aacute acircumflex atilde adieresis aring ae ccedilla egrave eacute ecircumflex edieresis " ++
    "igrave iacute icircumflex idieresis eth ntilde ograve oacute ocircumflex otilde odieresis divide " ++
    "oslash ugrave uacute ucircumflex udieresis yacute thorn ydieresis";

/// WinAnsiEncoding (Windows code page 1252 as defined in Annex D).
pub const win_ansi: Table = build(&(ascii_runs ++ [_]Run{
    .{ .start = 0x80, .names = "Euro - quotesinglbase florin quotedblbase ellipsis dagger daggerdbl " ++
        "circumflex perthousand Scaron guilsinglleft OE - Zcaron - " ++
        "- quoteleft quoteright quotedblleft quotedblright bullet endash emdash " ++
        "tilde trademark scaron guilsinglright oe - zcaron Ydieresis" },
    .{ .start = 0xA0, .names = latin1_a0 },
}));

/// MacRomanEncoding (Mac OS Roman restricted to the Adobe standard Latin
/// character set; 0xDB is currency, not Euro).
pub const mac_roman: Table = build(&(ascii_runs ++ [_]Run{
    .{ .start = 0x80, .names = "Adieresis Aring Ccedilla Eacute Ntilde Odieresis Udieresis aacute " ++
        "agrave acircumflex adieresis atilde aring ccedilla eacute egrave " ++
        "ecircumflex edieresis iacute igrave icircumflex idieresis ntilde oacute " ++
        "ograve ocircumflex odieresis otilde uacute ugrave ucircumflex udieresis " ++
        "dagger degree cent sterling section bullet paragraph germandbls " ++
        "registered copyright trademark acute dieresis - AE Oslash " ++
        "- plusminus - - yen mu - - - - - ordfeminine ordmasculine - ae oslash " ++
        "questiondown exclamdown logicalnot - florin - - guillemotleft " ++
        "guillemotright ellipsis space Agrave Atilde Otilde OE oe " ++
        "endash emdash quotedblleft quotedblright quoteleft quoteright divide - " ++
        "ydieresis Ydieresis fraction currency guilsinglleft guilsinglright fi fl " ++
        "daggerdbl periodcentered quotesinglbase quotedblbase perthousand Acircumflex Ecircumflex Aacute " ++
        "Edieresis Egrave Iacute Icircumflex Idieresis Igrave Oacute Ocircumflex " ++
        "- Ograve Uacute Ucircumflex Ugrave dotlessi circumflex tilde " ++
        "macron breve dotaccent ring cedilla hungarumlaut ogonek caron" },
}));

/// MacExpertEncoding (Annex D.4, expert character set).
pub const mac_expert: Table = build(&.{
    .{ .start = 0x20, .names = "space exclamsmall Hungarumlautsmall centoldstyle dollaroldstyle dollarsuperior " ++
        "ampersandsmall Acutesmall parenleftsuperior parenrightsuperior twodotenleader onedotenleader " ++
        "comma hyphen period fraction zerooldstyle oneoldstyle twooldstyle threeoldstyle fouroldstyle " ++
        "fiveoldstyle sixoldstyle sevenoldstyle eightoldstyle nineoldstyle colon semicolon - " ++
        "threequartersemdash - questionsmall" },
    .{ .start = 0x44, .names = "Ethsmall - - onequarter onehalf threequarters oneeighth threeeighths " ++
        "fiveeighths seveneighths onethird twothirds" },
    .{ .start = 0x56, .names = "ff fi fl ffi ffl parenleftinferior - parenrightinferior Circumflexsmall " ++
        "hypheninferior Gravesmall Asmall Bsmall Csmall Dsmall Esmall Fsmall Gsmall Hsmall Ismall Jsmall " ++
        "Ksmall Lsmall Msmall Nsmall Osmall Psmall Qsmall Rsmall Ssmall Tsmall Usmall Vsmall Wsmall Xsmall " ++
        "Ysmall Zsmall colonmonetary onefitted rupiah Tildesmall" },
    .{ .start = 0x81, .names = "asuperior centsuperior - - - - Aacutesmall Agravesmall Acircumflexsmall " ++
        "Adieresissmall Atildesmall Aringsmall Ccedillasmall Eacutesmall Egravesmall Ecircumflexsmall " ++
        "Edieresissmall Iacutesmall Igravesmall Icircumflexsmall Idieresissmall Ntildesmall Oacutesmall " ++
        "Ogravesmall Ocircumflexsmall Odieresissmall Otildesmall Uacutesmall Ugravesmall Ucircumflexsmall " ++
        "Udieresissmall - eightsuperior fourinferior threeinferior sixinferior eightinferior seveninferior " ++
        "Scaronsmall - centinferior twoinferior - Dieresissmall - Caronsmall osuperior fiveinferior - " ++
        "commainferior periodinferior Yacutesmall - dollarinferior - - Thornsmall - nineinferior " ++
        "zeroinferior Zcaronsmall AEsmall Oslashsmall questiondownsmall oneinferior Lslashsmall" },
    .{ .start = 0xC9, .names = "Cedillasmall - - - - - OEsmall figuredash hyphensuperior - - - - " ++
        "exclamdownsmall - Ydieresissmall - onesuperior twosuperior threesuperior foursuperior fivesuperior " ++
        "sixsuperior sevensuperior ninesuperior zerosuperior - esuperior rsuperior tsuperior - - isuperior " ++
        "ssuperior dsuperior - - - - - lsuperior Ogoneksmall Brevesmall Macronsmall bsuperior nsuperior " ++
        "msuperior commasuperior periodsuperior Dotaccentsmall Ringsmall" },
});

/// Built-in encoding of the standard Symbol font.
pub const symbol: Table = build(&.{
    .{ .start = 0x20, .names = "space exclam universal numbersign existential percent ampersand suchthat " ++
        "parenleft parenright asteriskmath plus comma minus period slash " ++
        "zero one two three four five six seven eight nine colon semicolon less equal greater question " ++
        "congruent Alpha Beta Chi Delta Epsilon Phi Gamma Eta Iota theta1 Kappa Lambda Mu Nu Omicron " ++
        "Pi Theta Rho Sigma Tau Upsilon sigma1 Omega Xi Psi Zeta bracketleft therefore bracketright " ++
        "perpendicular underscore radicalex alpha beta chi delta epsilon phi gamma eta iota phi1 kappa " ++
        "lambda mu nu omicron pi theta rho sigma tau upsilon omega1 omega xi psi zeta braceleft bar " ++
        "braceright similar" },
    .{ .start = 0xA0, .names = "Euro Upsilon1 minute lessequal fraction infinity florin club diamond heart " ++
        "spade arrowboth arrowleft arrowup arrowright arrowdown degree plusminus second greaterequal " ++
        "multiply proportional partialdiff bullet divide notequal equivalence approxequal ellipsis " ++
        "arrowvertex arrowhorizex carriagereturn aleph Ifraktur Rfraktur weierstrass circlemultiply " ++
        "circleplus emptyset intersection union propersuperset reflexsuperset notsubset propersubset " ++
        "reflexsubset element notelement angle gradient registerserif copyrightserif trademarkserif " ++
        "product radical dotmath logicalnot logicaland logicalor arrowdblboth arrowdblleft arrowdblup " ++
        "arrowdblright arrowdbldown lozenge angleleft registersans copyrightsans trademarksans summation " ++
        "parenlefttp parenleftex parenleftbt bracketlefttp bracketleftex bracketleftbt bracelefttp " ++
        "braceleftmid braceleftbt braceex - angleright integral integraltp integralex integralbt " ++
        "parenrighttp parenrightex parenrightbt bracketrighttp bracketrightex bracketrightbt " ++
        "bracerighttp bracerightmid bracerightbt" },
});

/// Built-in encoding of the standard ZapfDingbats font.
pub const zapf_dingbats: Table = build(&.{
    .{ .start = 0x20, .names = "space a1 a2 a202 a3 a4 a5 a119 a118 a117 a11 a12 a13 a14 a15 a16 " ++
        "a105 a17 a18 a19 a20 a21 a22 a23 a24 a25 a26 a27 a28 a6 a7 a8 " ++
        "a9 a10 a29 a30 a31 a32 a33 a34 a35 a36 a37 a38 a39 a40 a41 a42 " ++
        "a43 a44 a45 a46 a47 a48 a49 a50 a51 a52 a53 a54 a55 a56 a57 a58 " ++
        "a59 a60 a61 a62 a63 a64 a65 a66 a67 a68 a69 a70 a71 a72 a73 a74 " ++
        "a203 a75 a204 a76 a77 a78 a79 a81 a82 a83 a84 a97 a98 a99 a100" },
    .{ .start = 0x80, .names = "a89 a90 a93 a94 a91 a92 a205 a85 a206 a86 a87 a88 a95 a96" },
    .{ .start = 0xA1, .names = "a101 a102 a103 a104 a106 a107 a108 a112 a111 a110 a109 a120 a121 a122 a123 " ++
        "a124 a125 a126 a127 a128 a129 a130 a131 a132 a133 a134 a135 a136 a137 a138 a139 " ++
        "a140 a141 a142 a143 a144 a145 a146 a147 a148 a149 a150 a151 a152 a153 a154 a155 " ++
        "a156 a157 a158 a159 a160 a161 a163 a164 a196 a165 a192 a166 a167 a168 a169 a170 " ++
        "a171 a172 a173 a162 a174 a175 a176 a177 a178 a179 a193 a180 a199 a181 a200 a182 " ++
        "- a201 a183 a184 a197 a185 a194 a198 a186 a195 a187 a188 a189 a190 a191" },
});

/// The predefined encoding with this PDF name (StandardEncoding,
/// WinAnsiEncoding, MacRomanEncoding or MacExpertEncoding).
pub fn fromName(name: []const u8) ?*const Table {
    const map = .{
        .{ "StandardEncoding", &standard },
        .{ "WinAnsiEncoding", &win_ansi },
        .{ "MacRomanEncoding", &mac_roman },
        .{ "MacExpertEncoding", &mac_expert },
    };
    inline for (map) |m| {
        if (std.mem.eql(u8, name, m[0])) return m[1];
    }
    return null;
}

/// Reverse lookup: the code of `name` in `table`, if any (lowest code wins).
pub fn codeOf(table: *const Table, name: []const u8) ?u8 {
    for (table, 0..) |n, c| {
        if (n) |s| if (std.mem.eql(u8, s, name)) return @intCast(c);
    }
    return null;
}

const testing = std.testing;

fn expectName(t: *const Table, code: u8, want: ?[]const u8) !void {
    if (want) |w| {
        try testing.expect(t[code] != null);
        try testing.expectEqualStrings(w, t[code].?);
    } else {
        try testing.expect(t[code] == null);
    }
}

fn countDefined(t: *const Table) usize {
    var n: usize = 0;
    for (t) |e| n += @intFromBool(e != null);
    return n;
}

test "standard encoding" {
    const t = &standard;
    try expectName(t, 0x20, "space");
    try expectName(t, 0x27, "quoteright");
    try expectName(t, 0x60, "quoteleft");
    try expectName(t, 0x41, "A");
    try expectName(t, 0x7E, "asciitilde");
    try expectName(t, 0x7F, null);
    try expectName(t, 0xA4, "fraction");
    try expectName(t, 0xA9, "quotesingle");
    try expectName(t, 0xB0, null);
    try expectName(t, 0xC1, "grave");
    try expectName(t, 0xCF, "caron");
    try expectName(t, 0xD0, "emdash");
    try expectName(t, 0xE1, "AE");
    try expectName(t, 0xEB, "ordmasculine");
    try expectName(t, 0xF5, "dotlessi");
    try expectName(t, 0xFB, "germandbls");
    try expectName(t, 0xFC, null);
    try testing.expectEqual(@as(usize, 149), countDefined(t));
}

test "win ansi and mac roman" {
    try expectName(&win_ansi, 0x27, "quotesingle");
    try expectName(&win_ansi, 0x60, "grave");
    try expectName(&win_ansi, 0x7F, null);
    try expectName(&win_ansi, 0x80, "Euro");
    try expectName(&win_ansi, 0x81, null);
    try expectName(&win_ansi, 0x8E, "Zcaron");
    try expectName(&win_ansi, 0x95, "bullet");
    try expectName(&win_ansi, 0x9D, null);
    try expectName(&win_ansi, 0x9F, "Ydieresis");
    try expectName(&win_ansi, 0xA0, "space");
    try expectName(&win_ansi, 0xAD, "hyphen");
    try expectName(&win_ansi, 0xD7, "multiply");
    try expectName(&win_ansi, 0xFF, "ydieresis");
    try testing.expectEqual(@as(usize, 95 + 27 + 96), countDefined(&win_ansi));

    try expectName(&mac_roman, 0x27, "quotesingle");
    try expectName(&mac_roman, 0x80, "Adieresis");
    try expectName(&mac_roman, 0xAD, null);
    try expectName(&mac_roman, 0xCA, "space");
    try expectName(&mac_roman, 0xDB, "currency");
    try expectName(&mac_roman, 0xF0, null);
    try expectName(&mac_roman, 0xF5, "dotlessi");
    try expectName(&mac_roman, 0xFF, "caron");
}

test "expert, symbol and dingbats" {
    try expectName(&mac_expert, 0x21, "exclamsmall");
    try expectName(&mac_expert, 0x61, "Asmall");
    try expectName(&mac_expert, 0x7E, "Tildesmall");
    try expectName(&mac_expert, 0xBE, "AEsmall");
    try expectName(&mac_expert, 0xFB, "Ringsmall");
    try expectName(&mac_expert, 0xFC, null);

    try expectName(&symbol, 0x61, "alpha");
    try expectName(&symbol, 0x6A, "phi1");
    try expectName(&symbol, 0xA0, "Euro");
    try expectName(&symbol, 0xF0, null);
    try expectName(&symbol, 0xFE, "bracerightbt");

    try expectName(&zapf_dingbats, 0x21, "a1");
    try expectName(&zapf_dingbats, 0x7E, "a100");
    try expectName(&zapf_dingbats, 0x8D, "a96");
    try expectName(&zapf_dingbats, 0x8E, null);
    try expectName(&zapf_dingbats, 0xF0, null);
    try expectName(&zapf_dingbats, 0xFE, "a191");
}

test "fromName and codeOf" {
    try testing.expect(fromName("WinAnsiEncoding") == &win_ansi);
    try testing.expect(fromName("MacExpertEncoding") == &mac_expert);
    try testing.expect(fromName("Symbol") == null);
    try testing.expectEqual(@as(?u8, 0xC5), codeOf(&standard, "macron"));
    try testing.expectEqual(@as(?u8, 0x20), codeOf(&win_ansi, "space"));
    try testing.expect(codeOf(&standard, "Euro") == null);
}
