//! Barcode symbols for the XFA barcode types (XFA 3.3, the `type` of a
//! `<barcode>` field): the bars of a linear symbol, the modules of a
//! matrix symbol or the bars of a postal one, made from the field's
//! value. xfapages.zig draws them.
//!
//! Linear: Code 128 (A, B, C and the shortest mix of sets), GS1-128
//! (ucc128, SSCC), Code 39 (with full ASCII and LOGMARS), Codabar, 2 of 5
//! (interleaved, industrial, standard, matrix), Code 93 (full ASCII),
//! Code 11, MSI, Plessey, Telepen, EAN-8, EAN-13, UPC-A and UPC-E (with
//! two- and five-digit add-ons and price check digits). Matrix: QR Code
//! (model 2, versions 1-40, numeric, alphanumeric and byte segments),
//! Data Matrix (ECC 200, every size, ASCII, C40, Text and Base 256) and
//! PDF417 (text, byte and numeric compaction, truncated, macro), Aztec Code
//! (compact and full, the shortest mix of modes) and MaxiCode (modes 2 to
//! 5, hexagonal modules round a bullseye). Stacked: Code 49 and GS1
//! DataBar stacked and stacked omnidirectional. GS1 DataBar also
//! omnidirectional, truncated, limited and expanded. Postal: POSTNET, USPS
//! Intelligent Mail, Royal Mail 4-State, Australia Post (standard, reply
//! paid, customer 2 and 3), and the Facing Identification Marks. rfid
//! (kindFromXfa gives null) prints no symbol.
//!
//! The PDF417 patterns come from pdf417gen; Code 49, MaxiCode and DataBar
//! Expanded follow libzint. Their licences are in barcode/LICENSE.
//!
//! Each type computes its check characters as its specification says
//! (`checksum` picks the optional ones), and the human-readable text goes
//! where the symbology prints it (EAN and UPC digits in their groups).
//! Values are untrusted: their length is bounded, characters a symbology
//! cannot encode are an error (InvalidData), as is data too long for any
//! symbol of the type (TooLong). Memory comes from the caller's allocator
//! (an arena: nothing is freed on errors).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidData, TooLong, OutOfMemory };

/// Bytes of data accepted at most (the largest QR Code holds 7089 digits).
pub const max_input = 8192;

/// The XFA barcode types encoded, named as the `type` attribute names them.
pub const Kind = enum {
    code128,
    code128A,
    code128B,
    code128C,
    code128SSCC,
    ucc128,
    ucc128random,
    ucc128sscc,
    code3Of9,
    code3Of9extended,
    logmars,
    codabar,
    code2Of5Interleaved,
    code2Of5Industrial,
    code2Of5Standard,
    code2Of5Matrix,
    code93,
    code11,
    msi,
    plessey,
    telepen,
    ean8,
    ean8add2,
    ean8add5,
    ean13,
    ean13add2,
    ean13add5,
    ean13pwcd,
    upcA,
    upcAadd2,
    upcAadd5,
    upcApwcd,
    upcE,
    upcEadd2,
    upcEadd5,
    upcean2,
    upcean5,
    QRCode,
    dataMatrix,
    pdf417,
    pdf417macro,
    postUSStandard,
    postUS5Zip,
    postUSDPBC,
    postUKRM4SCC,
    postAUSStandard,
    postAUSCust2,
    postAUSCust3,
    postAUSReplyPaid,
    fim,
    aztec,
    rss14,
    rss14Truncated,
    rss14Stacked,
    rss14StackedOmni,
    rss14Limited,
    rss14Expanded,
    postUSIMB,
    code49,
    maxicode,
    upsMaxicode,
};

/// The kind of an XFA `type` attribute (case-insensitive); null for
/// types not encoded.
pub fn kindFromXfa(name: []const u8) ?Kind {
    const n = std.mem.trim(u8, name, " \t\r\n");
    for (std.meta.fieldNames(Kind), std.meta.tags(Kind)) |f, k| {
        if (std.ascii.eqlIgnoreCase(n, f)) return k;
    }
    return null;
}

/// XFA `checksum`: auto, none, 1mod10, 2mod10, 1mod10_1mod11. Check
/// characters a symbology requires (Code 128, Code 93, EAN, UPC, postal,
/// 2D) are always there. Optional ones, with auto: Code 39, LOGMARS,
/// Codabar and 2 of 5 none (any other value adds the symbology's one
/// check character); MSI one mod 10 (none, two mod 10, or mod 10 and
/// mod 11 as asked); Code 11 C, and K too past ten characters; Plessey
/// its CRC (none leaves it out).
pub const Checksum = enum { auto, none, mod10_1, mod10_2, mod10_1_mod11_1 };

pub fn checksumFromXfa(s: []const u8) Checksum {
    const v = std.mem.trim(u8, s, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(v, "none")) return .none;
    if (std.ascii.eqlIgnoreCase(v, "1mod10")) return .mod10_1;
    if (std.ascii.eqlIgnoreCase(v, "2mod10")) return .mod10_2;
    if (std.ascii.eqlIgnoreCase(v, "1mod10_1mod11")) return .mod10_1_mod11_1;
    return .auto;
}

pub const Options = struct {
    checksum: Checksum = .auto,
    /// errorCorrectionLevel: QR Code 0-3 (L, M, Q, H; null L, XFA's 0),
    /// PDF417 0-8 (null: ISO/IEC 15438's recommended level for the data,
    /// 2 to 5), Aztec Code the percentage of check words (5-95; null 23,
    /// ISO/IEC 24778's recommendation). Out of range values are clamped.
    ec_level: ?u32 = null,
    /// dataRowCount: PDF417 rows (3-90), Data Matrix rows of modules (the
    /// smallest symbol at least this tall; rectangles allowed when given).
    data_rows: ?u32 = null,
    /// dataColumnCount: PDF417 data columns (1-30), Data Matrix columns of
    /// modules. PDF417 keeps to them when the data fits, else chooses.
    data_columns: ?u32 = null,
    /// rowColumnRatio: PDF417's rows to data columns when neither is
    /// given; null aims at a symbol three times as wide as high.
    row_column_ratio: ?f64 = null,
    /// Codabar startChar and endChar (A to D; null A, or the data's own
    /// when it starts and ends with one).
    start_char: ?u8 = null,
    end_char: ?u8 = null,
    /// PDF417 truncate: the compact form, without the right row indicators.
    truncate: bool = false,
    /// printCheckDigit: the text shows the optional check characters.
    print_check_digit: bool = false,
    /// wideNarrowRatio ("3:1" is 3) of the two-width symbologies (Code 39,
    /// Codabar, 2 of 5, Code 11, MSI, Plessey), clamped to 2-3.
    wide_ratio: f64 = 3.0,
    /// dataLength: not used by any encoder (symbol sizes follow the data).
    data_length: ?usize = null,
    /// upsMode of upsMaxicode (XFA's default usCarrier).
    ups_mode: UpsMode = .us_carrier,
};

pub const UpsMode = enum { us_carrier, international_carrier, standard_symbol, secure_symbol };

pub fn upsModeFromXfa(s: []const u8) UpsMode {
    const v = std.mem.trim(u8, s, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(v, "internationalCarrier")) return .international_carrier;
    if (std.ascii.eqlIgnoreCase(v, "standardSymbol")) return .standard_symbol;
    if (std.ascii.eqlIgnoreCase(v, "secureSymbol")) return .secure_symbol;
    return .us_carrier;
}

pub const Symbol = union(enum) {
    linear: Linear,
    matrix: Matrix,
    stacked: Stacked,
    postal: Postal,
    maxicode: *const maxicode.Modules,
};

pub const maxicode = @import("barcode/maxicode.zig");
const code49 = @import("barcode/code49.zig");

pub const Linear = struct {
    /// Element widths in narrow modules, alternating bar, space, bar, ...,
    /// starting and ending with a bar (wide elements are `wide_ratio`).
    widths: []const f64,
    /// Human-readable text and where it goes, in modules from the left of
    /// the first bar (EAN and UPC: the digit groups, the first digit left
    /// of the symbol at a negative position; others: one segment across
    /// the symbol).
    text: []const Segment,
    /// Per bar (not space): a guard bar, which runs down into the text
    /// (EAN and UPC); empty otherwise.
    guard: []const bool = &.{},
    /// The index of the first bar of an EAN/UPC add-on symbol, whose bars
    /// leave room for its text above them.
    addon: ?usize = null,
    /// Recommended quiet zone on each side, in modules.
    quiet: f64 = 10,

    /// The symbol's width in modules.
    pub fn modules(l: Linear) f64 {
        var w: f64 = 0;
        for (l.widths) |x| w += x;
        return w;
    }
};

pub const Segment = struct {
    text: []const u8,
    start: f64,
    end: f64,
    /// Printed above the bars (EAN/UPC add-ons) instead of below.
    above: bool = false,
};

pub const Matrix = struct {
    /// Size in modules.
    width: u32,
    height: u32,
    /// Row-major, true for a dark module.
    dark: []const bool,
    /// PDF417: each row of the grid is this many modules high.
    row_height: u32 = 1,
    /// Recommended quiet zone, in modules.
    quiet: u32,

    pub fn at(m: Matrix, x: usize, y: usize) bool {
        return m.dark[y * m.width + x];
    }
};

/// Rows of bars one above another (Code 49, DataBar stacked), with
/// separator rows between them.
pub const Stacked = struct {
    /// Modules across.
    width: u32,
    rows: []const Row,
    /// Recommended quiet zone, in modules.
    quiet: u32,

    pub const Row = struct {
        /// `width` modules, true for a dark one.
        dark: []const bool,
        /// Height in modules: the least, for a row of bars, which grows
        /// with the field; separators keep theirs.
        height: f32,
        bars: bool,
    };
};

pub const Postal = struct {
    /// One a module, with a module's gap between bars.
    bars: []const Bar,
    text: []const u8,
};

/// The part of the full height a bar covers: 0 is the top edge, 1 the
/// bottom edge.
pub const Bar = struct { top: f32, bottom: f32 };

/// The symbol of `data` (bytes as the field's charEncoding gives them).
pub fn encode(a: Allocator, kind: Kind, data: []const u8, opts: Options) Error!Symbol {
    if (data.len == 0) return error.InvalidData;
    if (data.len > max_input) return error.TooLong;
    return switch (kind) {
        .code128 => .{ .linear = try code128(a, data, .auto) },
        .code128A => .{ .linear = try code128(a, data, .a) },
        .code128B => .{ .linear = try code128(a, data, .b) },
        .code128C => .{ .linear = try code128(a, data, .c) },
        .ucc128, .ucc128random => .{ .linear = try code128(a, data, .gs1) },
        .code128SSCC, .ucc128sscc => .{ .linear = try code128(a, data, .sscc) },
        .code3Of9 => .{ .linear = try code39(a, data, opts, false) },
        .code3Of9extended => .{ .linear = try code39(a, data, opts, true) },
        .logmars => .{ .linear = try code39(a, data, opts, false) },
        .codabar => .{ .linear = try codabar(a, data, opts) },
        .code2Of5Interleaved => .{ .linear = try interleaved2of5(a, data, opts) },
        .code2Of5Industrial, .code2Of5Standard => .{ .linear = try industrial2of5(a, data, opts) },
        .code2Of5Matrix => .{ .linear = try matrix2of5(a, data, opts) },
        .code93 => .{ .linear = try code93(a, data, opts) },
        .code11 => .{ .linear = try code11(a, data, opts) },
        .msi => .{ .linear = try msi(a, data, opts) },
        .plessey => .{ .linear = try plessey(a, data, opts) },
        .telepen => .{ .linear = try telepen(a, data) },
        .ean8 => .{ .linear = try eanUpc(a, data, .ean8, 0, opts) },
        .ean8add2 => .{ .linear = try eanUpc(a, data, .ean8, 2, opts) },
        .ean8add5 => .{ .linear = try eanUpc(a, data, .ean8, 5, opts) },
        .ean13 => .{ .linear = try eanUpc(a, data, .ean13, 0, opts) },
        .ean13add2 => .{ .linear = try eanUpc(a, data, .ean13, 2, opts) },
        .ean13add5 => .{ .linear = try eanUpc(a, data, .ean13, 5, opts) },
        .ean13pwcd => .{ .linear = try eanUpc(a, data, .ean13_pwcd, 0, opts) },
        .upcA => .{ .linear = try eanUpc(a, data, .upca, 0, opts) },
        .upcAadd2 => .{ .linear = try eanUpc(a, data, .upca, 2, opts) },
        .upcAadd5 => .{ .linear = try eanUpc(a, data, .upca, 5, opts) },
        .upcApwcd => .{ .linear = try eanUpc(a, data, .upca_pwcd, 0, opts) },
        .upcE => .{ .linear = try eanUpc(a, data, .upce, 0, opts) },
        .upcEadd2 => .{ .linear = try eanUpc(a, data, .upce, 2, opts) },
        .upcEadd5 => .{ .linear = try eanUpc(a, data, .upce, 5, opts) },
        .upcean2 => .{ .linear = try eanUpc(a, data, .none, 2, opts) },
        .upcean5 => .{ .linear = try eanUpc(a, data, .none, 5, opts) },
        .QRCode => .{ .matrix = try qrCode(a, data, opts) },
        .dataMatrix => .{ .matrix = try dataMatrix(a, data, opts) },
        .pdf417 => .{ .matrix = try pdf417(a, data, opts, false) },
        .pdf417macro => .{ .matrix = try pdf417(a, data, opts, true) },
        .postUSStandard => .{ .postal = try postnet(a, data, &.{ 5, 9, 11 }) },
        .postUS5Zip => .{ .postal = try postnet(a, data, &.{5}) },
        .postUSDPBC => .{ .postal = try postnet(a, data, &.{11}) },
        .postUKRM4SCC => .{ .postal = try rm4scc(a, data) },
        .postAUSStandard => .{ .postal = try ausPost(a, data, "11", 1) },
        .postAUSCust2 => .{ .postal = try ausPost(a, data, "59", 16) },
        .postAUSCust3 => .{ .postal = try ausPost(a, data, "62", 31) },
        .postAUSReplyPaid => .{ .postal = try ausPost(a, data, "45", 1) },
        .fim => .{ .linear = try fim(a, data) },
        .aztec => .{ .matrix = try aztec(a, data, opts) },
        .rss14, .rss14Truncated, .rss14Stacked, .rss14StackedOmni => try dbar14(a, data, kind),
        .rss14Limited => .{ .linear = try dbarLimited(a, data) },
        .rss14Expanded => .{ .linear = try dbarExpanded(a, data) },
        .postUSIMB => .{ .postal = try intelligentMail(a, data) },
        .code49 => .{ .stacked = try code49Symbol(a, data) },
        .maxicode => .{ .maxicode = try maxicode.encode(a, data, .auto) },
        .upsMaxicode => .{ .maxicode = try maxicode.encode(a, data, switch (opts.ups_mode) {
            .us_carrier, .international_carrier => .carrier,
            .standard_symbol => .standard,
            .secure_symbol => .secure,
        }) },
    };
}

/// Code 49 rows 10 modules high (8 the least), with one-module bars
/// above, between and below them (ANSI/AIM BC6-2000 2.1).
fn code49Symbol(a: Allocator, data: []const u8) Error!Stacked {
    const r = try code49.encode(data);
    const sep = try a.alloc(bool, code49.row_modules);
    @memset(sep, true);
    const rows = try a.alloc(Stacked.Row, 2 * r.n + 1);
    rows[0] = .{ .dark = sep, .height = 1, .bars = false };
    for (0..r.n) |i| {
        rows[2 * i + 1] = .{ .dark = try a.dupe(bool, &r.dark[i]), .height = 10, .bars = true };
        rows[2 * i + 2] = .{ .dark = sep, .height = 1, .bars = false };
    }
    return .{ .width = code49.row_modules, .rows = rows, .quiet = 10 };
}

// Linear symbols

/// Bars and spaces, in order: an element appended after a bar is a space.
const Bars = struct {
    a: Allocator,
    widths: std.ArrayList(f64) = .empty,
    guard: std.ArrayList(bool) = .empty,
    /// Track guard flags (EAN/UPC).
    guards: bool = false,

    fn nextIsBar(b: *const Bars) bool {
        return b.widths.items.len % 2 == 0;
    }

    fn elem(b: *Bars, w: f64, guard: bool) Error!void {
        if (b.nextIsBar() and b.guards) try b.guard.append(b.a, guard);
        try b.widths.append(b.a, w);
    }

    /// Widths as digits ("2331112"), the first element of the kind due.
    fn runs(b: *Bars, digits: []const u8) Error!void {
        for (digits) |d| try b.elem(@floatFromInt(d - '0'), false);
    }

    /// 'n' narrow and 'w' wide elements.
    fn nw(b: *Bars, pattern: []const u8, ratio: f64) Error!void {
        for (pattern) |c| try b.elem(if (c == 'w') ratio else 1, false);
    }

    fn finish(b: *Bars, text: []const Segment, quiet: f64) Error!Linear {
        std.debug.assert(b.widths.items.len % 2 == 1);
        return .{
            .widths = try b.widths.toOwnedSlice(b.a),
            .text = text,
            .guard = if (b.guards) try b.guard.toOwnedSlice(b.a) else &.{},
            .quiet = quiet,
        };
    }

    fn total(b: *const Bars) f64 {
        var w: f64 = 0;
        for (b.widths.items) |x| w += x;
        return w;
    }
};

/// One text segment across the whole symbol.
fn wholeText(a: Allocator, b: *const Bars, text: []const u8) Error![]const Segment {
    const segs = try a.alloc(Segment, 1);
    segs[0] = .{ .text = text, .start = 0, .end = b.total() };
    return segs;
}

/// The text of data for printing: control characters left out.
fn printable(a: Allocator, data: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (data) |c| if (c >= 32 and c != 127) try out.append(a, c);
    return out.items;
}

fn clampRatio(r: f64, lo: f64, hi: f64) f64 {
    if (std.math.isNan(r)) return hi;
    return std.math.clamp(r, lo, hi);
}

fn allDigits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// The GS1 mod 10 check digit: weights 3 and 1 from the right.
fn gs1Check(digits: []const u8) u8 {
    var sum: u32 = 0;
    var i: usize = digits.len;
    var w3 = true;
    while (i > 0) {
        i -= 1;
        const d: u32 = digits[i] - '0';
        sum += if (w3) 3 * d else d;
        w3 = !w3;
    }
    return @intCast((10 - sum % 10) % 10);
}

// Code 128

const code128_patterns = "212222222122222221121223121322131222122213122312132212221213221312231212112232122132122231113222123122123221223211221132221231213212223112312131311222321122321221312212322112322211212123212321232121111323131123131321112313132113132311211313231113231311112133112331132131113123113321133121313121211331231131213113213311213131311123311321331121312113312311332111314111221411431111111224111422121124121421141122141221112214112412122114122411142112142211241211221114413111241112134111111242121142121241114212124112124211411212421112421211212141214121412121111143111341131141114113114311411113411311113141114131311141411131211412211214211232";
const code128_stop = "2331112";
const fnc1: u16 = 256;

const Code128Mode = enum { auto, a, b, c, gs1, sscc };

fn code128(a: Allocator, data: []const u8, mode: Code128Mode) Error!Linear {
    if (data.len > 256) return error.TooLong;
    var syms: std.ArrayList(u16) = .empty;
    var text: []const u8 = undefined;
    var pref: ?u2 = null;
    switch (mode) {
        .gs1 => {
            const g = try gs1Parse(a, data);
            syms = g.syms;
            text = g.text;
        },
        .sscc => {
            var d = std.mem.trim(u8, data, " ");
            if (std.mem.startsWith(u8, d, "(00)")) d = d[4..] else if (d.len == 20 and std.mem.startsWith(u8, d, "00")) d = d[2..];
            if (!allDigits(d) or (d.len != 17 and d.len != 18)) return error.InvalidData;
            const check = gs1Check(d[0..17]);
            if (d.len == 18 and d[17] - '0' != check) return error.InvalidData;
            try syms.append(a, fnc1);
            for ("00") |c| try syms.append(a, c);
            for (d[0..17]) |c| try syms.append(a, c);
            try syms.append(a, '0' + check);
            text = try std.fmt.allocPrint(a, "(00){s}{c}", .{ d[0..17], '0' + check });
        },
        else => {
            for (data) |c| try syms.append(a, c);
            text = try printable(a, data);
            pref = switch (mode) {
                .a => 0,
                .b => 1,
                .c => 2,
                else => null,
            };
        },
    }
    const values = try code128Values(a, syms.items, pref);
    var b: Bars = .{ .a = a };
    var sum: u32 = values[0];
    for (values, 0..) |v, i| {
        if (i > 0) sum += @as(u32, @intCast(i)) * v;
        try b.runs(code128_patterns[@as(usize, v) * 6 ..][0..6]);
    }
    try b.runs(code128_patterns[@as(usize, sum % 103) * 6 ..][0..6]);
    try b.runs(code128_stop);
    return b.finish(try wholeText(a, &b, text), 10);
}

const C128Step = struct { cw: u32, adv: usize };

/// Encoding the symbol at `i` in set `s` (0 A, 1 B, 2 C) without changing set.
fn c128Direct(syms: []const u16, i: usize, s: u2) ?C128Step {
    const c = syms[i];
    if (c == fnc1) return .{ .cw = 1, .adv = 1 };
    switch (s) {
        0 => {
            if (c < 96) return .{ .cw = 1, .adv = 1 };
            if (c >= 128 and c - 128 < 96) return .{ .cw = 2, .adv = 1 };
        },
        1 => {
            if (c >= 32 and c < 128) return .{ .cw = 1, .adv = 1 };
            if (c >= 160) return .{ .cw = 2, .adv = 1 };
        },
        else => {
            if (i + 1 < syms.len and c < 128 and std.ascii.isDigit(@intCast(c)) and syms[i + 1] < 128 and std.ascii.isDigit(@intCast(syms[i + 1]))) return .{ .cw = 1, .adv = 2 };
        },
    }
    return null;
}

/// Shift (A <-> B) for one character the current set lacks.
fn c128ShiftOk(syms: []const u16, i: usize, s: u2) bool {
    const c = syms[i];
    if (c == fnc1 or c >= 128) return false;
    return switch (s) {
        0 => c >= 96, // lower case and DEL, from B
        1 => c < 32, // control characters, from A
        else => false,
    };
}

fn c128Value(c: u16, s: u2) u8 {
    if (c == fnc1) return 102;
    const v: u16 = if (c >= 128) c - 128 else c;
    return @intCast(switch (s) {
        0 => if (v < 32) v + 64 else v - 32,
        else => v - 32,
    });
}

/// The codeword values (start code first) of the shortest encoding;
/// `pref` keeps to one set wherever the data allows.
fn code128Values(a: Allocator, syms: []const u16, pref: ?u2) Error![]const u8 {
    const n = syms.len;
    const big: u32 = 1 << 30;
    const best = try a.alloc([3]u32, n + 1);
    const how = try a.alloc([3]u8, n + 1); // 0 direct, 1 shift
    const latch = try a.alloc([3]u8, n + 1); // 3: stay, else the set to latch to
    best[n] = .{ 0, 0, 0 };
    const weight = struct {
        fn f(p: ?u2, s: u2) u32 {
            const want = p orelse return 1;
            return if (want == s) 1 else 1000;
        }
    }.f;
    var i = n;
    while (i > 0) {
        i -= 1;
        var d: [3]u32 = .{ big, big, big };
        for (0..3) |si| {
            const s: u2 = @intCast(si);
            if (c128Direct(syms, i, s)) |st| {
                const c = st.cw * weight(pref, s) + best[i + st.adv][si];
                if (c < d[si]) {
                    d[si] = c;
                    how[i][si] = 0;
                }
            }
            if (c128ShiftOk(syms, i, s)) {
                const c = 2 * weight(pref, s) + best[i + 1][si];
                if (c < d[si]) {
                    d[si] = c;
                    how[i][si] = 1;
                }
            }
        }
        for (0..3) |si| {
            best[i][si] = d[si];
            latch[i][si] = 3;
            for (0..3) |ti| {
                if (ti == si or d[ti] >= big) continue;
                const c = weight(pref, @intCast(ti)) + d[ti];
                if (c < best[i][si]) {
                    best[i][si] = c;
                    latch[i][si] = @intCast(ti);
                }
            }
        }
    }
    var start: u2 = 0;
    for (1..3) |si| {
        if (best[0][si] + weight(pref, @intCast(si)) < best[0][start] + weight(pref, start)) start = @intCast(si);
    }
    if (best[0][start] >= big) return error.InvalidData;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, 103 + @as(u8, start));
    var s = start;
    i = 0;
    while (i < n) {
        const t = latch[i][s];
        if (t != 3) {
            const to: u2 = @intCast(t);
            try out.append(a, switch (to) {
                0 => 101,
                1 => 100,
                else => 99,
            });
            s = to;
        }
        const c = syms[i];
        if (how[i][s] == 1) {
            try out.append(a, 98);
            try out.append(a, c128Value(c, if (s == 0) 1 else 0));
            i += 1;
            continue;
        }
        if (s == 2) {
            if (c == fnc1) {
                try out.append(a, 102);
                i += 1;
            } else {
                try out.append(a, @intCast((c - '0') * 10 + (syms[i + 1] - '0')));
                i += 2;
            }
            continue;
        }
        if (c != fnc1 and c >= 128) try out.append(a, if (s == 0) 101 else 100); // FNC4
        try out.append(a, c128Value(c, s));
        i += 1;
    }
    return out.items;
}

const Gs1 = struct { syms: std.ArrayList(u16), text: []const u8 };

/// GS1 element strings ("(01)09501101530003(17)140704(10)AB-123"): FNC1
/// first, and after each variable-length element but the last. Without
/// parentheses the data follows the FNC1 as it is.
fn gs1Parse(a: Allocator, data: []const u8) Error!Gs1 {
    var syms: std.ArrayList(u16) = .empty;
    try syms.append(a, fnc1);
    const d = std.mem.trim(u8, data, " ");
    if (d.len == 0) return error.InvalidData;
    if (d[0] != '(') {
        for (d) |c| {
            if (c < 32 or c > 126) return error.InvalidData;
            try syms.append(a, c);
        }
        return .{ .syms = syms, .text = d };
    }
    var i: usize = 0;
    while (i < d.len) {
        if (d[i] != '(') return error.InvalidData;
        const close = std.mem.indexOfScalarPos(u8, d, i, ')') orelse return error.InvalidData;
        const ai = d[i + 1 .. close];
        if (ai.len < 2 or ai.len > 4 or !allDigits(ai)) return error.InvalidData;
        const end = std.mem.indexOfScalarPos(u8, d, close, '(') orelse d.len;
        const value = d[close + 1 .. end];
        if (value.len == 0) return error.InvalidData;
        for (ai) |c| try syms.append(a, c);
        for (value) |c| {
            if (c < 33 or c > 126) return error.InvalidData;
            try syms.append(a, c);
        }
        if (end < d.len and !gs1Fixed(ai)) try syms.append(a, fnc1);
        i = end;
    }
    return .{ .syms = syms, .text = d };
}

/// Element strings of a predefined length, which need no FNC1 after them.
fn gs1Fixed(ai: []const u8) bool {
    const fixed = [_][]const u8{ "00", "01", "02", "03", "04", "11", "12", "13", "14", "15", "16", "17", "18", "19", "20", "31", "32", "33", "34", "35", "36", "41" };
    for (fixed) |f| if (std.mem.eql(u8, ai[0..2], f)) return true;
    return false;
}

// Code 39

const code39_chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-. $/+%";
const code39_patterns = [44][]const u8{
    "nnnwwnwnn", "wnnwnnnnw", "nnwwnnnnw", "wnwwnnnnn", "nnnwwnnnw", "wnnwwnnnn", "nnwwwnnnn", "nnnwnnwnw", "wnnwnnwnn", "nnwwnnwnn",
    "wnnnnwnnw", "nnwnnwnnw", "wnwnnwnnn", "nnnnwwnnw", "wnnnwwnnn", "nnwnwwnnn", "nnnnnwwnw", "wnnnnwwnn", "nnwnnwwnn", "nnnnwwwnn",
    "wnnnnnnww", "nnwnnnnww", "wnwnnnnwn", "nnnnwnnww", "wnnnwnnwn", "nnwnwnnwn", "nnnnnnwww", "wnnnnnwwn", "nnwnnnwwn", "nnnnwnwwn",
    "wwnnnnnnw", "nwwnnnnnw", "wwwnnnnnn", "nwnnwnnnw", "wwnnwnnnn", "nwwnwnnnn", "nwnnnnwnw", "wwnnnnwnn", "nwwnnnwnn", "nwnwnwnnn",
    "nwnwnnnwn", "nwnnnwnwn", "nnnwnwnwn", "nwnnwnwnn",
};

/// Full ASCII Code 39: each character as one or two Code 39 characters.
fn code39Ascii(c: u8) ?[]const u8 {
    const table = [128][]const u8{
        "%U", "$A", "$B", "$C", "$D", "$E", "$F", "$G", "$H", "$I", "$J", "$K", "$L", "$M", "$N", "$O",
        "$P", "$Q", "$R", "$S", "$T", "$U", "$V", "$W", "$X", "$Y", "$Z", "%A", "%B", "%C", "%D", "%E",
        " ",  "/A", "/B", "/C", "/D", "/E", "/F", "/G", "/H", "/I", "/J", "/K", "/L", "-",  ".",  "/O",
        "0",  "1",  "2",  "3",  "4",  "5",  "6",  "7",  "8",  "9",  "/Z", "%F", "%G", "%H", "%I", "%J",
        "%V", "A",  "B",  "C",  "D",  "E",  "F",  "G",  "H",  "I",  "J",  "K",  "L",  "M",  "N",  "O",
        "P",  "Q",  "R",  "S",  "T",  "U",  "V",  "W",  "X",  "Y",  "Z",  "%K", "%L", "%M", "%N", "%O",
        "%W", "+A", "+B", "+C", "+D", "+E", "+F", "+G", "+H", "+I", "+J", "+K", "+L", "+M", "+N", "+O",
        "+P", "+Q", "+R", "+S", "+T", "+U", "+V", "+W", "+X", "+Y", "+Z", "%P", "%Q", "%R", "%S", "%T",
    };
    return if (c < 128) table[c] else null;
}

fn code39(a: Allocator, data: []const u8, opts: Options, extended: bool) Error!Linear {
    if (data.len > 256) return error.TooLong;
    var chars: std.ArrayList(u8) = .empty;
    for (data) |c0| {
        if (extended) {
            try chars.appendSlice(a, code39Ascii(c0) orelse return error.InvalidData);
        } else {
            const c = std.ascii.toUpper(c0);
            if (c == '*' or std.mem.indexOfScalar(u8, code39_chars, c) == null) return error.InvalidData;
            try chars.append(a, c);
        }
    }
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, if (extended) try printable(a, data) else chars.items);
    if (opts.checksum != .auto and opts.checksum != .none) {
        var sum: usize = 0;
        for (chars.items) |c| sum += std.mem.indexOfScalar(u8, code39_chars, c).?;
        const check = code39_chars[sum % 43];
        try chars.append(a, check);
        if (opts.print_check_digit) try text.append(a, check);
    }
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    try b.nw(code39_patterns[43], ratio);
    for (chars.items) |c| {
        try b.elem(1, false);
        try b.nw(code39_patterns[std.mem.indexOfScalar(u8, code39_chars, c).?], ratio);
    }
    try b.elem(1, false);
    try b.nw(code39_patterns[43], ratio);
    return b.finish(try wholeText(a, &b, text.items), 10);
}

// Codabar

const codabar_chars = "0123456789-$:/.+ABCD";
const codabar_patterns = [20][]const u8{
    "nnnnnww", "nnnnwwn", "nnnwnnw", "wwnnnnn", "nnwnnwn", "wnnnnwn", "nwnnnnw", "nwnnwnn", "nwwnnnn", "wnnwnnn",
    "nnnwwnn", "nnwwnnn", "wnnnwnw", "wnwnnnw", "wnwnwnn", "nnwnwnw", "nnwwnwn", "nwnwnnw", "nnnwnww", "nnnwwwn",
};

fn codabarStop(c: u8) ?u8 {
    return switch (std.ascii.toUpper(c)) {
        'A', 'T' => 'A',
        'B', 'N' => 'B',
        'C', '*' => 'C',
        'D', 'E' => 'D',
        else => null,
    };
}

fn codabar(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    if (data.len > 256) return error.TooLong;
    var body = data;
    var start: u8 = if (opts.start_char) |c| codabarStop(c) orelse 'A' else 'A';
    var stop: u8 = if (opts.end_char) |c| codabarStop(c) orelse start else start;
    if (data.len >= 2) if (codabarStop(data[0])) |s| if (codabarStop(data[data.len - 1])) |e| {
        start = s;
        stop = e;
        body = data[1 .. data.len - 1];
    };
    if (body.len == 0) return error.InvalidData;
    var chars: std.ArrayList(u8) = .empty;
    try chars.append(a, start);
    for (body) |c| {
        if (std.mem.indexOfScalar(u8, codabar_chars[0..16], c) == null) return error.InvalidData;
        try chars.append(a, c);
    }
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, body);
    if (opts.checksum != .auto and opts.checksum != .none) {
        var sum: usize = std.mem.indexOfScalar(u8, codabar_chars, stop).?;
        for (chars.items) |c| sum += std.mem.indexOfScalar(u8, codabar_chars, c).?;
        const check = codabar_chars[(16 - sum % 16) % 16];
        try chars.append(a, check);
        if (opts.print_check_digit) try text.append(a, check);
    }
    try chars.append(a, stop);
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    for (chars.items, 0..) |c, i| {
        if (i > 0) try b.elem(1, false);
        try b.nw(codabar_patterns[std.mem.indexOfScalar(u8, codabar_chars, c).?], ratio);
    }
    return b.finish(try wholeText(a, &b, text.items), 10);
}

// 2 of 5

/// Bar widths of each digit: two of five wide.
const twoof5 = [10][]const u8{ "nnwwn", "wnnnw", "nwnnw", "wwnnn", "nnwnw", "wnwnn", "nwwnn", "nnnww", "wnnwn", "nwnwn" };

/// Digits of a 2 of 5 code, with a mod 10 check digit unless `checksum`
/// says none (auto: none). The second value is the text.
fn digitsWithCheck(a: Allocator, data: []const u8, opts: Options, max: usize) Error![2][]const u8 {
    const d = std.mem.trim(u8, data, " ");
    if (d.len == 0 or !allDigits(d)) return error.InvalidData;
    if (d.len > max) return error.TooLong;
    if (opts.checksum == .auto or opts.checksum == .none) return .{ d, d };
    const out = try a.alloc(u8, d.len + 1);
    @memcpy(out[0..d.len], d);
    out[d.len] = '0' + gs1Check(d);
    return .{ out, if (opts.print_check_digit) out else d };
}

fn interleaved2of5(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    const dt = try digitsWithCheck(a, data, opts, 128);
    var digits = dt[0];
    var text = dt[1];
    if (digits.len % 2 == 1) {
        digits = try std.mem.concat(a, u8, &.{ "0", digits });
        text = try std.mem.concat(a, u8, &.{ "0", text });
    }
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    try b.nw("nnnn", ratio);
    var i: usize = 0;
    while (i < digits.len) : (i += 2) {
        const p1 = twoof5[digits[i] - '0'];
        const p2 = twoof5[digits[i + 1] - '0'];
        for (p1, p2) |x, y| {
            try b.elem(if (x == 'w') ratio else 1, false);
            try b.elem(if (y == 'w') ratio else 1, false);
        }
    }
    try b.nw("wnn", ratio);
    return b.finish(try wholeText(a, &b, text), 10);
}

/// Industrial (standard) 2 of 5: the bars carry the digits, the spaces
/// are narrow.
fn industrial2of5(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    const dt = try digitsWithCheck(a, data, opts, 128);
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    try b.nw("wnwnnn", ratio);
    for (dt[0]) |c| for (twoof5[c - '0']) |x| {
        try b.elem(if (x == 'w') ratio else 1, false);
        try b.elem(1, false);
    };
    try b.nw("wnnnw", ratio);
    return b.finish(try wholeText(a, &b, dt[1]), 10);
}

/// Matrix 2 of 5: three bars and two spaces a digit.
fn matrix2of5(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    const dt = try digitsWithCheck(a, data, opts, 128);
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    try b.elem(ratio + 1, false);
    try b.nw("nnnnn", ratio);
    for (dt[0]) |c| {
        try b.nw(twoof5[c - '0'], ratio);
        try b.elem(1, false);
    }
    try b.elem(ratio + 1, false);
    try b.nw("nnnn", ratio);
    return b.finish(try wholeText(a, &b, dt[1]), 10);
}

// Code 93

const code93_chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-. $/+%";
/// Nine modules a character, bar first (bit 8): values 0-46, then the
/// start and stop character.
const code93_patterns = [48]u16{
    0x114, 0x148, 0x144, 0x142, 0x128, 0x124, 0x122, 0x150, 0x112, 0x10A,
    0x1A8, 0x1A4, 0x1A2, 0x194, 0x192, 0x18A, 0x168, 0x164, 0x162, 0x134,
    0x11A, 0x158, 0x14C, 0x146, 0x12C, 0x116, 0x1B4, 0x1B2, 0x1AC, 0x1A6,
    0x196, 0x19A, 0x16C, 0x166, 0x136, 0x13A, 0x12E, 0x1D4, 0x1D2, 0x1CA,
    0x16E, 0x176, 0x1AE, 0x126, 0x1DA, 0x1D6, 0x132, 0x15E,
};

/// Modules (bit `n - 1` first) as runs of bars and spaces.
fn moduleRuns(b: *Bars, bits: u32, n: u5) Error!void {
    var i: u5 = n;
    var run: f64 = 0;
    var dark = true;
    while (i > 0) {
        i -= 1;
        const bit = (bits >> i) & 1 == 1;
        if (bit == dark) {
            run += 1;
        } else {
            try b.elem(run, false);
            run = 1;
            dark = bit;
        }
    }
    try b.elem(run, false);
}

fn code93(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    if (data.len > 256) return error.TooLong;
    var vals: std.ArrayList(u8) = .empty;
    for (data) |c| {
        if (c != '*') if (std.mem.indexOfScalar(u8, code93_chars, c)) |v| {
            try vals.append(a, @intCast(v));
            continue;
        };
        // Full ASCII: the Code 39 pairs, with Code 93's own shift characters.
        const pair = code39Ascii(c) orelse return error.InvalidData;
        if (pair.len != 2) return error.InvalidData;
        try vals.append(a, switch (pair[0]) {
            '$' => 43,
            '%' => 44,
            '/' => 45,
            else => 46,
        });
        try vals.append(a, @intCast(std.mem.indexOfScalar(u8, code93_chars, pair[1]).?));
    }
    // Check characters C (weights 1-20) and K (1-15), from the right.
    for ([_]u32{ 20, 15 }) |maxw| {
        var sum: u32 = 0;
        var w: u32 = 1;
        var i = vals.items.len;
        while (i > 0) {
            i -= 1;
            sum += w * vals.items[i];
            w = if (w == maxw) 1 else w + 1;
        }
        try vals.append(a, @intCast(sum % 47));
    }
    var b: Bars = .{ .a = a };
    try moduleRuns(&b, code93_patterns[47], 9);
    for (vals.items) |v| try moduleRuns(&b, code93_patterns[v], 9);
    try moduleRuns(&b, code93_patterns[47], 9);
    try b.elem(1, false); // termination bar
    var text = try printable(a, data);
    if (opts.print_check_digit) {
        const n = vals.items.len;
        text = try std.fmt.allocPrint(a, "{s}{c}{c}", .{ text, code93Char(vals.items[n - 2]), code93Char(vals.items[n - 1]) });
    }
    return b.finish(try wholeText(a, &b, text), 10);
}

fn code93Char(v: u8) u8 {
    return if (v < 43) code93_chars[v] else '?';
}

// Code 11

const code11_chars = "0123456789-";
const code11_patterns = [12][]const u8{ "nnnnw", "wnnnw", "nwnnw", "wwnnn", "nnwnw", "wnwnn", "nwwnn", "nnnww", "wnnwn", "wnnnn", "nnwnn", "nnwwn" };

fn code11(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    if (data.len > 256) return error.TooLong;
    var vals: std.ArrayList(u8) = .empty;
    for (data) |c| try vals.append(a, @intCast(std.mem.indexOfScalar(u8, code11_chars, c) orelse return error.InvalidData));
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, data);
    if (opts.checksum != .none) {
        // C (weights 1-10), and K (1-9) as well for more than ten characters.
        const checks: usize = if (data.len > 10) 2 else 1;
        const weights = [_]u32{ 10, 9 };
        for (weights[0..checks]) |maxw| {
            var sum: u32 = 0;
            var w: u32 = 1;
            var i = vals.items.len;
            while (i > 0) {
                i -= 1;
                sum += w * vals.items[i];
                w = if (w == maxw) 1 else w + 1;
            }
            const v: u8 = @intCast(sum % 11);
            try vals.append(a, v);
            if (opts.print_check_digit) try text.append(a, code11_chars[v]);
        }
    }
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    try b.nw(code11_patterns[11], ratio);
    for (vals.items) |v| {
        try b.elem(1, false);
        try b.nw(code11_patterns[v], ratio);
    }
    try b.elem(1, false);
    try b.nw(code11_patterns[11], ratio);
    return b.finish(try wholeText(a, &b, text.items), 10);
}

// MSI and Plessey

/// The Luhn (mod 10) check digit.
fn luhn(digits: []const u8) u8 {
    var sum: u32 = 0;
    var i = digits.len;
    var double = true;
    while (i > 0) {
        i -= 1;
        var d: u32 = digits[i] - '0';
        if (double) {
            d *= 2;
            if (d > 9) d -= 9;
        }
        sum += d;
        double = !double;
    }
    return @intCast((10 - sum % 10) % 10);
}

/// The mod 11 check (IBM weights 2-7 from the right); 10 is written "10".
fn mod11(a: Allocator, digits: []const u8) Error![]const u8 {
    var sum: u32 = 0;
    var w: u32 = 2;
    var i = digits.len;
    while (i > 0) {
        i -= 1;
        sum += w * (digits[i] - '0');
        w = if (w == 7) 2 else w + 1;
    }
    const c = (11 - sum % 11) % 11;
    return std.fmt.allocPrint(a, "{d}", .{c});
}

fn msi(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    const d = std.mem.trim(u8, data, " ");
    if (d.len == 0 or !allDigits(d)) return error.InvalidData;
    if (d.len > 128) return error.TooLong;
    var digits: std.ArrayList(u8) = .empty;
    try digits.appendSlice(a, d);
    switch (opts.checksum) {
        .none => {},
        .auto, .mod10_1 => try digits.append(a, '0' + luhn(digits.items)),
        .mod10_2 => {
            try digits.append(a, '0' + luhn(digits.items));
            try digits.append(a, '0' + luhn(digits.items));
        },
        .mod10_1_mod11_1 => {
            try digits.append(a, '0' + luhn(digits.items));
            try digits.appendSlice(a, try mod11(a, digits.items));
        },
    }
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    try b.nw("wn", ratio);
    for (digits.items) |c| {
        const v = c - '0';
        var bit: u3 = 4;
        while (bit > 0) {
            bit -= 1;
            try b.nw(if ((v >> bit) & 1 == 1) "wn" else "nw", ratio);
        }
    }
    try b.nw("nwn", ratio);
    return b.finish(try wholeText(a, &b, if (opts.print_check_digit) digits.items else d), 10);
}

fn plessey(a: Allocator, data: []const u8, opts: Options) Error!Linear {
    const d = std.mem.trim(u8, data, " ");
    if (d.len == 0) return error.InvalidData;
    if (d.len > 128) return error.TooLong;
    var bits: std.ArrayList(u1) = .empty;
    for (d) |c| {
        const v: u8 = std.fmt.charToDigit(c, 16) catch return error.InvalidData;
        for (0..4) |k| try bits.append(a, @intCast((v >> @intCast(k)) & 1));
    }
    // CRC: x^8 + x^7 + x^6 + x^5 + x^3 + 1 over the data bits.
    const n = bits.items.len;
    const crc = try a.alloc(u1, n + 8);
    @memcpy(crc[0..n], bits.items);
    @memset(crc[n..], 0);
    const grid = [9]u1{ 1, 1, 1, 1, 0, 1, 0, 0, 1 };
    for (0..n) |i| if (crc[i] == 1) for (grid, 0..) |g, j| {
        crc[i + j] ^= g;
    };
    const ratio = clampRatio(opts.wide_ratio, 2, 3);
    var b: Bars = .{ .a = a };
    try b.nw("wnwnnwwn", ratio);
    for (bits.items) |bit| try b.nw(if (bit == 1) "wn" else "nw", ratio);
    if (opts.checksum != .none) for (crc[n..]) |bit| try b.nw(if (bit == 1) "wn" else "nw", ratio);
    try b.nw("wwnwnnwnw", ratio);
    return b.finish(try wholeText(a, &b, d), 10);
}

// Telepen

/// Full ASCII: each character with even parity, least significant bit
/// first; a 1 is a narrow bar and space, "00" a wide bar and narrow space,
/// "0 1...1 0" a narrow bar and wide space ... a narrow space, and "010" a
/// wide bar and wide space.
fn telepen(a: Allocator, data: []const u8) Error!Linear {
    if (data.len > 128) return error.TooLong;
    var bits: std.ArrayList(u1) = .empty;
    var sum: u32 = 0;
    const put = struct {
        fn f(al: Allocator, list: *std.ArrayList(u1), c: u8) Error!void {
            const ones = @popCount(c);
            const byte: u8 = if (ones % 2 == 1) c | 0x80 else c;
            for (0..8) |k| try list.append(al, @intCast((byte >> @intCast(k)) & 1));
        }
    }.f;
    try put(a, &bits, '_'); // start
    for (data) |c| {
        if (c > 127) return error.InvalidData;
        sum += c;
        try put(a, &bits, c);
    }
    try put(a, &bits, @intCast((127 - sum % 127) % 127));
    try put(a, &bits, 'z'); // stop
    var b: Bars = .{ .a = a };
    const s = bits.items;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 1) {
            try b.runs("11");
            i += 1;
        } else if (i + 1 < s.len and s[i + 1] == 0) {
            try b.runs("31");
            i += 2;
        } else {
            // "0 1...1 0": its first 0 with the 1 after it, and its last
            // 0 with the 1 before it, are a narrow bar and a wide space.
            var j = i + 1;
            while (j < s.len and s[j] == 1) j += 1;
            if (j >= s.len) return error.InvalidData;
            if (j == i + 2) {
                try b.runs("33");
            } else {
                try b.runs("13");
                var k = i + 2;
                while (k + 1 < j) : (k += 1) try b.runs("11");
                try b.runs("13");
            }
            i = j + 1;
        }
    }
    // The pattern ends with a space: drop it.
    _ = b.widths.pop();
    return b.finish(try wholeText(a, &b, try printable(a, data)), 10);
}

// EAN and UPC

/// Left-hand (odd parity) digit widths: space, bar, space, bar.
const ean_widths = [10][4]u8{ .{ 3, 2, 1, 1 }, .{ 2, 2, 2, 1 }, .{ 2, 1, 2, 2 }, .{ 1, 4, 1, 1 }, .{ 1, 1, 3, 2 }, .{ 1, 2, 3, 1 }, .{ 1, 1, 1, 4 }, .{ 1, 3, 1, 2 }, .{ 1, 2, 1, 3 }, .{ 3, 1, 1, 2 } };
/// EAN-13: the parity (1 even) of the left six digits by the first digit.
const ean13_parity = [10]u6{ 0b000000, 0b001011, 0b001101, 0b001110, 0b010011, 0b011001, 0b011100, 0b010101, 0b010110, 0b011010 };
/// UPC-E, number system 0: the parity (1 even) of the six digits by the check digit.
const upce_parity = [10]u6{ 0b111000, 0b110100, 0b110010, 0b110001, 0b101100, 0b100110, 0b100011, 0b101010, 0b101001, 0b100101 };
/// Five-digit add-on: the parity (1 even) by its check value.
const addon5_parity = [10]u5{ 0b11000, 0b10100, 0b10010, 0b10001, 0b01100, 0b00110, 0b00011, 0b01010, 0b01001, 0b00101 };

const EanMain = enum { none, ean8, ean13, ean13_pwcd, upca, upca_pwcd, upce };

/// A digit: L (odd parity, space first), G (even, the L widths reversed)
/// or R (bar first).
fn eanDigit(b: *Bars, d: u8, set: enum { l, g, r }, guard: bool) Error!void {
    const w = ean_widths[d];
    switch (set) {
        .l, .r => for (w) |x| try b.elem(@floatFromInt(x), guard),
        .g => for (0..4) |k| try b.elem(@floatFromInt(w[3 - k]), guard),
    }
}

fn eanGuard(b: *Bars, pattern: []const u8) Error!void {
    for (pattern) |c| try b.elem(@floatFromInt(c - '0'), true);
}

/// The digits of `s` with a check digit: computed when `s` has `n`
/// digits, verified when it has `n + 1`.
fn withCheck(a: Allocator, s: []const u8, n: usize) Error![]u8 {
    if (!allDigits(s) or (s.len != n and s.len != n + 1)) return error.InvalidData;
    const out = try a.alloc(u8, n + 1);
    @memcpy(out[0..n], s[0..n]);
    out[n] = '0' + gs1Check(s[0..n]);
    if (s.len == n + 1 and s[n] != out[n]) return error.InvalidData;
    return out;
}

/// The price check digit of a 4- or 5-digit price (GS1 variable measure).
fn priceCheck(p: []const u8) u8 {
    const w2m = [10]u8{ 0, 2, 4, 6, 8, 9, 1, 3, 5, 7 };
    const w3 = [10]u8{ 0, 3, 6, 9, 2, 5, 8, 1, 4, 7 };
    const w5p = [10]u8{ 0, 5, 1, 6, 2, 7, 3, 8, 4, 9 };
    const w5m = [10]u8{ 0, 5, 9, 4, 8, 3, 7, 2, 6, 1 };
    if (p.len == 4) {
        const sum: u32 = @as(u32, w2m[p[0] - '0']) + w2m[p[1] - '0'] + w3[p[2] - '0'] + w5m[p[3] - '0'];
        return @intCast((sum * 3) % 10);
    }
    const sum: u32 = @as(u32, w5p[p[0] - '0']) + w2m[p[1] - '0'] + w5m[p[2] - '0'] + w5p[p[3] - '0'] + w2m[p[4] - '0'];
    const v: u8 = @intCast((10 - sum % 10) % 10);
    return @intCast(std.mem.indexOfScalar(u8, &w5m, v).?);
}

/// UPC-E (number system, six digits) from a UPC-A number (11 digits,
/// without its check digit), when it compresses.
fn upceFromUpca(a: []const u8) ?[7]u8 {
    if (a[0] != '0' and a[0] != '1') return null;
    const m = a[1..6];
    const p = a[6..11];
    var e: [7]u8 = undefined;
    e[0] = a[0];
    if (m[2] <= '2' and m[3] == '0' and m[4] == '0' and std.mem.eql(u8, p[0..2], "00")) {
        e[1..7].* = .{ m[0], m[1], p[2], p[3], p[4], m[2] };
    } else if (m[3] == '0' and m[4] == '0' and std.mem.eql(u8, p[0..3], "000")) {
        e[1..7].* = .{ m[0], m[1], m[2], p[3], p[4], '3' };
    } else if (m[4] == '0' and std.mem.eql(u8, p[0..4], "0000")) {
        e[1..7].* = .{ m[0], m[1], m[2], m[3], p[4], '4' };
    } else if (std.mem.eql(u8, p[0..4], "0000") and p[4] >= '5') {
        e[1..7].* = .{ m[0], m[1], m[2], m[3], m[4], p[4] };
    } else return null;
    return e;
}

/// The UPC-A number (11 digits, no check digit) of a UPC-E one.
fn upcaFromUpce(e: []const u8) [11]u8 {
    const d = e[1..7];
    var out: [11]u8 = @splat('0');
    out[0] = e[0];
    switch (d[5]) {
        '0', '1', '2' => {
            out[1] = d[0];
            out[2] = d[1];
            out[3] = d[5];
            out[8] = d[2];
            out[9] = d[3];
            out[10] = d[4];
        },
        '3' => {
            out[1] = d[0];
            out[2] = d[1];
            out[3] = d[2];
            out[9] = d[3];
            out[10] = d[4];
        },
        '4' => {
            out[1] = d[0];
            out[2] = d[1];
            out[3] = d[2];
            out[4] = d[3];
            out[10] = d[4];
        },
        else => {
            @memcpy(out[1..6], d[0..5]);
            out[10] = d[5];
        },
    }
    return out;
}

fn eanUpc(a: Allocator, data: []const u8, main: EanMain, addon_len: usize, opts: Options) Error!Linear {
    _ = opts;
    // The digits, the add-on after a space or '+', or as the last digits.
    var digits: std.ArrayList(u8) = .empty;
    var split: ?usize = null;
    for (std.mem.trim(u8, data, " ")) |c| {
        if (c == ' ' or c == '+') {
            if (split != null) return error.InvalidData;
            split = digits.items.len;
        } else if (std.ascii.isDigit(c)) {
            try digits.append(a, c);
        } else if (c != '-') return error.InvalidData;
    }
    if (digits.items.len > 32) return error.TooLong;
    const all = digits.items;
    if (all.len < addon_len) return error.InvalidData;
    const cut = split orelse all.len - addon_len;
    if (all.len - cut != addon_len) return error.InvalidData;
    const m = all[0..cut];
    const add = all[cut..];
    var b: Bars = .{ .a = a, .guards = true };
    var segs: std.ArrayList(Segment) = .empty;
    switch (main) {
        .none => if (m.len != 0) return error.InvalidData,
        .ean13, .ean13_pwcd, .upca, .upca_pwcd => {
            var full: []u8 = undefined;
            if (main == .upca or main == .upca_pwcd) {
                var src: []const u8 = m;
                if (main == .upca_pwcd) src = try withPrice(a, m, 11, 4);
                const u = try withCheck(a, src, 11);
                full = try std.mem.concat(a, u8, &.{ "0", u });
            } else {
                var src: []const u8 = m;
                if (main == .ean13_pwcd) src = try withPrice(a, m, 12, 5);
                full = try withCheck(a, src, 12);
            }
            const upc = main == .upca or main == .upca_pwcd;
            const par = ean13_parity[full[0] - '0'];
            try eanGuard(&b, "111");
            for (full[1..7], 0..) |c, k| {
                const even = (par >> @intCast(5 - k)) & 1 == 1;
                try eanDigit(&b, c - '0', if (even) .g else .l, upc and k == 0);
            }
            try eanGuard(&b, "11111");
            for (full[7..13], 0..) |c, k| try eanDigit(&b, c - '0', .r, upc and k == 5);
            try eanGuard(&b, "111");
            if (upc) {
                try segs.append(a, .{ .text = full[1..2], .start = -7, .end = 0 });
                try segs.append(a, .{ .text = full[2..7], .start = 10, .end = 45 });
                try segs.append(a, .{ .text = full[7..12], .start = 50, .end = 85 });
                try segs.append(a, .{ .text = full[12..13], .start = 95, .end = 102 });
            } else {
                try segs.append(a, .{ .text = full[0..1], .start = -7, .end = 0 });
                try segs.append(a, .{ .text = full[1..7], .start = 3, .end = 45 });
                try segs.append(a, .{ .text = full[7..13], .start = 50, .end = 92 });
            }
        },
        .ean8 => {
            const full = try withCheck(a, m, 7);
            try eanGuard(&b, "111");
            for (full[0..4]) |c| try eanDigit(&b, c - '0', .l, false);
            try eanGuard(&b, "11111");
            for (full[4..8]) |c| try eanDigit(&b, c - '0', .r, false);
            try eanGuard(&b, "111");
            try segs.append(a, .{ .text = full[0..4], .start = 3, .end = 31 });
            try segs.append(a, .{ .text = full[4..8], .start = 36, .end = 64 });
        },
        .upce => {
            var e: [7]u8 = undefined;
            var given_check: ?u8 = null;
            switch (m.len) {
                6 => {
                    e[0] = '0';
                    @memcpy(e[1..7], m);
                },
                7 => @memcpy(&e, m),
                8 => {
                    @memcpy(&e, m[0..7]);
                    given_check = m[7];
                },
                11, 12 => {
                    e = upceFromUpca(m[0..11]) orelse return error.InvalidData;
                    if (m.len == 12) given_check = m[11];
                },
                else => return error.InvalidData,
            }
            if (e[0] != '0' and e[0] != '1') return error.InvalidData;
            const check = '0' + gs1Check(&upcaFromUpce(&e));
            if (given_check) |g| if (g != check) return error.InvalidData;
            const par0 = upce_parity[check - '0'];
            const par: u6 = if (e[0] == '0') par0 else ~par0;
            try eanGuard(&b, "111");
            for (e[1..7], 0..) |c, k| {
                const even = (par >> @intCast(5 - k)) & 1 == 1;
                try eanDigit(&b, c - '0', if (even) .g else .l, false);
            }
            try eanGuard(&b, "111111");
            const txt = try a.alloc(u8, 8);
            @memcpy(txt[0..7], &e);
            txt[7] = check;
            try segs.append(a, .{ .text = txt[0..1], .start = -7, .end = 0 });
            try segs.append(a, .{ .text = txt[1..7], .start = 3, .end = 45 });
            try segs.append(a, .{ .text = txt[7..8], .start = 51, .end = 58 });
        },
    }
    var addon_bar: ?usize = null;
    if (addon_len > 0) {
        if (main != .none) {
            try b.elem(9, false);
            addon_bar = b.guard.items.len;
        }
        const x0 = b.total();
        try addonSymbol(&b, add);
        try segs.append(a, .{ .text = add, .start = x0, .end = b.total(), .above = main != .none });
    }
    var lin = try b.finish(segs.items, 11);
    lin.addon = addon_bar;
    if (main == .none) lin.guard = &.{};
    return lin;
}

/// The digits with a price check digit put in at index 6: given
/// `n - 1` digits, it is computed from the `price_len` digits after it;
/// given `n` (or more), the digit there is verified.
fn withPrice(a: Allocator, m: []const u8, n: usize, price_len: usize) Error![]const u8 {
    if (m.len == n - 1) {
        if (6 + price_len > m.len) return error.InvalidData;
        const out = try a.alloc(u8, n);
        @memcpy(out[0..6], m[0..6]);
        out[6] = '0' + priceCheck(m[6 .. 6 + price_len]);
        @memcpy(out[7..], m[6..]);
        return out;
    }
    if (m.len < n or 7 + price_len > m.len) return error.InvalidData;
    if (m[6] != '0' + priceCheck(m[7 .. 7 + price_len])) return error.InvalidData;
    return m;
}

fn addonSymbol(b: *Bars, add: []const u8) Error!void {
    if (add.len != 2 and add.len != 5) return error.InvalidData;
    var par: u5 = 0;
    if (add.len == 2) {
        const v = (add[0] - '0') * 10 + (add[1] - '0');
        par = @as(u5, @intCast(v % 4)) << 3; // LL, LG, GL, GG in the top two bits
    } else {
        var sum: u32 = 0;
        for (add, 0..) |c, k| sum += @as(u32, c - '0') * @as(u32, if (k % 2 == 0) 3 else 9);
        par = addon5_parity[sum % 10];
    }
    for ("112") |c| try b.elem(@floatFromInt(c - '0'), false);
    for (add, 0..) |c, k| {
        if (k > 0) {
            try b.elem(1, false);
            try b.elem(1, false);
        }
        const even = (par >> @intCast(4 - k)) & 1 == 1;
        try eanDigit(b, c - '0', if (even) .g else .l, false);
    }
}

// Reed-Solomon over GF(256)

/// GF(2^8) with the field polynomial `poly`.
fn Gf256(comptime poly: u16) type {
    return struct {
        const tables = blk: {
            var exp: [512]u8 = undefined;
            var log: [256]u8 = @splat(0);
            var x: u16 = 1;
            for (0..255) |i| {
                exp[i] = @intCast(x);
                log[x] = @intCast(i);
                x <<= 1;
                if (x & 0x100 != 0) x ^= poly;
            }
            for (255..512) |i| exp[i] = exp[i - 255];
            break :blk .{ .exp = exp, .log = log };
        };

        fn mul(x: u8, y: u8) u8 {
            if (x == 0 or y == 0) return 0;
            return tables.exp[@as(usize, tables.log[x]) + tables.log[y]];
        }

        fn pow2(e: usize) u8 {
            return tables.exp[e % 255];
        }

        /// The generator polynomial of `n` check symbols with roots
        /// 2^first .. 2^(first + n - 1): its coefficients after the
        /// leading 1, highest degree first.
        fn generator(a: Allocator, n: usize, first: usize) Error![]u8 {
            const g = try a.alloc(u8, n);
            @memset(g, 0);
            g[n - 1] = 1;
            var root = pow2(first);
            for (0..n) |_| {
                for (0..n) |j| {
                    g[j] = mul(g[j], root);
                    if (j + 1 < n) g[j] ^= g[j + 1];
                }
                root = mul(root, 2);
            }
            return g;
        }

        /// The check symbols of `data` for generator `gen`.
        fn remainder(data: []const u8, gen: []const u8, out: []u8) void {
            const n = gen.len;
            @memset(out, 0);
            for (data) |b| {
                const factor = b ^ out[0];
                std.mem.copyForwards(u8, out[0 .. n - 1], out[1..n]);
                out[n - 1] = 0;
                for (gen, 0..) |g, i| out[i] ^= mul(g, factor);
            }
        }
    };
}

/// Bits, most significant first.
const BitBuf = struct {
    a: Allocator,
    bits: std.ArrayList(u1) = .empty,

    fn put(b: *BitBuf, value: u32, n: u5) Error!void {
        var i: u5 = n;
        while (i > 0) {
            i -= 1;
            try b.bits.append(b.a, @intCast((value >> i) & 1));
        }
    }

    fn len(b: *const BitBuf) usize {
        return b.bits.items.len;
    }

    /// Whole bytes (the last one padded with zeros).
    fn bytes(b: *const BitBuf, a: Allocator) Error![]u8 {
        const out = try a.alloc(u8, (b.bits.items.len + 7) / 8);
        @memset(out, 0);
        for (b.bits.items, 0..) |bit, i| out[i / 8] |= @as(u8, bit) << @intCast(7 - i % 8);
        return out;
    }
};

/// A module grid being built, with the modules that are function
/// patterns (not data) marked.
const Grid = struct {
    w: usize,
    h: usize,
    dark: []bool,
    func: []bool,

    fn init(a: Allocator, w: usize, h: usize) Error!Grid {
        const dark = try a.alloc(bool, w * h);
        const func = try a.alloc(bool, w * h);
        @memset(dark, false);
        @memset(func, false);
        return .{ .w = w, .h = h, .dark = dark, .func = func };
    }

    fn get(g: *const Grid, x: usize, y: usize) bool {
        return g.dark[y * g.w + x];
    }

    fn set(g: *Grid, x: usize, y: usize, v: bool) void {
        g.dark[y * g.w + x] = v;
    }

    fn setFunc(g: *Grid, x: usize, y: usize, v: bool) void {
        g.dark[y * g.w + x] = v;
        g.func[y * g.w + x] = true;
    }

    fn isFunc(g: *const Grid, x: usize, y: usize) bool {
        return g.func[y * g.w + x];
    }

    fn matrix(g: *const Grid, quiet: u32) Matrix {
        return .{ .width = @intCast(g.w), .height = @intCast(g.h), .dark = g.dark, .quiet = quiet };
    }
};

// QR Code

/// Check codewords per block, by error correction level (L, M, Q, H)
/// and version.
const qr_ecc_per_block = [4][41]u8{
    .{ 0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30, 26, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30 },
    .{ 0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28 },
    .{ 0, 13, 22, 18, 26, 18, 24, 18, 22, 20, 24, 28, 26, 24, 20, 30, 24, 28, 28, 26, 30, 28, 30, 30, 30, 30, 28, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30 },
    .{ 0, 17, 28, 22, 16, 22, 28, 26, 26, 24, 28, 24, 28, 22, 24, 24, 30, 28, 28, 26, 28, 30, 24, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30 },
};

/// Error correction blocks, by level and version.
const qr_blocks = [4][41]u8{
    .{ 0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8, 8, 9, 9, 10, 12, 12, 12, 13, 14, 15, 16, 17, 18, 19, 19, 20, 21, 22, 24, 25 },
    .{ 0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35, 37, 38, 40, 43, 45, 47, 49 },
    .{ 0, 1, 1, 2, 2, 4, 4, 6, 6, 8, 8, 8, 10, 12, 16, 12, 17, 16, 18, 21, 20, 23, 23, 25, 27, 29, 34, 34, 35, 38, 40, 43, 45, 48, 51, 53, 56, 59, 62, 65, 68 },
    .{ 0, 1, 1, 2, 4, 4, 4, 5, 6, 8, 8, 11, 11, 16, 16, 18, 16, 19, 21, 25, 25, 25, 34, 30, 32, 35, 37, 40, 42, 45, 48, 51, 54, 57, 60, 63, 66, 70, 74, 77, 81 },
};

const qr_alnum = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:";

/// Data modules of a version (all but the function patterns and the
/// format and version information).
fn qrRawModules(ver: usize) usize {
    var r = (16 * ver + 128) * ver + 64;
    if (ver >= 2) {
        const na = ver / 7 + 2;
        r -= (25 * na - 10) * na - 55;
        if (ver >= 7) r -= 36;
    }
    return r;
}

fn qrDataCodewords(ver: usize, ecl: usize) usize {
    return qrRawModules(ver) / 8 - @as(usize, qr_ecc_per_block[ecl][ver]) * qr_blocks[ecl][ver];
}

/// The centres of the alignment patterns, along each axis.
fn qrAlignment(ver: usize, out: *[7]usize) []usize {
    if (ver == 1) return out[0..0];
    const na = ver / 7 + 2;
    const size = ver * 4 + 17;
    const step = (ver * 8 + na * 3 + 5) / (na * 4 - 4) * 2;
    out[0] = 6;
    var i: usize = na - 1;
    var pos = size - 7;
    while (i >= 1) : (i -= 1) {
        out[i] = pos;
        pos -%= step;
    }
    return out[0..na];
}

const QrMode = enum(u3) { numeric, alnum, byte };

fn qrCountBits(m: QrMode, cls: usize) u5 {
    const t = [3][3]u5{ .{ 10, 12, 14 }, .{ 9, 11, 13 }, .{ 8, 16, 16 } };
    return t[@backingInt(m)][cls];
}

fn qrAllowed(m: QrMode, c: u8) bool {
    return switch (m) {
        .numeric => std.ascii.isDigit(c),
        .alnum => std.mem.indexOfScalar(u8, qr_alnum, c) != null,
        .byte => true,
    };
}

const QrSeg = struct { mode: QrMode, start: usize, end: usize };

/// The segments of the shortest encoding (for versions of size class
/// `cls`: 1-9, 10-26, 27-40), and its length in bits; null when a
/// segment is too long for its count field.
fn qrSegments(a: Allocator, data: []const u8, cls: usize) Error!?struct { segs: []QrSeg, bits: usize } {
    const n = data.len;
    const inf: u64 = std.math.maxInt(u32);
    const from = try a.alloc([3]u8, n);
    var cost: [3]u64 = undefined;
    var head: [3]u64 = undefined;
    for (0..3) |m| {
        head[m] = (4 + @as(u64, qrCountBits(@fromBackingInt(@intCast(m)), cls))) * 6;
        cost[m] = head[m];
    }
    const per = [3]u64{ 20, 33, 48 };
    for (data, 0..) |c, i| {
        var next: [3]u64 = .{ inf, inf, inf };
        for (0..3) |m| {
            if (!qrAllowed(@fromBackingInt(@intCast(m)), c)) continue;
            for (0..3) |k| {
                const base = if (k == m) cost[k] else (cost[k] + 5) / 6 * 6 + head[m];
                if (base + per[m] < next[m]) {
                    next[m] = base + per[m];
                    from[i][m] = @intCast(k);
                }
            }
        }
        cost = next;
    }
    var m: usize = 0;
    for (1..3) |k| if (cost[k] < cost[m]) {
        m = k;
    };
    const modes = try a.alloc(QrMode, n);
    var i = n;
    while (i > 0) {
        i -= 1;
        modes[i] = @fromBackingInt(@intCast(m));
        m = from[i][m];
    }
    var segs: std.ArrayList(QrSeg) = .empty;
    var bits: usize = 0;
    var s: usize = 0;
    while (s < n) {
        var e = s + 1;
        while (e < n and modes[e] == modes[s]) e += 1;
        const len = e - s;
        const cb = qrCountBits(modes[s], cls);
        if (len >= @as(usize, 1) << cb) return null;
        bits += 4 + cb + switch (modes[s]) {
            .numeric => len / 3 * 10 + ([3]usize{ 0, 4, 7 })[len % 3],
            .alnum => len / 2 * 11 + (len % 2) * 6,
            .byte => len * 8,
        };
        try segs.append(a, .{ .mode = modes[s], .start = s, .end = e });
        s = e;
    }
    return .{ .segs = segs.items, .bits = bits };
}

fn qrCode(a: Allocator, data: []const u8, opts: Options) Error!Matrix {
    const ecl: usize = @min(opts.ec_level orelse 0, 3);
    // The smallest version that holds the data.
    var ver: usize = 1;
    var segs: []QrSeg = &.{};
    var cls_done: [3]?@TypeOf((try qrSegments(a, "", 0)).?) = .{ null, null, null };
    var found = false;
    while (ver <= 40) : (ver += 1) {
        const cls: usize = if (ver <= 9) 0 else if (ver <= 26) 1 else 2;
        if (cls_done[cls] == null) cls_done[cls] = (try qrSegments(a, data, cls)) orelse .{ .segs = &.{}, .bits = std.math.maxInt(usize) };
        const r = cls_done[cls].?;
        if (r.bits <= qrDataCodewords(ver, ecl) * 8) {
            segs = r.segs;
            found = true;
            break;
        }
    }
    if (!found) return error.TooLong;
    const cls: usize = if (ver <= 9) 0 else if (ver <= 26) 1 else 2;
    const cap = qrDataCodewords(ver, ecl) * 8;
    var bb: BitBuf = .{ .a = a };
    for (segs) |sg| {
        const part = data[sg.start..sg.end];
        try bb.put(switch (sg.mode) {
            .numeric => 1,
            .alnum => 2,
            .byte => 4,
        }, 4);
        try bb.put(@intCast(part.len), qrCountBits(sg.mode, cls));
        switch (sg.mode) {
            .numeric => {
                var i: usize = 0;
                while (i < part.len) {
                    const k: usize = @min(3, part.len - i);
                    const v = std.fmt.parseInt(u32, part[i .. i + k], 10) catch unreachable;
                    try bb.put(v, @intCast(k * 3 + 1));
                    i += k;
                }
            },
            .alnum => {
                var i: usize = 0;
                while (i + 1 < part.len) : (i += 2) {
                    const v = std.mem.indexOfScalar(u8, qr_alnum, part[i]).? * 45 + std.mem.indexOfScalar(u8, qr_alnum, part[i + 1]).?;
                    try bb.put(@intCast(v), 11);
                }
                if (i < part.len) try bb.put(@intCast(std.mem.indexOfScalar(u8, qr_alnum, part[i]).?), 6);
            },
            .byte => for (part) |c| try bb.put(c, 8),
        }
    }
    try bb.put(0, @intCast(@min(4, cap - bb.len())));
    try bb.put(0, @intCast((8 - bb.len() % 8) % 8));
    var pad: u32 = 0xEC;
    while (bb.len() < cap) : (pad ^= 0xEC ^ 0x11) try bb.put(pad, 8);
    const codewords = try qrInterleave(a, try bb.bytes(a), ver, ecl);
    return qrDraw(a, codewords, ver, ecl);
}

const Qr = Gf256(0x11D);

/// Data and check codewords, the blocks interleaved.
fn qrInterleave(a: Allocator, data: []const u8, ver: usize, ecl: usize) Error![]u8 {
    const nb: usize = qr_blocks[ecl][ver];
    const ecc_len: usize = qr_ecc_per_block[ecl][ver];
    const raw = qrRawModules(ver) / 8;
    const n_short = nb - raw % nb;
    const short_len = raw / nb;
    const gen = try Qr.generator(a, ecc_len, 0);
    const blocks = try a.alloc([]u8, nb);
    var k: usize = 0;
    for (blocks, 0..) |*blk, i| {
        const dlen = short_len - ecc_len + @intFromBool(i >= n_short);
        const b = try a.alloc(u8, short_len + 1);
        @memcpy(b[0..dlen], data[k .. k + dlen]);
        k += dlen;
        Qr.remainder(b[0..dlen], gen, b[dlen .. dlen + ecc_len]);
        blk.* = b[0 .. dlen + ecc_len];
    }
    var out: std.ArrayList(u8) = .empty;
    for (0..short_len + 1) |i| for (blocks, 0..) |blk, j| {
        // Short blocks have no codeword at the end of their data.
        if (i == short_len - ecc_len and j < n_short) continue;
        const idx = if (j < n_short and i > short_len - ecc_len) i - 1 else i;
        if (idx < blk.len) try out.append(a, blk[idx]);
    };
    std.debug.assert(out.items.len == raw);
    return out.items;
}

fn qrDraw(a: Allocator, codewords: []const u8, ver: usize, ecl: usize) Error!Matrix {
    const size = ver * 4 + 17;
    var g = try Grid.init(a, size, size);
    // Timing patterns, finders, alignment patterns.
    for (0..size) |i| {
        g.setFunc(6, i, i % 2 == 0);
        g.setFunc(i, 6, i % 2 == 0);
    }
    for ([_][2]usize{ .{ 3, 3 }, .{ size - 4, 3 }, .{ 3, size - 4 } }) |c| {
        var dy: i32 = -4;
        while (dy <= 4) : (dy += 1) {
            var dx: i32 = -4;
            while (dx <= 4) : (dx += 1) {
                const xx = @as(i32, @intCast(c[0])) + dx;
                const yy = @as(i32, @intCast(c[1])) + dy;
                if (xx < 0 or yy < 0 or xx >= size or yy >= size) continue;
                const dist = @max(@abs(dx), @abs(dy));
                g.setFunc(@intCast(xx), @intCast(yy), dist != 2 and dist != 4);
            }
        }
    }
    var al: [7]usize = undefined;
    const pos = qrAlignment(ver, &al);
    for (pos, 0..) |py, i| for (pos, 0..) |px, j| {
        const last = pos.len - 1;
        if ((i == 0 and j == 0) or (i == 0 and j == last) or (i == last and j == 0)) continue;
        for (0..5) |dy| for (0..5) |dx| {
            const d = @max(@abs(@as(i32, @intCast(dx)) - 2), @abs(@as(i32, @intCast(dy)) - 2));
            g.setFunc(px + dx - 2, py + dy - 2, d != 1);
        };
    };
    qrFormat(&g, ecl, 0);
    if (ver >= 7) {
        var rem: u32 = @intCast(ver);
        for (0..12) |_| rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
        const bits: u32 = @as(u32, @intCast(ver)) << 12 | rem;
        for (0..18) |i| {
            const bit = (bits >> @intCast(i)) & 1 == 1;
            const x = size - 11 + i % 3;
            const y = i / 3;
            g.setFunc(x, y, bit);
            g.setFunc(y, x, bit);
        }
    }
    // Data, in two-module columns zigzagging up and down from the right.
    var bit_i: usize = 0;
    var right: usize = size - 1;
    while (right >= 1) {
        if (right == 6) right = 5;
        for (0..size) |vert| for (0..2) |j| {
            const x = right - j;
            const upward = ((right + 1) & 2) == 0;
            const y = if (upward) size - 1 - vert else vert;
            if (!g.isFunc(x, y) and bit_i < codewords.len * 8) {
                g.set(x, y, (codewords[bit_i >> 3] >> @intCast(7 - (bit_i & 7))) & 1 == 1);
                bit_i += 1;
            }
        };
        if (right < 2) break;
        right -= 2;
    }
    // The mask with the lowest penalty.
    var best: usize = 0;
    var best_score: usize = std.math.maxInt(usize);
    for (0..8) |m| {
        qrMask(&g, m);
        qrFormat(&g, ecl, m);
        const score = qrPenalty(&g);
        if (score < best_score) {
            best_score = score;
            best = m;
        }
        qrMask(&g, m);
    }
    qrMask(&g, best);
    qrFormat(&g, ecl, best);
    return g.matrix(4);
}

fn qrMask(g: *Grid, m: usize) void {
    for (0..g.h) |y| for (0..g.w) |x| {
        if (g.isFunc(x, y)) continue;
        const inv = switch (m) {
            0 => (x + y) % 2 == 0,
            1 => y % 2 == 0,
            2 => x % 3 == 0,
            3 => (x + y) % 3 == 0,
            4 => (x / 3 + y / 2) % 2 == 0,
            5 => x * y % 2 + x * y % 3 == 0,
            6 => (x * y % 2 + x * y % 3) % 2 == 0,
            else => ((x + y) % 2 + x * y % 3) % 2 == 0,
        };
        if (inv) g.set(x, y, !g.get(x, y));
    };
}

fn qrFormat(g: *Grid, ecl: usize, mask: usize) void {
    const ecl_bits = [4]u32{ 1, 0, 3, 2 };
    const data: u32 = ecl_bits[ecl] << 3 | @as(u32, @intCast(mask));
    var rem = data;
    for (0..10) |_| rem = (rem << 1) ^ ((rem >> 9) * 0x537);
    const bits = (data << 10 | rem) ^ 0x5412;
    const size = g.w;
    const bit = struct {
        fn f(b: u32, i: usize) bool {
            return (b >> @intCast(i)) & 1 == 1;
        }
    }.f;
    for (0..6) |i| g.setFunc(8, i, bit(bits, i));
    g.setFunc(8, 7, bit(bits, 6));
    g.setFunc(8, 8, bit(bits, 7));
    g.setFunc(7, 8, bit(bits, 8));
    for (9..15) |i| g.setFunc(14 - i, 8, bit(bits, i));
    for (0..8) |i| g.setFunc(size - 1 - i, 8, bit(bits, i));
    for (8..15) |i| g.setFunc(8, size - 15 + i, bit(bits, i));
    g.setFunc(8, size - 8, true);
}

fn qrPenalty(g: *const Grid) usize {
    const size = g.w;
    var result: usize = 0;
    for (0..2) |pass| {
        for (0..size) |a| {
            var run_color = false;
            var run: usize = 0;
            var hist: [7]usize = @splat(0);
            for (0..size) |b| {
                const c = if (pass == 0) g.get(b, a) else g.get(a, b);
                if (c == run_color) {
                    run += 1;
                    if (run == 5) result += 3 else if (run > 5) result += 1;
                } else {
                    finderHistory(run, &hist, size);
                    if (!run_color) result += finderCount(&hist) * 40;
                    run_color = c;
                    run = 1;
                }
            }
            if (run_color) {
                finderHistory(run, &hist, size);
                run = 0;
            }
            finderHistory(run + size, &hist, size);
            result += finderCount(&hist) * 40;
        }
    }
    for (0..size - 1) |y| for (0..size - 1) |x| {
        const c = g.get(x, y);
        if (c == g.get(x + 1, y) and c == g.get(x, y + 1) and c == g.get(x + 1, y + 1)) result += 3;
    };
    var dark: usize = 0;
    for (g.dark) |d| dark += @intFromBool(d);
    const total = size * size;
    const diff = if (dark * 20 > total * 10) dark * 20 - total * 10 else total * 10 - dark * 20;
    const k = (diff + total - 1) / total - 1;
    return result + k * 10;
}

fn finderHistory(run0: usize, hist: *[7]usize, size: usize) void {
    var run = run0;
    if (hist[0] == 0) run += size;
    std.mem.copyBackwards(usize, hist[1..7], hist[0..6]);
    hist[0] = run;
}

fn finderCount(h: *const [7]usize) usize {
    const n = h[1];
    const core = n > 0 and h[2] == n and h[3] == n * 3 and h[4] == n and h[5] == n;
    return @as(usize, @intFromBool(core and h[0] >= n * 4 and h[6] >= n)) + @intFromBool(core and h[6] >= n * 4 and h[0] >= n);
}

// Data Matrix (ECC 200)

const DmSize = struct {
    rows: u16,
    cols: u16,
    /// Data region size, without the finder and clock patterns.
    region_rows: u8,
    region_cols: u8,
    data: u16,
    ecc: u16,
    /// Interleaved Reed-Solomon blocks.
    blocks: u8,
};

/// The ECC 200 symbol sizes, the squares then the rectangles.
const dm_sizes = [_]DmSize{
    .{ .rows = 10, .cols = 10, .region_rows = 8, .region_cols = 8, .data = 3, .ecc = 5, .blocks = 1 },
    .{ .rows = 12, .cols = 12, .region_rows = 10, .region_cols = 10, .data = 5, .ecc = 7, .blocks = 1 },
    .{ .rows = 14, .cols = 14, .region_rows = 12, .region_cols = 12, .data = 8, .ecc = 10, .blocks = 1 },
    .{ .rows = 16, .cols = 16, .region_rows = 14, .region_cols = 14, .data = 12, .ecc = 12, .blocks = 1 },
    .{ .rows = 18, .cols = 18, .region_rows = 16, .region_cols = 16, .data = 18, .ecc = 14, .blocks = 1 },
    .{ .rows = 20, .cols = 20, .region_rows = 18, .region_cols = 18, .data = 22, .ecc = 18, .blocks = 1 },
    .{ .rows = 22, .cols = 22, .region_rows = 20, .region_cols = 20, .data = 30, .ecc = 20, .blocks = 1 },
    .{ .rows = 24, .cols = 24, .region_rows = 22, .region_cols = 22, .data = 36, .ecc = 24, .blocks = 1 },
    .{ .rows = 26, .cols = 26, .region_rows = 24, .region_cols = 24, .data = 44, .ecc = 28, .blocks = 1 },
    .{ .rows = 32, .cols = 32, .region_rows = 14, .region_cols = 14, .data = 62, .ecc = 36, .blocks = 1 },
    .{ .rows = 36, .cols = 36, .region_rows = 16, .region_cols = 16, .data = 86, .ecc = 42, .blocks = 1 },
    .{ .rows = 40, .cols = 40, .region_rows = 18, .region_cols = 18, .data = 114, .ecc = 48, .blocks = 1 },
    .{ .rows = 44, .cols = 44, .region_rows = 20, .region_cols = 20, .data = 144, .ecc = 56, .blocks = 1 },
    .{ .rows = 48, .cols = 48, .region_rows = 22, .region_cols = 22, .data = 174, .ecc = 68, .blocks = 1 },
    .{ .rows = 52, .cols = 52, .region_rows = 24, .region_cols = 24, .data = 204, .ecc = 84, .blocks = 2 },
    .{ .rows = 64, .cols = 64, .region_rows = 14, .region_cols = 14, .data = 280, .ecc = 112, .blocks = 2 },
    .{ .rows = 72, .cols = 72, .region_rows = 16, .region_cols = 16, .data = 368, .ecc = 144, .blocks = 4 },
    .{ .rows = 80, .cols = 80, .region_rows = 18, .region_cols = 18, .data = 456, .ecc = 192, .blocks = 4 },
    .{ .rows = 88, .cols = 88, .region_rows = 20, .region_cols = 20, .data = 576, .ecc = 224, .blocks = 4 },
    .{ .rows = 96, .cols = 96, .region_rows = 22, .region_cols = 22, .data = 696, .ecc = 272, .blocks = 4 },
    .{ .rows = 104, .cols = 104, .region_rows = 24, .region_cols = 24, .data = 816, .ecc = 336, .blocks = 6 },
    .{ .rows = 120, .cols = 120, .region_rows = 18, .region_cols = 18, .data = 1050, .ecc = 408, .blocks = 6 },
    .{ .rows = 132, .cols = 132, .region_rows = 20, .region_cols = 20, .data = 1304, .ecc = 496, .blocks = 8 },
    .{ .rows = 144, .cols = 144, .region_rows = 22, .region_cols = 22, .data = 1558, .ecc = 620, .blocks = 10 },
    .{ .rows = 8, .cols = 18, .region_rows = 6, .region_cols = 16, .data = 5, .ecc = 7, .blocks = 1 },
    .{ .rows = 8, .cols = 32, .region_rows = 6, .region_cols = 14, .data = 10, .ecc = 11, .blocks = 1 },
    .{ .rows = 12, .cols = 26, .region_rows = 10, .region_cols = 24, .data = 16, .ecc = 14, .blocks = 1 },
    .{ .rows = 12, .cols = 36, .region_rows = 10, .region_cols = 16, .data = 22, .ecc = 18, .blocks = 1 },
    .{ .rows = 16, .cols = 36, .region_rows = 14, .region_cols = 16, .data = 32, .ecc = 24, .blocks = 1 },
    .{ .rows = 16, .cols = 48, .region_rows = 14, .region_cols = 22, .data = 49, .ecc = 28, .blocks = 1 },
};

const Dm = Gf256(0x12D);

/// An encodation of the data: the codewords, and whether the last one
/// is an unlatch that may go when the symbol has no room after it (one
/// ASCII codeword follows C40 or Text triplets).
const DmCodes = struct {
    cw: []const u8,
    optional_unlatch: ?usize = null,
    /// Ends in C40 or Text, which padding unlatches.
    latched: bool = false,
    too_long: bool = false,
};

fn dmAscii(a: Allocator, out: *std.ArrayList(u8), data: []const u8) Error!void {
    var i: usize = 0;
    while (i < data.len) {
        const c = data[i];
        if (i + 1 < data.len and std.ascii.isDigit(c) and std.ascii.isDigit(data[i + 1])) {
            try out.append(a, 130 + (c - '0') * 10 + (data[i + 1] - '0'));
            i += 2;
            continue;
        }
        if (c >= 128) {
            try out.append(a, 235);
            try out.append(a, c - 127);
        } else try out.append(a, c + 1);
        i += 1;
    }
}

/// C40 (`text` false) or Text values of one character: a shift and a
/// value, or the value alone for the basic set.
fn dmC40Values(c0: u8, text: bool, out: *[4]u8) []const u8 {
    var n: usize = 0;
    var c = c0;
    if (c >= 128) {
        out[0] = 1;
        out[1] = 30;
        n = 2;
        c -= 128;
    }
    const lower = std.ascii.isLower(c);
    const upper = std.ascii.isUpper(c);
    if (c == ' ') {
        out[n] = 3;
        n += 1;
    } else if (std.ascii.isDigit(c)) {
        out[n] = c - '0' + 4;
        n += 1;
    } else if ((upper and !text) or (lower and text)) {
        out[n] = (if (text) c - 'a' else c - 'A') + 14;
        n += 1;
    } else if (c < 32) {
        out[n..][0..2].* = .{ 0, c };
        n += 2;
    } else if (c <= 47) {
        out[n..][0..2].* = .{ 1, c - 33 };
        n += 2;
    } else if (c <= 64) {
        out[n..][0..2].* = .{ 1, c - 58 + 15 };
        n += 2;
    } else if (c <= 95 and !(upper and text)) {
        out[n..][0..2].* = .{ 1, c - 91 + 22 };
        n += 2;
    } else if (text) {
        // Text's shift 3 set: ` A-Z { | } ~ DEL.
        out[n..][0..2].* = .{ 2, if (c == 96) 0 else if (upper) c - 'A' + 1 else c - 123 + 27 };
        n += 2;
    } else {
        out[n..][0..2].* = .{ 2, c - 96 };
        n += 2;
    }
    return out[0..n];
}

fn dmC40(a: Allocator, data: []const u8, text: bool) Error!DmCodes {
    var vals: std.ArrayList(u8) = .empty;
    // Values before each character, to back off whole characters at the end.
    const starts = try a.alloc(usize, data.len + 1);
    for (data, 0..) |c, i| {
        starts[i] = vals.items.len;
        var buf: [4]u8 = undefined;
        try vals.appendSlice(a, dmC40Values(c, text, &buf));
    }
    starts[data.len] = vals.items.len;
    // Characters at the end that do not fill a triplet go in ASCII,
    // unless two values are left, which a shift 1 completes.
    var keep = data.len;
    while (keep > 0 and starts[keep] % 3 == 1) keep -= 1;
    var v: std.ArrayList(u8) = .empty;
    try v.appendSlice(a, vals.items[0..starts[keep]]);
    if (v.items.len % 3 == 2) try v.append(a, 0);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, if (text) 239 else 230);
    var i: usize = 0;
    while (i < v.items.len) : (i += 3) {
        const x: u16 = 1600 * @as(u16, v.items[i]) + 40 * @as(u16, v.items[i + 1]) + v.items[i + 2] + 1;
        try out.append(a, @intCast(x >> 8));
        try out.append(a, @intCast(x & 0xFF));
    }
    if (keep == data.len) return .{ .cw = out.items, .latched = true };
    try out.append(a, 254);
    const unlatch = out.items.len - 1;
    try dmAscii(a, &out, data[keep..]);
    return .{ .cw = out.items, .optional_unlatch = if (out.items.len - unlatch == 2) unlatch else null };
}

/// Base 256: null when the data is longer than the largest symbol holds.
fn dmBase256(a: Allocator, data: []const u8) Error!?DmCodes {
    if (data.len > 1555) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, 231);
    if (data.len < 250) {
        try out.append(a, @intCast(data.len));
    } else {
        try out.append(a, @intCast(data.len / 250 + 249));
        try out.append(a, @intCast(data.len % 250));
    }
    try out.appendSlice(a, data);
    return .{ .cw = out.items };
}

/// The randomising of Base 256 codewords, at 1-based position `pos`.
fn dm255(v: u8, pos: usize) u8 {
    const r: usize = (149 * pos) % 255 + 1;
    return @intCast((v + r) % 256);
}

fn dataMatrix(a: Allocator, data: []const u8, opts: Options) Error!Matrix {
    if (data.len > 3116) return error.TooLong;
    var ascii: std.ArrayList(u8) = .empty;
    try dmAscii(a, &ascii, data);
    const cands = [_]DmCodes{ .{ .cw = ascii.items }, try dmC40(a, data, false), try dmC40(a, data, true), (try dmBase256(a, data)) orelse .{ .cw = &.{}, .too_long = true } };
    // The smallest symbol any encodation fits, and the shortest
    // encodation in it.
    var best: ?struct { size: usize, codes: usize, len: usize } = null;
    for (cands, 0..) |c, ci| for (dm_sizes, 0..) |s, si| {
        if (!dmSizeOk(s, opts)) continue;
        const short = c.optional_unlatch != null and s.data == c.cw.len - 1;
        const len = if (short) c.cw.len - 1 else c.cw.len;
        if (len > s.data or c.too_long) continue;
        const better = if (best) |b| s.data < dm_sizes[b.size].data or (s.data == dm_sizes[b.size].data and len < b.len) else true;
        if (better) best = .{ .size = si, .codes = ci, .len = len };
    };
    const b = best orelse return error.TooLong;
    const size = dm_sizes[b.size];
    const c = cands[b.codes];
    var cw = try a.alloc(u8, size.data + size.ecc);
    var n: usize = 0;
    for (c.cw, 0..) |x, i| {
        if (c.optional_unlatch == i and b.len < c.cw.len) continue;
        cw[n] = x;
        n += 1;
    }
    if (b.codes == 3) for (1..n) |i| {
        cw[i] = dm255(cw[i], i + 1);
    };
    // Pads, after an unlatch when C40 or Text is still latched (a single
    // codeword left after triplets is read as ASCII).
    if (c.latched and size.data - n >= 2) {
        cw[n] = 254;
        n += 1;
    }
    if (n < size.data) {
        cw[n] = 129;
        n += 1;
    }
    while (n < size.data) : (n += 1) {
        const r = (149 * (n + 1)) % 253 + 1;
        const v = 129 + r;
        cw[n] = @intCast(if (v <= 254) v else v - 254);
    }
    // Check codewords, block by block (codewords interleaved).
    const nb: usize = size.blocks;
    const ecc_per = size.ecc / nb;
    const gen = try Dm.generator(a, ecc_per, 1);
    const block = try a.alloc(u8, size.data / nb + 1);
    const ecc = try a.alloc(u8, ecc_per);
    for (0..nb) |bi| {
        var k: usize = 0;
        var i = bi;
        while (i < size.data) : (i += nb) {
            block[k] = cw[i];
            k += 1;
        }
        Dm.remainder(block[0..k], gen, ecc);
        for (0..ecc_per) |j| cw[size.data + bi + j * nb] = ecc[j];
    }
    return dmDraw(a, size, cw);
}

fn dmSizeOk(s: DmSize, opts: Options) bool {
    const rows = opts.data_rows orelse 0;
    const cols = opts.data_columns orelse 0;
    if (rows == 0 and cols == 0) return s.rows == s.cols;
    return s.rows >= rows and s.cols >= cols;
}

fn dmDraw(a: Allocator, size: DmSize, cw: []const u8) Error!Matrix {
    const nrows: usize = size.rows - 2 * (size.rows / (@as(usize, size.region_rows) + 2));
    const ncols: usize = size.cols - 2 * (size.cols / (@as(usize, size.region_cols) + 2));
    // The data area without its patterns: 0 unset, 1 light, 2 dark.
    const area = try a.alloc(u8, nrows * ncols);
    @memset(area, 0);
    var p: DmPlace = .{ .area = area, .rows = nrows, .cols = ncols, .cw = cw };
    p.place();
    var g = try Grid.init(a, size.cols, size.rows);
    const rr: usize = size.region_rows;
    const rc: usize = size.region_cols;
    for (0..size.rows / (rr + 2)) |ry| for (0..size.cols / (rc + 2)) |rx| {
        const x0 = rx * (rc + 2);
        const y0 = ry * (rr + 2);
        for (0..rc + 2) |i| {
            g.set(x0 + i, y0, i % 2 == 0);
            g.set(x0 + i, y0 + rr + 1, true);
        }
        for (0..rr + 2) |j| {
            g.set(x0, y0 + j, true);
            g.set(x0 + rc + 1, y0 + j, j % 2 == 1);
        }
        for (0..rr) |y| for (0..rc) |x| {
            g.set(x0 + 1 + x, y0 + 1 + y, area[(ry * rr + y) * ncols + rx * rc + x] == 2);
        };
    };
    return g.matrix(1);
}

/// ECC 200 module placement (ISO/IEC 16022 annex F).
const DmPlace = struct {
    area: []u8,
    rows: usize,
    cols: usize,
    cw: []const u8,

    fn module(p: *DmPlace, row0: isize, col0: isize, pos: usize, bit: u3) void {
        var row = row0;
        var col = col0;
        const nr: isize = @intCast(p.rows);
        const nc: isize = @intCast(p.cols);
        if (row < 0) {
            row += nr;
            col += 4 - @mod(nr + 4, 8);
        }
        if (col < 0) {
            col += nc;
            row += 4 - @mod(nc + 4, 8);
        }
        const v = (p.cw[pos] >> (7 - @as(u3, bit))) & 1;
        p.area[@as(usize, @intCast(row)) * p.cols + @as(usize, @intCast(col))] = 1 + v;
    }

    fn utah(p: *DmPlace, row: isize, col: isize, pos: usize) void {
        p.module(row - 2, col - 2, pos, 0);
        p.module(row - 2, col - 1, pos, 1);
        p.module(row - 1, col - 2, pos, 2);
        p.module(row - 1, col - 1, pos, 3);
        p.module(row - 1, col, pos, 4);
        p.module(row, col - 2, pos, 5);
        p.module(row, col - 1, pos, 6);
        p.module(row, col, pos, 7);
    }

    fn corner(p: *DmPlace, cells: [8][2]isize, pos: usize) void {
        for (cells, 0..) |rc, i| p.module(rc[0], rc[1], pos, @intCast(i));
    }

    fn place(p: *DmPlace) void {
        const nr: isize = @intCast(p.rows);
        const nc: isize = @intCast(p.cols);
        var pos: usize = 0;
        var row: isize = 4;
        var col: isize = 0;
        while (true) {
            if (row == nr and col == 0) {
                p.corner(.{ .{ nr - 1, 0 }, .{ nr - 1, 1 }, .{ nr - 1, 2 }, .{ 0, nc - 2 }, .{ 0, nc - 1 }, .{ 1, nc - 1 }, .{ 2, nc - 1 }, .{ 3, nc - 1 } }, pos);
                pos += 1;
            }
            if (row == nr - 2 and col == 0 and @mod(nc, 4) != 0) {
                p.corner(.{ .{ nr - 3, 0 }, .{ nr - 2, 0 }, .{ nr - 1, 0 }, .{ 0, nc - 4 }, .{ 0, nc - 3 }, .{ 0, nc - 2 }, .{ 0, nc - 1 }, .{ 1, nc - 1 } }, pos);
                pos += 1;
            }
            if (row == nr - 2 and col == 0 and @mod(nc, 8) == 4) {
                p.corner(.{ .{ nr - 3, 0 }, .{ nr - 2, 0 }, .{ nr - 1, 0 }, .{ 0, nc - 2 }, .{ 0, nc - 1 }, .{ 1, nc - 1 }, .{ 2, nc - 1 }, .{ 3, nc - 1 } }, pos);
                pos += 1;
            }
            if (row == nr + 4 and col == 2 and @mod(nc, 8) == 0) {
                p.corner(.{ .{ nr - 1, 0 }, .{ nr - 1, nc - 1 }, .{ 0, nc - 3 }, .{ 0, nc - 2 }, .{ 0, nc - 1 }, .{ 1, nc - 3 }, .{ 1, nc - 2 }, .{ 1, nc - 1 } }, pos);
                pos += 1;
            }
            while (true) {
                if (row >= 0 and row < nr and col >= 0 and col < nc and p.area[@as(usize, @intCast(row)) * p.cols + @as(usize, @intCast(col))] == 0) {
                    p.utah(row, col, pos);
                    pos += 1;
                }
                row -= 2;
                col += 2;
                if (!(row >= 0 and col < nc)) break;
            }
            row += 1;
            col += 3;
            while (true) {
                if (row >= 0 and row < nr and col >= 0 and col < nc and p.area[@as(usize, @intCast(row)) * p.cols + @as(usize, @intCast(col))] == 0) {
                    p.utah(row, col, pos);
                    pos += 1;
                }
                row += 2;
                col -= 2;
                if (!(row < nr and col >= 0)) break;
            }
            row += 3;
            col += 1;
            if (!(row < nr or col < nc)) break;
        }
        if (p.area[p.area.len - 1] == 0) {
            p.area[p.area.len - 1] = 2;
            p.area[p.area.len - 2 - p.cols] = 2;
            p.area[p.area.len - 2] = 1;
            p.area[p.area.len - 1 - p.cols] = 1;
        }
    }
};

// PDF417

const pdf_text_latch = 900;
const pdf_byte_latch = 901;
const pdf_byte_latch6 = 924;
const pdf_numeric_latch = 902;

const pdf_mixed = "0123456789&\r\t,:#-.$/+%*=^";
const pdf_punct = ";<>@[\\]_`~!\r\t,:\n-.$/\"|*()?{}'";

fn pdfIsText(c: u8) bool {
    return c == '\t' or c == '\n' or c == '\r' or (c >= 32 and c <= 126);
}

fn pdfDigitRun(data: []const u8, p: usize) usize {
    var i = p;
    while (i < data.len and std.ascii.isDigit(data[i])) i += 1;
    return i - p;
}

/// Characters from `p` for text compaction: up to a run of 13 digits or a
/// character text compaction lacks.
fn pdfTextRun(data: []const u8, p: usize) usize {
    var i = p;
    while (i < data.len) {
        const d = pdfDigitRun(data, i);
        if (d >= 13) break;
        if (d > 0) {
            i += d;
            continue;
        }
        if (!pdfIsText(data[i])) break;
        i += 1;
    }
    return i - p;
}

/// Bytes from `p` for byte compaction: up to a run of 13 digits or of 5
/// text characters.
fn pdfByteRun(data: []const u8, p: usize) usize {
    var i = p;
    while (i < data.len) {
        if (pdfDigitRun(data, i) >= 13) break;
        if (i > p and pdfTextRun(data, i) >= 5) break;
        i += 1;
    }
    return @max(1, i - p);
}

const PdfSub = enum { alpha, lower, mixed, punct };

fn pdfText(a: Allocator, out: *std.ArrayList(u16), s: []const u8, sub0: PdfSub) Error!PdfSub {
    var vals: std.ArrayList(u8) = .empty;
    var sub = sub0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const upper = c == ' ' or std.ascii.isUpper(c);
        const lower = c == ' ' or std.ascii.isLower(c);
        const mixed = c == ' ' or std.mem.indexOfScalar(u8, pdf_mixed, c) != null;
        const punct_i = std.mem.indexOfScalar(u8, pdf_punct, c);
        switch (sub) {
            .alpha => {
                if (upper) {
                    try vals.append(a, if (c == ' ') 26 else c - 'A');
                } else if (lower) {
                    try vals.append(a, 27);
                    sub = .lower;
                    continue;
                } else if (mixed) {
                    try vals.append(a, 28);
                    sub = .mixed;
                    continue;
                } else {
                    try vals.append(a, 29);
                    try vals.append(a, @intCast(punct_i.?));
                }
            },
            .lower => {
                if (lower) {
                    try vals.append(a, if (c == ' ') 26 else c - 'a');
                } else if (upper) {
                    try vals.append(a, 27);
                    try vals.append(a, c - 'A');
                } else if (mixed) {
                    try vals.append(a, 28);
                    sub = .mixed;
                    continue;
                } else {
                    try vals.append(a, 29);
                    try vals.append(a, @intCast(punct_i.?));
                }
            },
            .mixed => {
                if (mixed) {
                    try vals.append(a, if (c == ' ') 26 else @intCast(std.mem.indexOfScalar(u8, pdf_mixed, c).?));
                } else if (upper) {
                    try vals.append(a, 28);
                    sub = .alpha;
                    continue;
                } else if (lower) {
                    try vals.append(a, 27);
                    sub = .lower;
                    continue;
                } else if (i + 1 < s.len and std.mem.indexOfScalar(u8, pdf_punct, s[i + 1]) != null) {
                    try vals.append(a, 25);
                    sub = .punct;
                    continue;
                } else {
                    try vals.append(a, 29);
                    try vals.append(a, @intCast(punct_i.?));
                }
            },
            .punct => {
                if (punct_i) |pi| {
                    try vals.append(a, @intCast(pi));
                } else {
                    try vals.append(a, 29);
                    sub = .alpha;
                    continue;
                }
            },
        }
        i += 1;
    }
    if (vals.items.len % 2 == 1) try vals.append(a, 29);
    var k: usize = 0;
    while (k < vals.items.len) : (k += 2) try out.append(a, @as(u16, vals.items[k]) * 30 + vals.items[k + 1]);
    return sub;
}

fn pdfBytes(a: Allocator, out: *std.ArrayList(u16), s: []const u8) Error!void {
    try out.append(a, if (s.len % 6 == 0) pdf_byte_latch6 else pdf_byte_latch);
    var i: usize = 0;
    while (s.len - i >= 6) : (i += 6) {
        var t: u64 = 0;
        for (s[i .. i + 6]) |c| t = t << 8 | c;
        var g: [5]u16 = undefined;
        for (0..5) |k| {
            g[4 - k] = @intCast(t % 900);
            t /= 900;
        }
        try out.appendSlice(a, &g);
    }
    for (s[i..]) |c| try out.append(a, c);
}

fn pdfNumeric(a: Allocator, out: *std.ArrayList(u16), s: []const u8) Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const n = @min(44, s.len - i);
        // "1" and the digits, in base 900 by long division.
        var num: [45]u8 = undefined;
        num[0] = 1;
        for (s[i .. i + n], 1..) |c, k| num[k] = c - '0';
        var digits = num[0 .. n + 1];
        var groups: [16]u16 = undefined;
        var ng: usize = 0;
        while (digits.len > 0) {
            var rem: u32 = 0;
            var q: [45]u8 = undefined;
            var qn: usize = 0;
            for (digits) |d| {
                const cur = rem * 10 + d;
                const qd: u8 = @intCast(cur / 900);
                rem = cur % 900;
                if (qn > 0 or qd != 0) {
                    q[qn] = qd;
                    qn += 1;
                }
            }
            groups[ng] = @intCast(rem);
            ng += 1;
            @memcpy(num[0..qn], q[0..qn]);
            digits = num[0..qn];
        }
        while (ng > 0) {
            ng -= 1;
            try out.append(a, groups[ng]);
        }
        i += n;
    }
}

/// The codewords of the data: text compaction to start with, numeric
/// compaction for 13 digits or more, byte compaction for other bytes.
fn pdfCodewords(a: Allocator, data: []const u8) Error![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    var mode: enum { text, byte, numeric } = .text;
    var sub: PdfSub = .alpha;
    var p: usize = 0;
    while (p < data.len) {
        const d = pdfDigitRun(data, p);
        if (d >= 13) {
            try out.append(a, pdf_numeric_latch);
            mode = .numeric;
            sub = .alpha;
            try pdfNumeric(a, &out, data[p .. p + d]);
            p += d;
            continue;
        }
        const t = pdfTextRun(data, p);
        if (t >= 5 or (t > 0 and t == data.len - p) or (t > 0 and mode == .text)) {
            if (mode != .text) {
                try out.append(a, pdf_text_latch);
                mode = .text;
                sub = .alpha;
            }
            sub = try pdfText(a, &out, data[p .. p + t], sub);
            p += t;
            continue;
        }
        const b = pdfByteRun(data, p);
        try pdfBytes(a, &out, data[p .. p + b]);
        mode = .byte;
        sub = .alpha;
        p += b;
    }
    return out.items;
}

/// Reed-Solomon check codewords over GF(929), generator roots 3^1..3^k.
fn pdfEcc(a: Allocator, data: []const u16, k: usize) Error![]u16 {
    const g = try a.alloc(u32, k + 1);
    @memset(g, 0);
    g[0] = 1;
    var root: u32 = 1;
    for (1..k + 1) |i| {
        root = root * 3 % 929;
        // g *= (x - root), coefficients low order first.
        var j = i;
        while (j > 0) : (j -= 1) g[j] = (g[j - 1] + 929 - g[j] * root % 929) % 929;
        g[0] = (929 - g[0] * root % 929) % 929;
    }
    const ec = try a.alloc(u32, k);
    @memset(ec, 0);
    for (data) |d| {
        const t1 = (d + ec[k - 1]) % 929;
        var j = k - 1;
        while (j > 0) : (j -= 1) ec[j] = (ec[j - 1] + 929 - t1 * g[j] % 929) % 929;
        ec[0] = (929 - t1 * g[0] % 929) % 929;
    }
    const out = try a.alloc(u16, k);
    for (0..k) |j| out[j] = @intCast((929 - ec[k - 1 - j]) % 929);
    return out;
}

/// `macro`: a Macro PDF417 symbol, the only segment of its file (segment
/// index 0, a file ID from the data, the last-segment terminator).
fn pdf417(a: Allocator, data: []const u8, opts: Options, macro: bool) Error!Matrix {
    if (data.len > 2710) return error.TooLong;
    var cws = try pdfCodewords(a, data);
    if (macro) {
        const h = std.hash.Fnv1a_32.hash(data);
        const block = [_]u16{ 928, 111, 100, @intCast(h % 900), @intCast(h / 900 % 900), 922 };
        cws = try std.mem.concat(a, u16, &.{ cws, &block });
    }
    const n = cws.len + 1; // and the length descriptor
    const level: u5 = if (opts.ec_level) |l| @intCast(@min(l, 8)) else if (n <= 40) 2 else if (n <= 160) 3 else if (n <= 320) 4 else 5;
    const k = @as(usize, 2) << level;
    const total = n + k;
    if (total > 928) return error.TooLong;
    // Rows and columns as asked when the data fits them, else the rows
    // to columns asked, else a symbol about three times as wide as high
    // (rows three modules high).
    const fits = struct {
        fn f(r: usize, c: usize, t: usize) bool {
            return r >= 3 and r <= 90 and c >= 1 and c <= 30 and r * c >= t and r * c <= 928;
        }
    }.f;
    const want_c: usize = @min(opts.data_columns orelse 0, 31);
    const want_r: usize = @min(opts.data_rows orelse 0, 91);
    var cols: usize = 0;
    var rows: usize = 0;
    if (fits(want_r, want_c, total)) {
        rows = want_r;
        cols = want_c;
    } else if (want_c > 0 and fits(@max(3, (total + want_c - 1) / want_c), want_c, total)) {
        cols = want_c;
        rows = @max(3, (total + cols - 1) / cols);
    } else if (want_r >= 3 and want_r <= 90 and fits(want_r, (total + want_r - 1) / want_r, total)) {
        rows = want_r;
        cols = (total + rows - 1) / rows;
    } else {
        var best: f64 = std.math.inf(f64);
        for (1..31) |c| {
            const r = @max(3, (total + c - 1) / c);
            if (!fits(r, c, total)) continue;
            const rf: f64 = @floatFromInt(r);
            const cf: f64 = @floatFromInt(c);
            const score = if (opts.row_column_ratio) |q|
                @abs(rf / cf - q)
            else
                @abs((17 * cf + 69) / (rf * 3) - 3);
            if (score < best) {
                best = score;
                cols = c;
                rows = r;
            }
        }
    }
    if (cols == 0) return error.TooLong;
    // Length descriptor, data, pad codewords, check codewords.
    const all = try a.alloc(u16, rows * cols);
    const nd = rows * cols - k;
    all[0] = @intCast(nd);
    @memcpy(all[1..n], cws);
    @memset(all[n..nd], 900);
    @memcpy(all[nd..], try pdfEcc(a, all[0..nd], k));
    const width: usize = if (opts.truncate) 35 + 17 * cols else 69 + 17 * cols;
    var g = try Grid.init(a, width, rows);
    for (0..rows) |r| {
        var x: usize = 0;
        const put = struct {
            fn f(gr: *Grid, xx: *usize, y: usize, bits: u32, len: u5) void {
                var i: u5 = len;
                while (i > 0) {
                    i -= 1;
                    gr.set(xx.*, y, (bits >> i) & 1 == 1);
                    xx.* += 1;
                }
            }
        }.f;
        const cluster = r % 3;
        const base: usize = 30 * (r / 3);
        const lr = (rows - 1) / 3;
        const ecl = @as(usize, level) * 3 + (rows - 1) % 3;
        const left = base + switch (cluster) {
            0 => lr,
            1 => ecl,
            else => cols - 1,
        };
        const right = base + switch (cluster) {
            0 => cols - 1,
            1 => lr,
            else => ecl,
        };
        const pat = struct {
            fn f(cl: usize, cw: usize) u32 {
                return 0x10000 | @as(u32, pdf417_patterns[cl][cw]);
            }
        }.f;
        put(&g, &x, r, 0b11111111010101000, 17);
        put(&g, &x, r, pat(cluster, left), 17);
        for (0..cols) |c| put(&g, &x, r, pat(cluster, all[r * cols + c]), 17);
        if (opts.truncate) {
            put(&g, &x, r, 1, 1);
        } else {
            put(&g, &x, r, pat(cluster, right), 17);
            put(&g, &x, r, 0b111111101000101001, 18);
        }
    }
    var m = g.matrix(2);
    m.row_height = 3;
    return m;
}

/// PDF417 codeword patterns (ISO/IEC 15438 tables): per cluster 0, 3 and 6,
/// the 17 modules of each codeword, bar first; bit 16 (always a bar) left out.
const pdf417_patterns = [3][929]u16{
    .{
        0xd5c0, 0xeaf0, 0xf57c, 0xd4e0, 0xea78, 0xf53e, 0xa8c0, 0xd470, 0xa860, 0x5040, 0xa830, 0x5020,
        0xadc0, 0xd6f0, 0xeb7c, 0xace0, 0xd678, 0xeb3e, 0x58c0, 0xac70, 0x5860, 0x5dc0, 0xaef0, 0xd77c,
        0x5ce0, 0xae78, 0xd73e, 0x5c70, 0xae3c, 0x5ef0, 0xaf7c, 0x5e78, 0xaf3e, 0x5f7c, 0xf5fa, 0xd2e0,
        0xe978, 0xf4be, 0xa4c0, 0xd270, 0xe93c, 0xa460, 0xd238, 0x4840, 0xa430, 0xd21c, 0x4820, 0xa418,
        0x4810, 0xa6e0, 0xd378, 0xe9be, 0x4cc0, 0xa670, 0xd33c, 0x4c60, 0xa638, 0xd31e, 0x4c30, 0xa61c,
        0x4ee0, 0xa778, 0xd3be, 0x4e70, 0xa73c, 0x4e38, 0xa71e, 0x4f78, 0xa7be, 0x4f3c, 0x4f1e, 0xa2c0,
        0xd170, 0xe8bc, 0xa260, 0xd138, 0xe89e, 0x4440, 0xa230, 0xd11c, 0x4420, 0xa218, 0x4410, 0x4408,
        0x46c0, 0xa370, 0xd1bc, 0x4660, 0xa338, 0xd19e, 0x4630, 0xa31c, 0x4618, 0x460c, 0x4770, 0xa3bc,
        0x4738, 0xa39e, 0x471c, 0x47bc, 0xa160, 0xd0b8, 0xe85e, 0x4240, 0xa130, 0xd09c, 0x4220, 0xa118,
        0xd08e, 0x4210, 0xa10c, 0x4208, 0xa106, 0x4360, 0xa1b8, 0xd0de, 0x4330, 0xa19c, 0x4318, 0xa18e,
        0x430c, 0x4306, 0xa1de, 0x438e, 0x4140, 0xa0b0, 0xd05c, 0x4120, 0xa098, 0xd04e, 0x4110, 0xa08c,
        0x4108, 0xa086, 0x4104, 0x41b0, 0x4198, 0x418c, 0x40a0, 0xd02e, 0xa04c, 0xa046, 0x4082, 0xcae0,
        0xe578, 0xf2be, 0x94c0, 0xca70, 0xe53c, 0x9460, 0xca38, 0xe51e, 0x2840, 0x9430, 0x2820, 0x96e0,
        0xcb78, 0xe5be, 0x2cc0, 0x9670, 0xcb3c, 0x2c60, 0x9638, 0x2c30, 0x2c18, 0x2ee0, 0x9778, 0xcbbe,
        0x2e70, 0x973c, 0x2e38, 0x2e1c, 0x2f78, 0x97be, 0x2f3c, 0x2fbe, 0xdac0, 0xed70, 0xf6bc, 0xda60,
        0xed38, 0xf69e, 0xb440, 0xda30, 0xed1c, 0xb420, 0xda18, 0xed0e, 0xb410, 0xda0c, 0x92c0, 0xc970,
        0xe4bc, 0xb6c0, 0x9260, 0xc938, 0xe49e, 0xb660, 0xdb38, 0xed9e, 0x6c40, 0x2420, 0x9218, 0xc90e,
        0x6c20, 0xb618, 0x6c10, 0x26c0, 0x9370, 0xc9bc, 0x6ec0, 0x2660, 0x9338, 0xc99e, 0x6e60, 0xb738,
        0xdb9e, 0x6e30, 0x2618, 0x6e18, 0x2770, 0x93bc, 0x6f70, 0x2738, 0x939e, 0x6f38, 0xb79e, 0x6f1c,
        0x27bc, 0x6fbc, 0x279e, 0x6f9e, 0xd960, 0xecb8, 0xf65e, 0xb240, 0xd930, 0xec9c, 0xb220, 0xd918,
        0xec8e, 0xb210, 0xd90c, 0xb208, 0xb204, 0x9160, 0xc8b8, 0xe45e, 0xb360, 0x9130, 0xc89c, 0x6640,
        0x2220, 0xd99c, 0xc88e, 0x6620, 0x2210, 0x910c, 0x6610, 0xb30c, 0x9106, 0x2204, 0x2360, 0x91b8,
        0xc8de, 0x6760, 0x2330, 0x919c, 0x6730, 0xb39c, 0x918e, 0x6718, 0x230c, 0x2306, 0x23b8, 0x91de,
        0x67b8, 0x239c, 0x679c, 0x238e, 0x678e, 0x67de, 0xb140, 0xd8b0, 0xec5c, 0xb120, 0xd898, 0xec4e,
        0xb110, 0xd88c, 0xb108, 0xd886, 0xb104, 0xb102, 0x2140, 0x90b0, 0xc85c, 0x6340, 0x2120, 0x9098,
        0xc84e, 0x6320, 0xb198, 0xd8ce, 0x6310, 0x2108, 0x9086, 0x6308, 0xb186, 0x6304, 0x21b0, 0x90dc,
        0x63b0, 0x2198, 0x90ce, 0x6398, 0xb1ce, 0x638c, 0x2186, 0x6386, 0x63dc, 0x63ce, 0xb0a0, 0xd858,
        0xec2e, 0xb090, 0xd84c, 0xb088, 0xd846, 0xb084, 0xb082, 0x20a0, 0x9058, 0xc82e, 0x61a0, 0x2090,
        0x904c, 0x6190, 0xb0cc, 0x9046, 0x6188, 0x2084, 0x6184, 0x2082, 0x20d8, 0x61d8, 0x61cc, 0x61c6,
        0xd82c, 0xd826, 0xb042, 0x902c, 0x2048, 0x60c8, 0x60c4, 0x60c2, 0x8ac0, 0xc570, 0xe2bc, 0x8a60,
        0xc538, 0x1440, 0x8a30, 0xc51c, 0x1420, 0x8a18, 0x1410, 0x1408, 0x16c0, 0x8b70, 0xc5bc, 0x1660,
        0x8b38, 0xc59e, 0x1630, 0x8b1c, 0x1618, 0x160c, 0x1770, 0x8bbc, 0x1738, 0x8b9e, 0x171c, 0x17bc,
        0x179e, 0xcd60, 0xe6b8, 0xf35e, 0x9a40, 0xcd30, 0xe69c, 0x9a20, 0xcd18, 0xe68e, 0x9a10, 0xcd0c,
        0x9a08, 0xcd06, 0x8960, 0xc4b8, 0xe25e, 0x9b60, 0x8930, 0xc49c, 0x3640, 0x1220, 0xcd9c, 0xc48e,
        0x3620, 0x9b18, 0x890c, 0x3610, 0x1208, 0x3608, 0x1360, 0x89b8, 0xc4de, 0x3760, 0x1330, 0xcdde,
        0x3730, 0x9b9c, 0x898e, 0x3718, 0x130c, 0x370c, 0x13b8, 0x89de, 0x37b8, 0x139c, 0x379c, 0x138e,
        0x13de, 0x37de, 0xdd40, 0xeeb0, 0xf75c, 0xdd20, 0xee98, 0xf74e, 0xdd10, 0xee8c, 0xdd08, 0xee86,
        0xdd04, 0x9940, 0xccb0, 0xe65c, 0xbb40, 0x9920, 0xeedc, 0xe64e, 0xbb20, 0xdd98, 0xeece, 0xbb10,
        0x9908, 0xcc86, 0xbb08, 0xdd86, 0x9902, 0x1140, 0x88b0, 0xc45c, 0x3340, 0x1120, 0x8898, 0xc44e,
        0x7740, 0x3320, 0x9998, 0xccce, 0x7720, 0xbb98, 0xddce, 0x8886, 0x7710, 0x3308, 0x9986, 0x7708,
        0x1102, 0x11b0, 0x88dc, 0x33b0, 0x1198, 0x88ce, 0x77b0, 0x3398, 0x99ce, 0x7798, 0xbbce, 0x1186,
        0x3386, 0x11dc, 0x33dc, 0x11ce, 0x77dc, 0x33ce, 0xdca0, 0xee58, 0xf72e, 0xdc90, 0xee4c, 0xdc88,
        0xee46, 0xdc84, 0xdc82, 0x98a0, 0xcc58, 0xe62e, 0xb9a0, 0x9890, 0xee6e, 0xb990, 0xdccc, 0xcc46,
        0xb988, 0x9884, 0xb984, 0x9882, 0xb982, 0x10a0, 0x8858, 0xc42e, 0x31a0, 0x1090, 0x884c, 0x73a0,
        0x3190, 0x98cc, 0x8846, 0x7390, 0xb9cc, 0x1084, 0x7388, 0x3184, 0x1082, 0x3182, 0x10d8, 0x886e,
        0x31d8, 0x10cc, 0x73d8, 0x31cc, 0x10c6, 0x73cc, 0x31c6, 0x10ee, 0x73ee, 0xdc50, 0xee2c, 0xdc48,
        0xee26, 0xdc44, 0xdc42, 0x9850, 0xcc2c, 0xb8d0, 0x9848, 0xcc26, 0xb8c8, 0xdc66, 0xb8c4, 0x9842,
        0xb8c2, 0x1050, 0x882c, 0x30d0, 0x1048, 0x8826, 0x71d0, 0x30c8, 0x9866, 0x71c8, 0xb8e6, 0x1042,
        0x71c4, 0x30c2, 0x71c2, 0x30ec, 0x71ec, 0x71e6, 0xee16, 0xdc22, 0xcc16, 0x9824, 0x9822, 0x1028,
        0x3068, 0x70e8, 0x1022, 0x3062, 0x8560, 0x0a40, 0x8530, 0x0a20, 0x8518, 0xc28e, 0x0a10, 0x850c,
        0x0a08, 0x8506, 0x0b60, 0x85b8, 0xc2de, 0x0b30, 0x859c, 0x0b18, 0x858e, 0x0b0c, 0x0b06, 0x0bb8,
        0x85de, 0x0b9c, 0x0b8e, 0x0bde, 0x8d40, 0xc6b0, 0xe35c, 0x8d20, 0xc698, 0x8d10, 0xc68c, 0x8d08,
        0xc686, 0x8d04, 0x0940, 0x84b0, 0xc25c, 0x1b40, 0x0920, 0xc6dc, 0xc24e, 0x1b20, 0x8d98, 0xc6ce,
        0x1b10, 0x0908, 0x8486, 0x1b08, 0x8d86, 0x0902, 0x09b0, 0x84dc, 0x1bb0, 0x0998, 0x84ce, 0x1b98,
        0x8dce, 0x1b8c, 0x0986, 0x09dc, 0x1bdc, 0x09ce, 0x1bce, 0xcea0, 0xe758, 0xf3ae, 0xce90, 0xe74c,
        0xce88, 0xe746, 0xce84, 0xce82, 0x8ca0, 0xc658, 0x9da0, 0x8c90, 0xc64c, 0x9d90, 0xcecc, 0xc646,
        0x9d88, 0x8c84, 0x9d84, 0x8c82, 0x9d82, 0x08a0, 0x8458, 0x19a0, 0x0890, 0xc66e, 0x3ba0, 0x1990,
        0x8ccc, 0x8446, 0x3b90, 0x9dcc, 0x0884, 0x3b88, 0x1984, 0x0882, 0x1982, 0x08d8, 0x846e, 0x19d8,
        0x08cc, 0x3bd8, 0x19cc, 0x08c6, 0x3bcc, 0x19c6, 0x08ee, 0x19ee, 0x3bee, 0xef50, 0xf7ac, 0xef48,
        0xf7a6, 0xef44, 0xef42, 0xce50, 0xe72c, 0xded0, 0xef6c, 0xe726, 0xdec8, 0xef66, 0xdec4, 0xce42,
        0xdec2, 0x8c50, 0xc62c, 0x9cd0, 0x8c48, 0xc626, 0xbdd0, 0x9cc8, 0xce66, 0xbdc8, 0xdee6, 0x8c42,
        0xbdc4, 0x9cc2, 0xbdc2, 0x0850, 0x842c, 0x18d0, 0x0848, 0x8426, 0x39d0, 0x18c8, 0x8c66, 0x7bd0,
        0x39c8, 0x9ce6, 0x0842, 0x7bc8, 0xbde6, 0x18c2, 0x7bc4, 0x086c, 0x18ec, 0x0866, 0x39ec, 0x18e6,
        0x7bec, 0x39e6, 0x7be6, 0xef28, 0xf796, 0xef24, 0xef22, 0xce28, 0xe716, 0xde68, 0xef36, 0xde64,
        0xce22, 0xde62, 0x8c28, 0xc616, 0x9c68, 0x8c24, 0xbce8, 0x9c64, 0x8c22, 0xbce4, 0x9c62, 0xbce2,
        0x0828, 0x8416, 0x1868, 0x8c36, 0x38e8, 0x1864, 0x0822, 0x79e8, 0x38e4, 0x1862, 0x79e4, 0x38e2,
        0x79e2, 0x1876, 0x79f6, 0xef12, 0xde34, 0xde32, 0x9c34, 0xbc74, 0xbc72, 0x1834, 0x3874, 0x78f4,
        0x78f2, 0x0540, 0x0520, 0x8298, 0x0510, 0x0508, 0x0504, 0x05b0, 0x0598, 0x058c, 0x0586, 0x05dc,
        0x05ce, 0x86a0, 0x8690, 0xc34c, 0x8688, 0xc346, 0x8684, 0x8682, 0x04a0, 0x8258, 0x0da0, 0x86d8,
        0x824c, 0x0d90, 0x86cc, 0x0d88, 0x86c6, 0x0d84, 0x0482, 0x0d82, 0x04d8, 0x826e, 0x0dd8, 0x86ee,
        0x0dcc, 0x04c6, 0x0dc6, 0x04ee, 0x0dee, 0xc750, 0xc748, 0xc744, 0xc742, 0x8650, 0x8ed0, 0xc76c,
        0xc326, 0x8ec8, 0xc766, 0x8ec4, 0x8642, 0x8ec2, 0x0450, 0x0cd0, 0x0448, 0x8226, 0x1dd0, 0x0cc8,
        0x0444, 0x1dc8, 0x0cc4, 0x0442, 0x1dc4, 0x0cc2, 0x046c, 0x0cec, 0x0466, 0x1dec, 0x0ce6, 0x1de6,
        0xe7a8, 0xe7a4, 0xe7a2, 0xc728, 0xcf68, 0xe7b6, 0xcf64, 0xc722, 0xcf62, 0x8628, 0xc316, 0x8e68,
        0xc736, 0x9ee8, 0x8e64, 0x8622, 0x9ee4, 0x8e62, 0x9ee2, 0x0428, 0x8216, 0x0c68, 0x8636, 0x1ce8,
        0x0c64, 0x0422, 0x3de8, 0x1ce4, 0x0c62, 0x3de4, 0x1ce2, 0x0436, 0x0c76, 0x1cf6, 0x3df6, 0xf7d4,
        0xf7d2, 0xe794, 0xefb4, 0xe792, 0xefb2, 0xc714, 0xcf34, 0xc712, 0xdf74, 0xcf32, 0xdf72, 0x8614,
        0x8e34, 0x8612, 0x9e74, 0x8e32, 0xbef4,
    },
    .{
        0xf560, 0xfab8, 0xea40, 0xf530, 0xfa9c, 0xea20, 0xf518, 0xfa8e, 0xea10, 0xf50c, 0xea08, 0xf506,
        0xea04, 0xeb60, 0xf5b8, 0xfade, 0xd640, 0xeb30, 0xf59c, 0xd620, 0xeb18, 0xf58e, 0xd610, 0xeb0c,
        0xd608, 0xeb06, 0xd604, 0xd760, 0xebb8, 0xf5de, 0xae40, 0xd730, 0xeb9c, 0xae20, 0xd718, 0xeb8e,
        0xae10, 0xd70c, 0xae08, 0xd706, 0xae04, 0xaf60, 0xd7b8, 0xebde, 0x5e40, 0xaf30, 0xd79c, 0x5e20,
        0xaf18, 0xd78e, 0x5e10, 0xaf0c, 0x5e08, 0xaf06, 0x5f60, 0xafb8, 0xd7de, 0x5f30, 0xaf9c, 0x5f18,
        0xaf8e, 0x5f0c, 0x5fb8, 0xafde, 0x5f9c, 0x5f8e, 0xe940, 0xf4b0, 0xfa5c, 0xe920, 0xf498, 0xfa4e,
        0xe910, 0xf48c, 0xe908, 0xf486, 0xe904, 0xe902, 0xd340, 0xe9b0, 0xf4dc, 0xd320, 0xe998, 0xf4ce,
        0xd310, 0xe98c, 0xd308, 0xe986, 0xd304, 0xd302, 0xa740, 0xd3b0, 0xe9dc, 0xa720, 0xd398, 0xe9ce,
        0xa710, 0xd38c, 0xa708, 0xd386, 0xa704, 0xa702, 0x4f40, 0xa7b0, 0xd3dc, 0x4f20, 0xa798, 0xd3ce,
        0x4f10, 0xa78c, 0x4f08, 0xa786, 0x4f04, 0x4fb0, 0xa7dc, 0x4f98, 0xa7ce, 0x4f8c, 0x4f86, 0x4fdc,
        0x4fce, 0xe8a0, 0xf458, 0xfa2e, 0xe890, 0xf44c, 0xe888, 0xf446, 0xe884, 0xe882, 0xd1a0, 0xe8d8,
        0xf46e, 0xd190, 0xe8cc, 0xd188, 0xe8c6, 0xd184, 0xd182, 0xa3a0, 0xd1d8, 0xe8ee, 0xa390, 0xd1cc,
        0xa388, 0xd1c6, 0xa384, 0xa382, 0x47a0, 0xa3d8, 0xd1ee, 0x4790, 0xa3cc, 0x4788, 0xa3c6, 0x4784,
        0x4782, 0x47d8, 0xa3ee, 0x47cc, 0x47c6, 0x47ee, 0xe850, 0xf42c, 0xe848, 0xf426, 0xe844, 0xe842,
        0xd0d0, 0xe86c, 0xd0c8, 0xe866, 0xd0c4, 0xd0c2, 0xa1d0, 0xd0ec, 0xa1c8, 0xd0e6, 0xa1c4, 0xa1c2,
        0x43d0, 0xa1ec, 0x43c8, 0xa1e6, 0x43c4, 0x43c2, 0x43ec, 0x43e6, 0xe828, 0xf416, 0xe824, 0xe822,
        0xd068, 0xe836, 0xd064, 0xd062, 0xa0e8, 0xd076, 0xa0e4, 0xa0e2, 0x41e8, 0xa0f6, 0x41e4, 0x41e2,
        0xe814, 0xe812, 0xd034, 0xd032, 0xa074, 0xa072, 0xe540, 0xf2b0, 0xf95c, 0xe520, 0xf298, 0xf94e,
        0xe510, 0xf28c, 0xe508, 0xf286, 0xe504, 0xe502, 0xcb40, 0xe5b0, 0xf2dc, 0xcb20, 0xe598, 0xf2ce,
        0xcb10, 0xe58c, 0xcb08, 0xe586, 0xcb04, 0xcb02, 0x9740, 0xcbb0, 0xe5dc, 0x9720, 0xcb98, 0xe5ce,
        0x9710, 0xcb8c, 0x9708, 0xcb86, 0x9704, 0x9702, 0x2f40, 0x97b0, 0xcbdc, 0x2f20, 0x9798, 0xcbce,
        0x2f10, 0x978c, 0x2f08, 0x9786, 0x2f04, 0x2fb0, 0x97dc, 0x2f98, 0x97ce, 0x2f8c, 0x2f86, 0x2fdc,
        0x2fce, 0xf6a0, 0xfb58, 0x6bf0, 0xf690, 0xfb4c, 0x69f8, 0xf688, 0xfb46, 0x68fc, 0xf684, 0xf682,
        0xe4a0, 0xf258, 0xf92e, 0xeda0, 0xe490, 0xfb6e, 0xed90, 0xf6cc, 0xf246, 0xed88, 0xe484, 0xed84,
        0xe482, 0xed82, 0xc9a0, 0xe4d8, 0xf26e, 0xdba0, 0xc990, 0xe4cc, 0xdb90, 0xedcc, 0xe4c6, 0xdb88,
        0xc984, 0xdb84, 0xc982, 0xdb82, 0x93a0, 0xc9d8, 0xe4ee, 0xb7a0, 0x9390, 0xc9cc, 0xb790, 0xdbcc,
        0xc9c6, 0xb788, 0x9384, 0xb784, 0x9382, 0xb782, 0x27a0, 0x93d8, 0xc9ee, 0x6fa0, 0x2790, 0x93cc,
        0x6f90, 0xb7cc, 0x93c6, 0x6f88, 0x2784, 0x6f84, 0x2782, 0x27d8, 0x93ee, 0x6fd8, 0x27cc, 0x6fcc,
        0x27c6, 0x6fc6, 0x27ee, 0xf650, 0xfb2c, 0x65f8, 0xf648, 0xfb26, 0x64fc, 0xf644, 0x647e, 0xf642,
        0xe450, 0xf22c, 0xecd0, 0xe448, 0xf226, 0xecc8, 0xf666, 0xecc4, 0xe442, 0xecc2, 0xc8d0, 0xe46c,
        0xd9d0, 0xc8c8, 0xe466, 0xd9c8, 0xece6, 0xd9c4, 0xc8c2, 0xd9c2, 0x91d0, 0xc8ec, 0xb3d0, 0x91c8,
        0xc8e6, 0xb3c8, 0xd9e6, 0xb3c4, 0x91c2, 0xb3c2, 0x23d0, 0x91ec, 0x67d0, 0x23c8, 0x91e6, 0x67c8,
        0xb3e6, 0x67c4, 0x23c2, 0x67c2, 0x23ec, 0x67ec, 0x23e6, 0x67e6, 0xf628, 0xfb16, 0x62fc, 0xf624,
        0x627e, 0xf622, 0xe428, 0xf216, 0xec68, 0xf636, 0xec64, 0xe422, 0xec62, 0xc868, 0xe436, 0xd8e8,
        0xc864, 0xd8e4, 0xc862, 0xd8e2, 0x90e8, 0xc876, 0xb1e8, 0xd8f6, 0xb1e4, 0x90e2, 0xb1e2, 0x21e8,
        0x90f6, 0x63e8, 0x21e4, 0x63e4, 0x21e2, 0x63e2, 0x21f6, 0x63f6, 0xf614, 0x617e, 0xf612, 0xe414,
        0xec34, 0xe412, 0xec32, 0xc834, 0xd874, 0xc832, 0xd872, 0x9074, 0xb0f4, 0x9072, 0xb0f2, 0x20f4,
        0x61f4, 0x20f2, 0x61f2, 0xf60a, 0xe40a, 0xec1a, 0xc81a, 0xd83a, 0x903a, 0xb07a, 0xe2a0, 0xf158,
        0xf8ae, 0xe290, 0xf14c, 0xe288, 0xf146, 0xe284, 0xe282, 0xc5a0, 0xe2d8, 0xf16e, 0xc590, 0xe2cc,
        0xc588, 0xe2c6, 0xc584, 0xc582, 0x8ba0, 0xc5d8, 0xe2ee, 0x8b90, 0xc5cc, 0x8b88, 0xc5c6, 0x8b84,
        0x8b82, 0x17a0, 0x8bd8, 0xc5ee, 0x1790, 0x8bcc, 0x1788, 0x8bc6, 0x1784, 0x1782, 0x17d8, 0x8bee,
        0x17cc, 0x17c6, 0x17ee, 0xf350, 0xf9ac, 0x35f8, 0xf348, 0xf9a6, 0x34fc, 0xf344, 0x347e, 0xf342,
        0xe250, 0xf12c, 0xe6d0, 0xe248, 0xf126, 0xe6c8, 0xf366, 0xe6c4, 0xe242, 0xe6c2, 0xc4d0, 0xe26c,
        0xcdd0, 0xc4c8, 0xe266, 0xcdc8, 0xe6e6, 0xcdc4, 0xc4c2, 0xcdc2, 0x89d0, 0xc4ec, 0x9bd0, 0x89c8,
        0xc4e6, 0x9bc8, 0xcde6, 0x9bc4, 0x89c2, 0x9bc2, 0x13d0, 0x89ec, 0x37d0, 0x13c8, 0x89e6, 0x37c8,
        0x9be6, 0x37c4, 0x13c2, 0x37c2, 0x13ec, 0x37ec, 0x13e6, 0x37e6, 0xfba8, 0x75f0, 0xbafc, 0xfba4,
        0x74f8, 0xba7e, 0xfba2, 0x747c, 0x743e, 0xf328, 0xf996, 0x32fc, 0xf768, 0xfbb6, 0x76fc, 0x327e,
        0xf764, 0xf322, 0x767e, 0xf762, 0xe228, 0xf116, 0xe668, 0xe224, 0xeee8, 0xf776, 0xe222, 0xeee4,
        0xe662, 0xeee2, 0xc468, 0xe236, 0xcce8, 0xc464, 0xdde8, 0xcce4, 0xc462, 0xdde4, 0xcce2, 0xdde2,
        0x88e8, 0xc476, 0x99e8, 0x88e4, 0xbbe8, 0x99e4, 0x88e2, 0xbbe4, 0x99e2, 0xbbe2, 0x11e8, 0x88f6,
        0x33e8, 0x11e4, 0x77e8, 0x33e4, 0x11e2, 0x77e4, 0x33e2, 0x77e2, 0x11f6, 0x33f6, 0xfb94, 0x72f8,
        0xb97e, 0xfb92, 0x727c, 0x723e, 0xf314, 0x317e, 0xf734, 0xf312, 0x737e, 0xf732, 0xe214, 0xe634,
        0xe212, 0xee74, 0xe632, 0xee72, 0xc434, 0xcc74, 0xc432, 0xdcf4, 0xcc72, 0xdcf2, 0x8874, 0x98f4,
        0x8872, 0xb9f4, 0x98f2, 0xb9f2, 0x10f4, 0x31f4, 0x10f2, 0x73f4, 0x31f2, 0x73f2, 0xfb8a, 0x717c,
        0x713e, 0xf30a, 0xf71a, 0xe20a, 0xe61a, 0xee3a, 0xc41a, 0xcc3a, 0xdc7a, 0x883a, 0x987a, 0xb8fa,
        0x107a, 0x30fa, 0x71fa, 0x70be, 0xe150, 0xf0ac, 0xe148, 0xf0a6, 0xe144, 0xe142, 0xc2d0, 0xe16c,
        0xc2c8, 0xe166, 0xc2c4, 0xc2c2, 0x85d0, 0xc2ec, 0x85c8, 0xc2e6, 0x85c4, 0x85c2, 0x0bd0, 0x85ec,
        0x0bc8, 0x85e6, 0x0bc4, 0x0bc2, 0x0bec, 0x0be6, 0xf1a8, 0xf8d6, 0x1afc, 0xf1a4, 0x1a7e, 0xf1a2,
        0xe128, 0xf096, 0xe368, 0xe124, 0xe364, 0xe122, 0xe362, 0xc268, 0xe136, 0xc6e8, 0xc264, 0xc6e4,
        0xc262, 0xc6e2, 0x84e8, 0xc276, 0x8de8, 0x84e4, 0x8de4, 0x84e2, 0x8de2, 0x09e8, 0x84f6, 0x1be8,
        0x09e4, 0x1be4, 0x09e2, 0x1be2, 0x09f6, 0x1bf6, 0xf9d4, 0x3af8, 0x9d7e, 0xf9d2, 0x3a7c, 0x3a3e,
        0xf194, 0x197e, 0xf3b4, 0xf192, 0x3b7e, 0xf3b2, 0xe114, 0xe334, 0xe112, 0xe774, 0xe332, 0xe772,
        0xc234, 0xc674, 0xc232, 0xcef4, 0xc672, 0xcef2, 0x8474, 0x8cf4, 0x8472, 0x9df4, 0x8cf2, 0x9df2,
        0x08f4, 0x19f4, 0x08f2, 0x3bf4, 0x19f2, 0x3bf2, 0x7af0, 0xbd7c, 0x7a78, 0xbd3e, 0x7a3c, 0x7a1e,
        0xf9ca, 0x397c, 0xfbda, 0x7b7c, 0x393e, 0x7b3e, 0xf18a, 0xf39a, 0xf7ba, 0xe10a, 0xe31a, 0xe73a,
        0xef7a, 0xc21a, 0xc63a, 0xce7a, 0xdefa, 0x843a, 0x8c7a, 0x9cfa, 0xbdfa, 0x087a, 0x18fa, 0x39fa,
        0x7978, 0xbcbe, 0x793c, 0x791e, 0x38be, 0x79be, 0x78bc, 0x789e, 0x785e, 0xe0a8, 0xe0a4, 0xe0a2,
        0xc168, 0xe0b6, 0xc164, 0xc162, 0x82e8, 0xc176, 0x82e4, 0x82e2, 0x05e8, 0x82f6, 0x05e4, 0x05e2,
        0x05f6, 0xf0d4, 0x0d7e, 0xf0d2, 0xe094, 0xe1b4, 0xe092, 0xe1b2, 0xc134, 0xc374, 0xc132, 0xc372,
        0x8274, 0x86f4, 0x8272, 0x86f2, 0x04f4, 0x0df4, 0x04f2, 0x0df2, 0xf8ea, 0x1d7c, 0x1d3e, 0xf0ca,
        0xf1da, 0xe08a, 0xe19a, 0xe3ba, 0xc11a, 0xc33a, 0xc77a, 0x823a, 0x867a, 0x8efa, 0x047a, 0x0cfa,
        0x1dfa, 0x3d78, 0x9ebe, 0x3d3c, 0x3d1e, 0x1cbe, 0x3dbe, 0x7d70, 0xbebc, 0x7d38, 0xbe9e, 0x7d1c,
        0x7d0e, 0x3cbc, 0x7dbc, 0x3c9e, 0x7d9e, 0x7cb8, 0xbe5e, 0x7c9c, 0x7c8e, 0x3c5e, 0x7cde, 0x7c5c,
        0x7c4e, 0x7c2e, 0xc0b4, 0xc0b2, 0x8174, 0x8172, 0x02f4, 0x02f2, 0xe0da, 0xc09a, 0xc1ba, 0x813a,
        0x837a, 0x027a, 0x06fa, 0x0ebe, 0x1ebc, 0x1e9e, 0x3eb8, 0x9f5e, 0x3e9c, 0x3e8e, 0x1e5e, 0x3ede,
        0x7eb0, 0xbf5c, 0x7e98, 0xbf4e, 0x7e8c, 0x7e86, 0x3e5c, 0x7edc, 0x3e4e, 0x7ece, 0x7e58, 0xbf2e,
        0x7e4c, 0x7e46, 0x3e2e, 0x7e6e, 0x7e2c, 0x7e26, 0x0f5e, 0x1f5c, 0x1f4e, 0x3f58, 0x9fae, 0x3f4c,
        0x3f46, 0x1f2e, 0x3f6e, 0x3f2c, 0x3f26,
    },
    .{
        0xabe0, 0xd5f8, 0x53c0, 0xa9f0, 0xd4fc, 0x51e0, 0xa8f8, 0xd47e, 0x50f0, 0xa87c, 0x5078, 0xfad0,
        0x5be0, 0xadf8, 0xfac8, 0x59f0, 0xacfc, 0xfac4, 0x58f8, 0xac7e, 0xfac2, 0x587c, 0xf5d0, 0xfaec,
        0x5df8, 0xf5c8, 0xfae6, 0x5cfc, 0xf5c4, 0x5c7e, 0xf5c2, 0xebd0, 0xf5ec, 0xebc8, 0xf5e6, 0xebc4,
        0xebc2, 0xd7d0, 0xebec, 0xd7c8, 0xebe6, 0xd7c4, 0xd7c2, 0xafd0, 0xd7ec, 0xafc8, 0xd7e6, 0xafc4,
        0x4bc0, 0xa5f0, 0xd2fc, 0x49e0, 0xa4f8, 0xd27e, 0x48f0, 0xa47c, 0x4878, 0xa43e, 0x483c, 0xfa68,
        0x4df0, 0xa6fc, 0xfa64, 0x4cf8, 0xa67e, 0xfa62, 0x4c7c, 0x4c3e, 0xf4e8, 0xfa76, 0x4efc, 0xf4e4,
        0x4e7e, 0xf4e2, 0xe9e8, 0xf4f6, 0xe9e4, 0xe9e2, 0xd3e8, 0xe9f6, 0xd3e4, 0xd3e2, 0xa7e8, 0xd3f6,
        0xa7e4, 0xa7e2, 0x45e0, 0xa2f8, 0xd17e, 0x44f0, 0xa27c, 0x4478, 0xa23e, 0x443c, 0x441e, 0xfa34,
        0x46f8, 0xa37e, 0xfa32, 0x467c, 0x463e, 0xf474, 0x477e, 0xf472, 0xe8f4, 0xe8f2, 0xd1f4, 0xd1f2,
        0xa3f4, 0xa3f2, 0x42f0, 0xa17c, 0x4278, 0xa13e, 0x423c, 0x421e, 0xfa1a, 0x437c, 0x433e, 0xf43a,
        0xe87a, 0xd0fa, 0x4178, 0xa0be, 0x413c, 0x411e, 0x41be, 0x40bc, 0x409e, 0x2bc0, 0x95f0, 0xcafc,
        0x29e0, 0x94f8, 0xca7e, 0x28f0, 0x947c, 0x2878, 0x943e, 0x283c, 0xf968, 0x2df0, 0x96fc, 0xf964,
        0x2cf8, 0x967e, 0xf962, 0x2c7c, 0x2c3e, 0xf2e8, 0xf976, 0x2efc, 0xf2e4, 0x2e7e, 0xf2e2, 0xe5e8,
        0xf2f6, 0xe5e4, 0xe5e2, 0xcbe8, 0xe5f6, 0xcbe4, 0xcbe2, 0x97e8, 0xcbf6, 0x97e4, 0x97e2, 0xb5e0,
        0xdaf8, 0xed7e, 0x69c0, 0xb4f0, 0xda7c, 0x68e0, 0xb478, 0xda3e, 0x6870, 0xb43c, 0x6838, 0xb41e,
        0x681c, 0x25e0, 0x92f8, 0xc97e, 0x6de0, 0x24f0, 0x927c, 0x6cf0, 0xb67c, 0x923e, 0x6c78, 0x243c,
        0x6c3c, 0x241e, 0x6c1e, 0xf934, 0x26f8, 0x937e, 0xfb74, 0xf932, 0x6ef8, 0x267c, 0xfb72, 0x6e7c,
        0x263e, 0x6e3e, 0xf274, 0x277e, 0xf6f4, 0xf272, 0x6f7e, 0xf6f2, 0xe4f4, 0xedf4, 0xe4f2, 0xedf2,
        0xc9f4, 0xdbf4, 0xc9f2, 0xdbf2, 0x93f4, 0x93f2, 0x65c0, 0xb2f0, 0xd97c, 0x64e0, 0xb278, 0xd93e,
        0x6470, 0xb23c, 0x6438, 0xb21e, 0x641c, 0x640e, 0x22f0, 0x917c, 0x66f0, 0x2278, 0x913e, 0x6678,
        0xb33e, 0x663c, 0x221e, 0x661e, 0xf91a, 0x237c, 0xfb3a, 0x677c, 0x233e, 0x673e, 0xf23a, 0xf67a,
        0xe47a, 0xecfa, 0xc8fa, 0xd9fa, 0x91fa, 0x62e0, 0xb178, 0xd8be, 0x6270, 0xb13c, 0x6238, 0xb11e,
        0x621c, 0x620e, 0x2178, 0x90be, 0x6378, 0x213c, 0x633c, 0x211e, 0x631e, 0x21be, 0x63be, 0x6170,
        0xb0bc, 0x6138, 0xb09e, 0x611c, 0x610e, 0x20bc, 0x61bc, 0x209e, 0x619e, 0x60b8, 0xb05e, 0x609c,
        0x608e, 0x205e, 0x60de, 0x605c, 0x604e, 0x15e0, 0x8af8, 0xc57e, 0x14f0, 0x8a7c, 0x1478, 0x8a3e,
        0x143c, 0x141e, 0xf8b4, 0x16f8, 0x8b7e, 0xf8b2, 0x167c, 0x163e, 0xf174, 0x177e, 0xf172, 0xe2f4,
        0xe2f2, 0xc5f4, 0xc5f2, 0x8bf4, 0x8bf2, 0x35c0, 0x9af0, 0xcd7c, 0x34e0, 0x9a78, 0xcd3e, 0x3470,
        0x9a3c, 0x3438, 0x9a1e, 0x341c, 0x340e, 0x12f0, 0x897c, 0x36f0, 0x1278, 0x893e, 0x3678, 0x9b3e,
        0x363c, 0x121e, 0x361e, 0xf89a, 0x137c, 0xf9ba, 0x377c, 0x133e, 0x373e, 0xf13a, 0xf37a, 0xe27a,
        0xe6fa, 0xc4fa, 0xcdfa, 0x89fa, 0xbae0, 0xdd78, 0xeebe, 0x74c0, 0xba70, 0xdd3c, 0x7460, 0xba38,
        0xdd1e, 0x7430, 0xba1c, 0x7418, 0xba0e, 0x740c, 0x32e0, 0x9978, 0xccbe, 0x76e0, 0x3270, 0x993c,
        0x7670, 0xbb3c, 0x991e, 0x7638, 0x321c, 0x761c, 0x320e, 0x760e, 0x1178, 0x88be, 0x3378, 0x113c,
        0x7778, 0x333c, 0x111e, 0x773c, 0x331e, 0x771e, 0x11be, 0x33be, 0x77be, 0x72c0, 0xb970, 0xdcbc,
        0x7260, 0xb938, 0xdc9e, 0x7230, 0xb91c, 0x7218, 0xb90e, 0x720c, 0x7206, 0x3170, 0x98bc, 0x7370,
        0x3138, 0x989e, 0x7338, 0xb99e, 0x731c, 0x310e, 0x730e, 0x10bc, 0x31bc, 0x109e, 0x73bc, 0x319e,
        0x739e, 0x7160, 0xb8b8, 0xdc5e, 0x7130, 0xb89c, 0x7118, 0xb88e, 0x710c, 0x7106, 0x30b8, 0x985e,
        0x71b8, 0x309c, 0x719c, 0x308e, 0x718e, 0x105e, 0x30de, 0x71de, 0x70b0, 0xb85c, 0x7098, 0xb84e,
        0x708c, 0x7086, 0x305c, 0x70dc, 0x304e, 0x70ce, 0x7058, 0xb82e, 0x704c, 0x7046, 0x302e, 0x706e,
        0x702c, 0x7026, 0x0af0, 0x857c, 0x0a78, 0x853e, 0x0a3c, 0x0a1e, 0x0b7c, 0x0b3e, 0xf0ba, 0xe17a,
        0xc2fa, 0x85fa, 0x1ae0, 0x8d78, 0xc6be, 0x1a70, 0x8d3c, 0x1a38, 0x8d1e, 0x1a1c, 0x1a0e, 0x0978,
        0x84be, 0x1b78, 0x093c, 0x1b3c, 0x091e, 0x1b1e, 0x09be, 0x1bbe, 0x3ac0, 0x9d70, 0xcebc, 0x3a60,
        0x9d38, 0xce9e, 0x3a30, 0x9d1c, 0x3a18, 0x9d0e, 0x3a0c, 0x3a06, 0x1970, 0x8cbc, 0x3b70, 0x1938,
        0x8c9e, 0x3b38, 0x191c, 0x3b1c, 0x190e, 0x3b0e, 0x08bc, 0x19bc, 0x089e, 0x3bbc, 0x199e, 0x3b9e,
        0xbd60, 0xdeb8, 0xef5e, 0x7a40, 0xbd30, 0xde9c, 0x7a20, 0xbd18, 0xde8e, 0x7a10, 0xbd0c, 0x7a08,
        0xbd06, 0x7a04, 0x3960, 0x9cb8, 0xce5e, 0x7b60, 0x3930, 0x9c9c, 0x7b30, 0xbd9c, 0x9c8e, 0x7b18,
        0x390c, 0x7b0c, 0x3906, 0x7b06, 0x18b8, 0x8c5e, 0x39b8, 0x189c, 0x7bb8, 0x399c, 0x188e, 0x7b9c,
        0x398e, 0x7b8e, 0x085e, 0x18de, 0x39de, 0x7bde, 0x7940, 0xbcb0, 0xde5c, 0x7920, 0xbc98, 0xde4e,
        0x7910, 0xbc8c, 0x7908, 0xbc86, 0x7904, 0x7902, 0x38b0, 0x9c5c, 0x79b0, 0x3898, 0x9c4e, 0x7998,
        0xbcce, 0x798c, 0x3886, 0x7986, 0x185c, 0x38dc, 0x184e, 0x79dc, 0x38ce, 0x79ce, 0x78a0, 0xbc58,
        0xde2e, 0x7890, 0xbc4c, 0x7888, 0xbc46, 0x7884, 0x7882, 0x3858, 0x9c2e, 0x78d8, 0x384c, 0x78cc,
        0x3846, 0x78c6, 0x182e, 0x386e, 0x78ee, 0x7850, 0xbc2c, 0x7848, 0xbc26, 0x7844, 0x7842, 0x382c,
        0x786c, 0x3826, 0x7866, 0x7828, 0xbc16, 0x7824, 0x7822, 0x3816, 0x7836, 0x0578, 0x82be, 0x053c,
        0x051e, 0x05be, 0x0d70, 0x86bc, 0x0d38, 0x869e, 0x0d1c, 0x0d0e, 0x04bc, 0x0dbc, 0x049e, 0x0d9e,
        0x1d60, 0x8eb8, 0xc75e, 0x1d30, 0x8e9c, 0x1d18, 0x8e8e, 0x1d0c, 0x1d06, 0x0cb8, 0x865e, 0x1db8,
        0x0c9c, 0x1d9c, 0x0c8e, 0x1d8e, 0x045e, 0x0cde, 0x1dde, 0x3d40, 0x9eb0, 0xcf5c, 0x3d20, 0x9e98,
        0xcf4e, 0x3d10, 0x9e8c, 0x3d08, 0x9e86, 0x3d04, 0x3d02, 0x1cb0, 0x8e5c, 0x3db0, 0x1c98, 0x8e4e,
        0x3d98, 0x9ece, 0x3d8c, 0x1c86, 0x3d86, 0x0c5c, 0x1cdc, 0x0c4e, 0x3ddc, 0x1cce, 0x3dce, 0xbea0,
        0xdf58, 0xefae, 0xbe90, 0xdf4c, 0xbe88, 0xdf46, 0xbe84, 0xbe82, 0x3ca0, 0x9e58, 0xcf2e, 0x7da0,
        0x3c90, 0x9e4c, 0x7d90, 0xbecc, 0x9e46, 0x7d88, 0x3c84, 0x7d84, 0x3c82, 0x7d82, 0x1c58, 0x8e2e,
        0x3cd8, 0x1c4c, 0x7dd8, 0x3ccc, 0x1c46, 0x7dcc, 0x3cc6, 0x7dc6, 0x0c2e, 0x1c6e, 0x3cee, 0x7dee,
        0xbe50, 0xdf2c, 0xbe48, 0xdf26, 0xbe44, 0xbe42, 0x3c50, 0x9e2c, 0x7cd0, 0x3c48, 0x9e26, 0x7cc8,
        0xbe66, 0x7cc4, 0x3c42, 0x7cc2, 0x1c2c, 0x3c6c, 0x1c26, 0x7cec, 0x3c66, 0x7ce6, 0xbe28, 0xdf16,
        0xbe24, 0xbe22, 0x3c28, 0x9e16, 0x7c68, 0x3c24, 0x7c64, 0x3c22, 0x7c62, 0x1c16, 0x3c36, 0x7c76,
        0xbe14, 0xbe12, 0x3c14, 0x7c34, 0x3c12, 0x7c32, 0x02bc, 0x029e, 0x06b8, 0x835e, 0x069c, 0x068e,
        0x025e, 0x06de, 0x0eb0, 0x875c, 0x0e98, 0x874e, 0x0e8c, 0x0e86, 0x065c, 0x0edc, 0x064e, 0x0ece,
        0x1ea0, 0x8f58, 0xc7ae, 0x1e90, 0x8f4c, 0x1e88, 0x8f46, 0x1e84, 0x1e82, 0x0e58, 0x872e, 0x1ed8,
        0x8f6e, 0x1ecc, 0x0e46, 0x1ec6, 0x062e, 0x0e6e, 0x1eee, 0x9f50, 0xcfac, 0x9f48, 0xcfa6, 0x9f44,
        0x9f42, 0x1e50, 0x8f2c, 0x3ed0, 0x9f6c, 0x8f26, 0x3ec8, 0x1e44, 0x3ec4, 0x1e42, 0x3ec2, 0x0e2c,
        0x1e6c, 0x0e26, 0x3eec, 0x1e66, 0x3ee6, 0xdfa8, 0xefd6, 0xdfa4, 0xdfa2, 0x9f28, 0xcf96, 0xbf68,
        0x9f24, 0xbf64, 0x9f22, 0xbf62, 0x1e28, 0x8f16, 0x3e68, 0x1e24, 0x7ee8, 0x3e64, 0x1e22, 0x7ee4,
        0x3e62, 0x7ee2, 0x0e16, 0x1e36, 0x3e76, 0x7ef6, 0xdf94, 0xdf92, 0x9f14, 0xbf34, 0x9f12, 0xbf32,
        0x1e14, 0x3e34, 0x1e12, 0x7e74, 0x3e32, 0x7e72, 0xdf8a, 0x9f0a, 0xbf1a, 0x1e0a, 0x3e1a, 0x7e3a,
        0x035c, 0x034e, 0x0758, 0x83ae, 0x074c, 0x0746, 0x032e, 0x076e, 0x0f50, 0x87ac, 0x0f48, 0x87a6,
        0x0f44, 0x0f42, 0x072c, 0x0f6c, 0x0726, 0x0f66, 0x8fa8, 0xc7d6, 0x8fa4, 0x8fa2, 0x0f28, 0x8796,
        0x1f68, 0x8fb6, 0x1f64, 0x0f22, 0x1f62, 0x0716, 0x0f36, 0x1f76, 0xcfd4, 0xcfd2, 0x8f94, 0x9fb4,
        0x8f92, 0x9fb2, 0x0f14, 0x1f34, 0x0f12, 0x3f74, 0x1f32, 0x3f72, 0xcfca, 0x8f8a, 0x9f9a, 0x0f0a,
        0x1f1a, 0x3f3a, 0x03ac, 0x03a6, 0x07a8, 0x83d6, 0x07a4, 0x07a2, 0x0396, 0x07b6, 0x87d4, 0x87d2,
        0x0794, 0x0fb4, 0x0792, 0x0fb2, 0xc7ea,
    },
};

// Galois fields GF(2^m) with words up to 12 bits

fn Gf2m(comptime m: u4, comptime poly: u16) type {
    return struct {
        const size: usize = @as(usize, 1) << m;
        const tables = blk: {
            @setEvalBranchQuota(100000);
            var exp: [2 * size]u16 = undefined;
            var log: [size]u16 = @splat(0);
            var x: u32 = 1;
            for (0..size - 1) |i| {
                exp[i] = x;
                log[x] = i;
                x <<= 1;
                if (x & size != 0) x ^= poly;
            }
            for (size - 1..2 * size) |i| exp[i] = exp[i - (size - 1)];
            break :blk .{ .exp = exp, .log = log };
        };

        fn mul(x: u16, y: u16) u16 {
            if (x == 0 or y == 0) return 0;
            return tables.exp[@as(usize, tables.log[x]) + tables.log[y]];
        }

        /// The generator polynomial with roots a^1 .. a^n, after its
        /// leading 1, highest degree first.
        fn generator(a: Allocator, n: usize) Error![]u16 {
            const g = try a.alloc(u16, n);
            @memset(g, 0);
            g[n - 1] = 1;
            var root: u16 = 2;
            for (0..n) |_| {
                for (0..n) |j| {
                    g[j] = mul(g[j], root);
                    if (j + 1 < n) g[j] ^= g[j + 1];
                }
                root = mul(root, 2);
            }
            return g;
        }

        fn remainder(data: []const u16, gen: []const u16, out: []u16) void {
            const n = gen.len;
            @memset(out, 0);
            for (data) |b| {
                const factor = b ^ out[0];
                std.mem.copyForwards(u16, out[0 .. n - 1], out[1..n]);
                out[n - 1] = 0;
                for (gen, 0..) |g, i| out[i] ^= mul(g, factor);
            }
        }
    };
}

// Aztec Code

const AzMode = enum(u3) { upper, lower, mixed, punct, digit };

const az_mixed = [28]u8{ 0, ' ', 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 27, 28, 29, 30, 31, '@', '\\', '^', '_', '`', '|', '~', 127 };
const az_punct = "\x00\r\x00\x00\x00\x00!\"#$%&'()*+,-./:;<=>?[]{}";

fn azWidth(m: AzMode) u5 {
    return if (m == .digit) 4 else 5;
}

/// The code of `c` in mode `m`.
fn azCode(m: AzMode, c: u8) ?u8 {
    switch (m) {
        .upper => {
            if (c == ' ') return 1;
            if (std.ascii.isUpper(c)) return c - 'A' + 2;
        },
        .lower => {
            if (c == ' ') return 1;
            if (std.ascii.isLower(c)) return c - 'a' + 2;
        },
        .digit => {
            if (c == ' ') return 1;
            if (std.ascii.isDigit(c)) return c - '0' + 2;
            if (c == ',') return 12;
            if (c == '.') return 13;
        },
        .mixed => {
            // NUL is not in the set (code 0 is the punctuation shift).
            if (c == 0) return null;
            if (std.mem.indexOfScalar(u8, &az_mixed, c)) |i| return @intCast(i);
        },
        .punct => {
            if (c == '\r') return 1;
            if (c == 0) return null;
            if (std.mem.indexOfScalarPos(u8, az_punct, 6, c)) |i| return @intCast(i);
        },
    }
    return null;
}

/// Two characters punctuation encodes as one: CR LF, ". ", ", ", ": ".
fn azPair(d: []const u8, i: usize) ?u8 {
    if (i + 1 >= d.len) return null;
    const p = d[i .. i + 2];
    if (std.mem.eql(u8, p, "\r\n")) return 2;
    if (std.mem.eql(u8, p, ". ")) return 3;
    if (std.mem.eql(u8, p, ", ")) return 4;
    if (std.mem.eql(u8, p, ": ")) return 5;
    return null;
}

/// Codes (value, bits) that latch from one mode to another.
fn azLatch(from: AzMode, to: AzMode) []const [2]u8 {
    return switch (from) {
        .upper => switch (to) {
            .lower => &.{.{ 28, 5 }},
            .mixed => &.{.{ 29, 5 }},
            .digit => &.{.{ 30, 5 }},
            .punct => &.{ .{ 29, 5 }, .{ 30, 5 } },
            .upper => &.{},
        },
        .lower => switch (to) {
            .upper => &.{ .{ 30, 5 }, .{ 14, 4 } },
            .mixed => &.{.{ 29, 5 }},
            .digit => &.{.{ 30, 5 }},
            .punct => &.{ .{ 29, 5 }, .{ 30, 5 } },
            .lower => &.{},
        },
        .mixed => switch (to) {
            .upper => &.{.{ 29, 5 }},
            .lower => &.{.{ 28, 5 }},
            .digit => &.{ .{ 29, 5 }, .{ 30, 5 } },
            .punct => &.{.{ 30, 5 }},
            .mixed => &.{},
        },
        .punct => switch (to) {
            .upper => &.{.{ 31, 5 }},
            .lower => &.{ .{ 31, 5 }, .{ 28, 5 } },
            .mixed => &.{ .{ 31, 5 }, .{ 29, 5 } },
            .digit => &.{ .{ 31, 5 }, .{ 30, 5 } },
            .punct => &.{},
        },
        .digit => switch (to) {
            .upper => &.{.{ 14, 4 }},
            .lower => &.{ .{ 14, 4 }, .{ 28, 5 } },
            .mixed => &.{ .{ 14, 4 }, .{ 29, 5 } },
            .punct => &.{ .{ 14, 4 }, .{ 29, 5 }, .{ 30, 5 } },
            .digit => &.{},
        },
    };
}

fn azLatchBits(from: AzMode, to: AzMode) u32 {
    var n: u32 = 0;
    for (azLatch(from, to)) |c| n += c[1];
    return n;
}

/// What a step of the encoding does at a position, in its mode.
const AzStep = struct {
    kind: enum { char, pair, shift_punct, shift_punct_pair, shift_upper, binary, latch },
    /// Characters used (binary: the run length), or the mode latched to.
    n: u16 = 1,
    to: AzMode = .upper,
};

fn azBinaryBits(k: usize) u32 {
    return @intCast(5 + (if (k <= 31) @as(usize, 5) else 16) + 8 * k);
}

/// The data as Aztec bits, the shortest mix of modes, shifts and binary
/// runs.
fn aztecBits(a: Allocator, d: []const u8) Error!BitBuf {
    const n = d.len;
    const inf = std.math.maxInt(u32) / 2;
    const best = try a.alloc([5]u32, n + 1);
    const step = try a.alloc([5]AzStep, n + 1);
    const direct = try a.alloc([5]u32, n + 1);
    const dstep = try a.alloc([5]AzStep, n + 1);
    best[n] = @splat(0);
    var i = n;
    while (i > 0) {
        i -= 1;
        const c = d[i];
        for (0..5) |mi| {
            const m: AzMode = @fromBackingInt(@intCast(mi));
            const w = azWidth(m);
            var cost: u32 = inf;
            var st: AzStep = .{ .kind = .char };
            if (azCode(m, c) != null) {
                cost = w + best[i + 1][mi];
            }
            if (m == .punct) if (azPair(d, i) != null) {
                const x = w + best[i + 2][mi];
                if (x < cost) {
                    cost = x;
                    st = .{ .kind = .pair, .n = 2 };
                }
            };
            if (m != .punct) {
                if (azCode(.punct, c) != null) {
                    const x = w + 5 + best[i + 1][mi];
                    if (x < cost) {
                        cost = x;
                        st = .{ .kind = .shift_punct };
                    }
                }
                if (azPair(d, i) != null) {
                    const x = w + 5 + best[i + 2][mi];
                    if (x < cost) {
                        cost = x;
                        st = .{ .kind = .shift_punct_pair, .n = 2 };
                    }
                }
            }
            if ((m == .lower or m == .digit) and azCode(.upper, c) != null) {
                const x = w + 5 + best[i + 1][mi];
                if (x < cost) {
                    cost = x;
                    st = .{ .kind = .shift_upper };
                }
            }
            if (m == .upper or m == .lower or m == .mixed) {
                const max_k = @min(n - i, 2078);
                for (1..max_k + 1) |k| {
                    const x = azBinaryBits(k) + best[i + k][mi];
                    if (x < cost) {
                        cost = x;
                        st = .{ .kind = .binary, .n = @intCast(k) };
                    }
                }
            }
            direct[i][mi] = cost;
            dstep[i][mi] = st;
        }
        for (0..5) |mi| {
            const m: AzMode = @fromBackingInt(@intCast(mi));
            best[i][mi] = direct[i][mi];
            step[i][mi] = dstep[i][mi];
            for (0..5) |ti| {
                if (ti == mi) continue;
                const x = azLatchBits(m, @fromBackingInt(@intCast(ti))) + direct[i][ti];
                if (x < best[i][mi]) {
                    best[i][mi] = x;
                    step[i][mi] = .{ .kind = .latch, .to = @fromBackingInt(@intCast(ti)) };
                }
            }
        }
    }
    var bb: BitBuf = .{ .a = a };
    var m: AzMode = .upper;
    i = 0;
    while (i < n) {
        var st = step[i][@backingInt(m)];
        if (st.kind == .latch) {
            for (azLatch(m, st.to)) |code| try bb.put(code[0], @intCast(code[1]));
            m = st.to;
            st = dstep[i][@backingInt(m)];
        }
        const w = azWidth(m);
        switch (st.kind) {
            .char => try bb.put(azCode(m, d[i]).?, w),
            .pair => try bb.put(azPair(d, i).?, w),
            .shift_punct => {
                try bb.put(0, w);
                try bb.put(azCode(.punct, d[i]).?, 5);
            },
            .shift_punct_pair => {
                try bb.put(0, w);
                try bb.put(azPair(d, i).?, 5);
            },
            .shift_upper => {
                try bb.put(if (m == .digit) 15 else 28, w);
                try bb.put(azCode(.upper, d[i]).?, 5);
            },
            .binary => {
                try bb.put(31, 5);
                if (st.n <= 31) {
                    try bb.put(st.n, 5);
                } else {
                    try bb.put(0, 5);
                    try bb.put(st.n - 31, 11);
                }
                for (d[i .. i + st.n]) |c| try bb.put(c, 8);
            },
            .latch => unreachable,
        }
        i += st.n;
    }
    return bb;
}

/// Words of `wsize` bits, a word of all ones or all zeros (but its last
/// bit) taking one bit less; the end padded with ones.
fn azStuff(a: Allocator, bits: []const u1, wsize: u5) Error![]u16 {
    var out: std.ArrayList(u16) = .empty;
    const mask: u16 = @intCast((@as(u32, 1) << wsize) - 2);
    var i: usize = 0;
    while (i < bits.len) {
        var word: u16 = 0;
        for (0..wsize) |j| {
            if (i + j >= bits.len or bits[i + j] == 1) word |= @as(u16, 1) << @intCast(wsize - 1 - j);
        }
        if (word & mask == mask) {
            try out.append(a, word & mask);
            i += wsize - 1;
        } else if (word & mask == 0) {
            try out.append(a, word | 1);
            i += wsize - 1;
        } else {
            try out.append(a, word);
            i += wsize;
        }
    }
    return out.items;
}

fn azWordSize(layers: usize) u5 {
    if (layers <= 2) return 6;
    if (layers <= 8) return 8;
    if (layers <= 22) return 10;
    return 12;
}

/// Data words followed by `total - data.len` check words.
fn azCheck(a: Allocator, data: []const u16, total: usize, wsize: u5) Error![]u16 {
    const out = try a.alloc(u16, total);
    @memcpy(out[0..data.len], data);
    const ec = out[data.len..];
    if (ec.len == 0) return out;
    switch (wsize) {
        4 => {
            const F = Gf2m(4, 0x13);
            F.remainder(data, try F.generator(a, ec.len), ec);
        },
        6 => {
            const F = Gf2m(6, 0x43);
            F.remainder(data, try F.generator(a, ec.len), ec);
        },
        8 => {
            const F = Gf2m(8, 0x12D);
            F.remainder(data, try F.generator(a, ec.len), ec);
        },
        10 => {
            const F = Gf2m(10, 0x409);
            F.remainder(data, try F.generator(a, ec.len), ec);
        },
        else => {
            const F = Gf2m(12, 0x1069);
            F.remainder(data, try F.generator(a, ec.len), ec);
        },
    }
    return out;
}

fn aztec(a: Allocator, data: []const u8, opts: Options) Error!Matrix {
    if (data.len > 3832) return error.TooLong;
    const bb = try aztecBits(a, data);
    const bits = bb.bits.items;
    const pct: usize = if (opts.ec_level) |l| std.math.clamp(l, 5, 95) else 23;
    const ecc_bits = bits.len * pct / 100 + 11;
    // The smallest symbol, compact (1-4 layers) or full (4-32 layers).
    var compact = true;
    var layers: usize = 0;
    var words: []u16 = &.{};
    var wsize: u5 = 0;
    for (0..33) |i| {
        const c = i <= 3;
        const l = if (c) i + 1 else i;
        const cap = ((if (c) @as(usize, 88) else 112) + 16 * l) * l;
        if (bits.len + ecc_bits > cap) continue;
        const ws = azWordSize(l);
        if (ws != wsize) {
            wsize = ws;
            words = try azStuff(a, bits, ws);
        }
        const usable = cap - cap % ws;
        if (c and words.len > 64) continue;
        if (words.len * ws + ecc_bits <= usable) {
            compact = c;
            layers = l;
            break;
        }
    }
    if (layers == 0) return error.TooLong;
    const total_bits = ((if (compact) @as(usize, 88) else 112) + 16 * layers) * layers;
    const msg = try azCheck(a, words, total_bits / wsize, wsize);
    var mb: BitBuf = .{ .a = a };
    try mb.put(0, @intCast(total_bits % wsize));
    for (msg) |w| try mb.put(w, wsize);
    // The mode message: layers and data words, with check words in GF(16).
    var mode: BitBuf = .{ .a = a };
    if (compact) {
        try mode.put(@intCast(layers - 1), 2);
        try mode.put(@intCast(words.len - 1), 6);
    } else {
        try mode.put(@intCast(layers - 1), 5);
        try mode.put(@intCast(words.len - 1), 11);
    }
    var mwords: [4]u16 = undefined;
    for (0..mode.len() / 4) |k| {
        var w: u16 = 0;
        for (0..4) |j| w = w << 1 | mode.bits.items[4 * k + j];
        mwords[k] = w;
    }
    const mmsg = try azCheck(a, mwords[0 .. mode.len() / 4], if (compact) 7 else 10, 4);
    var mbits: BitBuf = .{ .a = a };
    for (mmsg) |w| try mbits.put(w, 4);
    return azDraw(a, compact, layers, mb.bits.items, mbits.bits.items);
}

fn azDraw(a: Allocator, compact: bool, layers: usize, msg: []const u1, mode: []const u1) Error!Matrix {
    const base: usize = (if (compact) @as(usize, 11) else 14) + layers * 4;
    const amap = try a.alloc(usize, base);
    var size = base;
    if (compact) {
        for (amap, 0..) |*x, k| x.* = k;
    } else {
        size = base + 1 + 2 * ((base / 2 - 1) / 15);
        const oc = base / 2;
        const center = size / 2;
        for (0..oc) |k| {
            const off = k + k / 15;
            amap[oc - k - 1] = center - off - 1;
            amap[oc + k] = center + off + 1;
        }
    }
    var g = try Grid.init(a, size, size);
    var row_off: usize = 0;
    for (0..layers) |i| {
        const row_size = (layers - i) * 4 + (if (compact) @as(usize, 9) else 12);
        for (0..row_size) |j| {
            const col = j * 2;
            for (0..2) |k| {
                if (msg[row_off + col + k] == 1) g.set(amap[i * 2 + k], amap[i * 2 + j], true);
                if (msg[row_off + row_size * 2 + col + k] == 1) g.set(amap[i * 2 + j], amap[base - 1 - i * 2 - k], true);
                if (msg[row_off + row_size * 4 + col + k] == 1) g.set(amap[base - 1 - i * 2 - k], amap[base - 1 - i * 2 - j], true);
                if (msg[row_off + row_size * 6 + col + k] == 1) g.set(amap[base - 1 - i * 2 - j], amap[i * 2 + k], true);
            }
        }
        row_off += row_size * 8;
    }
    const center = size / 2;
    if (compact) {
        for (0..7) |i| {
            const off = center - 3 + i;
            if (mode[i] == 1) g.set(off, center - 5, true);
            if (mode[i + 7] == 1) g.set(center + 5, off, true);
            if (mode[20 - i] == 1) g.set(off, center + 5, true);
            if (mode[27 - i] == 1) g.set(center - 5, off, true);
        }
    } else {
        for (0..10) |i| {
            const off = center - 5 + i + i / 5;
            if (mode[i] == 1) g.set(off, center - 7, true);
            if (mode[i + 10] == 1) g.set(center + 7, off, true);
            if (mode[29 - i] == 1) g.set(off, center + 7, true);
            if (mode[39 - i] == 1) g.set(center - 7, off, true);
        }
    }
    // Bull's eye and orientation marks; full symbols' reference grid.
    const eye: usize = if (compact) 5 else 7;
    var r: usize = 0;
    while (r < eye) : (r += 2) {
        for (center - r..center + r + 1) |j| {
            g.set(j, center - r, true);
            g.set(j, center + r, true);
            g.set(center - r, j, true);
            g.set(center + r, j, true);
        }
    }
    g.set(center - eye, center - eye, true);
    g.set(center - eye + 1, center - eye, true);
    g.set(center - eye, center - eye + 1, true);
    g.set(center + eye, center - eye, true);
    g.set(center + eye, center - eye + 1, true);
    g.set(center + eye, center + eye - 1, true);
    if (!compact) {
        var i: usize = 0;
        var j: usize = 0;
        while (i < base / 2 - 1) : ({
            i += 15;
            j += 16;
        }) {
            var k: usize = center & 1;
            while (k < size) : (k += 2) {
                g.set(center - j, k, true);
                g.set(center + j, k, true);
                g.set(k, center - j, true);
                g.set(k, center + j, true);
            }
        }
    }
    return g.matrix(0);
}

// GS1 DataBar

fn combins(n: i64, r: i64) i64 {
    if (r < 0 or n < r) return 0;
    const k = @min(r, n - r);
    var v: i64 = 1;
    var i: i64 = 1;
    while (i <= k) : (i += 1) v = @divExact(v * (n - k + i), i);
    return v;
}

/// The widths of `elements` elements over `n` modules for value `val`,
/// at most `max_width` wide, with no single-module element when
/// `no_narrow` is false (ISO/IEC 24724 annex B).
fn dbarWidths(val0: i64, n0: i64, comptime elements: usize, max_width: i64, no_narrow: bool) [elements]u8 {
    var w: [elements]u8 = undefined;
    var val = val0;
    var n = n0;
    var narrow_mask: u32 = 0;
    const el: i64 = elements;
    var bar: usize = 0;
    while (bar < elements - 1) : (bar += 1) {
        const b: i64 = @intCast(bar);
        var elm: i64 = 1;
        narrow_mask |= @as(u32, 1) << @intCast(bar);
        var sub: i64 = 0;
        while (true) : ({
            elm += 1;
            narrow_mask &= ~(@as(u32, 1) << @intCast(bar));
        }) {
            sub = combins(n - elm - 1, el - b - 2);
            if (!no_narrow and narrow_mask == 0 and n - elm - (el - b - 1) >= el - b - 1) {
                sub -= combins(n - elm - (el - b), el - b - 2);
            }
            if (el - b - 1 > 1) {
                var less: i64 = 0;
                var mxw = n - elm - (el - b - 2);
                while (mxw > max_width) : (mxw -= 1) less += combins(n - elm - mxw - 1, el - b - 3);
                sub -= less * (el - 1 - b);
            } else if (n - elm > max_width) {
                sub -= 1;
            }
            val -= sub;
            if (val < 0) break;
        }
        val += sub;
        n -= elm;
        w[bar] = @intCast(elm);
    }
    w[elements - 1] = @intCast(n);
    return w;
}

/// The GTIN of a DataBar symbol: 13 digits (or 14 with a check digit
/// that must be right), "(01)" in front allowed. Returns its value and
/// the text "(01)" and 14 digits.
fn dbarGtin(a: Allocator, data: []const u8) Error!struct { value: u64, text: []const u8 } {
    var d = std.mem.trim(u8, data, " ");
    if (std.mem.startsWith(u8, d, "(01)")) d = d[4..];
    if (!allDigits(d) or d.len == 0) return error.InvalidData;
    if (d.len > 14) return error.TooLong;
    var digits: [13]u8 = @splat('0');
    const body = if (d.len == 14) d[0..13] else d;
    @memcpy(digits[13 - body.len ..], body);
    const check = '0' + gs1Check(&digits);
    if (d.len == 14 and d[13] != check) return error.InvalidData;
    const value = std.fmt.parseInt(u64, &digits, 10) catch return error.InvalidData;
    return .{ .value = value, .text = try std.fmt.allocPrint(a, "(01){s}{c}", .{ &digits, check }) };
}

/// The 46 elements of DataBar Omnidirectional, a space first, and the
/// value of the right finder pattern.
fn dbar14Elements(value: u64) struct { e: [46]u8, right_finder: u32 } {
    const g_sum = [9]i64{ 0, 161, 961, 2015, 2715, 0, 336, 1036, 1516 };
    const t_table = [9]i64{ 1, 10, 34, 70, 126, 4, 20, 48, 81 };
    const mod_odd = [9]i64{ 12, 10, 8, 6, 4, 5, 7, 9, 11 };
    const mod_even = [9]i64{ 4, 6, 8, 10, 12, 10, 8, 6, 4 };
    const wide_odd = [9]i64{ 8, 6, 4, 3, 1, 2, 4, 6, 8 };
    const wide_even = [9]i64{ 1, 3, 5, 6, 8, 7, 5, 3, 1 };
    const finders = [9][5]u8{ .{ 3, 8, 2, 1, 1 }, .{ 3, 5, 5, 1, 1 }, .{ 3, 3, 7, 1, 1 }, .{ 3, 1, 9, 1, 1 }, .{ 2, 7, 4, 1, 1 }, .{ 2, 5, 6, 1, 1 }, .{ 2, 3, 8, 1, 1 }, .{ 1, 5, 7, 1, 1 }, .{ 1, 3, 9, 1, 1 } };
    const left = value / 4537077;
    const right = value % 4537077;
    const chars = [4]i64{ @intCast(left / 1597), @intCast(left % 1597), @intCast(right / 1597), @intCast(right % 1597) };
    var w: [4][8]u8 = undefined;
    for (chars, 0..) |c, i| {
        const outside = i % 2 == 0;
        var g: usize = if (outside) 0 else 5;
        const last: usize = if (outside) 4 else 8;
        while (g < last and c >= g_sum[g + 1]) g += 1;
        const v = c - g_sum[g];
        const odd_v = if (outside) @divTrunc(v, t_table[g]) else @mod(v, t_table[g]);
        const even_v = if (outside) @mod(v, t_table[g]) else @divTrunc(v, t_table[g]);
        const odd = dbarWidths(odd_v, mod_odd[g], 4, wide_odd[g], outside);
        const even = dbarWidths(even_v, mod_even[g], 4, wide_even[g], !outside);
        for (0..4) |k| {
            w[i][2 * k] = odd[k];
            w[i][2 * k + 1] = even[k];
        }
    }
    var sum: u32 = 0;
    var weight: u32 = 1;
    for (0..4) |i| for (0..8) |k| {
        sum += weight * w[i][k];
        weight = weight * 3 % 79;
    };
    var check = sum % 79;
    if (check >= 8) check += 1;
    if (check >= 72) check += 1;
    var e: [46]u8 = undefined;
    e[0] = 1;
    e[1] = 1;
    e[44] = 1;
    e[45] = 1;
    for (0..8) |k| {
        e[k + 2] = w[0][k];
        e[k + 15] = w[1][7 - k];
        e[k + 23] = w[3][k];
        e[k + 36] = w[2][7 - k];
    }
    for (0..5) |k| {
        e[k + 10] = finders[check / 9][k];
        e[k + 31] = finders[check % 9][4 - k];
    }
    return .{ .e = e, .right_finder = check % 9 };
}

/// Elements (a space first) as a linear symbol, without the first space
/// and any space at the end.
fn dbarLinear(a: Allocator, elems: []const u8, text: []const u8) Error!Linear {
    var b: Bars = .{ .a = a };
    var n = elems.len;
    if (n % 2 == 1) n -= 1;
    for (elems[1..n]) |x| try b.elem(@floatFromInt(x), false);
    return b.finish(try wholeText(a, &b, text), 1);
}

/// Elements (a space first) as one row of modules.
fn dbarRow(row: []bool, start: usize, elems: []const u8, first_dark: bool) usize {
    var x = start;
    var dark = first_dark;
    for (elems) |w| {
        for (0..w) |_| {
            row[x] = dark;
            x += 1;
        }
        dark = !dark;
    }
    return x;
}

fn dbar14(a: Allocator, data: []const u8, kind: Kind) Error!Symbol {
    const g = try dbarGtin(a, data);
    const d = dbar14Elements(g.value);
    const e = d.e;
    if (kind == .rss14 or kind == .rss14Truncated) return .{ .linear = try dbarLinear(a, &e, g.text) };
    // Stacked: the left half above the right half, 50 modules wide, with
    // separator rows between (ISO/IEC 24724 5.3.2).
    const omni = kind == .rss14StackedOmni;
    const top_h: usize = if (omni) 33 else 5;
    const bottom_h: usize = if (omni) 33 else 7;
    const sep_h: usize = if (omni) 3 else 1;
    var top: [50]bool = undefined;
    var bottom: [50]bool = undefined;
    var x = dbarRow(&top, 0, e[0..23], false);
    _ = dbarRow(&top, x, &.{ 1, 1 }, true);
    x = dbarRow(&bottom, 0, &.{ 1, 1 }, true);
    _ = dbarRow(&bottom, x, e[23..46], true);
    var seps: [3][50]bool = @splat(@splat(false));
    if (omni) {
        // The complement of the row, but over the 13 modules of the finder
        // light modules alternate from the left, starting dark.
        for (0..2) |k| {
            const row = if (k == 0) &top else &bottom;
            const sep = &seps[if (k == 0) 0 else 2];
            for (4..46) |i| sep[i] = !row[i];
            const f: usize = if (k == 0) 18 else 19;
            if (k == 1 and d.right_finder == 3) {
                // Finder value 3: one dark module, over its wide bar.
                for (f..f + 13) |i| sep[i] = i == f + 10;
                continue;
            }
            var latch = true;
            for (f..f + 13) |i| {
                if (!row[i]) {
                    sep[i] = latch;
                    latch = !latch;
                } else {
                    sep[i] = false;
                    latch = true;
                }
            }
        }
        var i: usize = 5;
        while (i < 46) : (i += 2) seps[1][i] = true;
    } else {
        // Dark where both rows are light, alternating where they differ.
        for (1..46) |i| {
            seps[0][i] = if (top[i] == bottom[i]) !top[i] else !seps[0][i - 1];
        }
        @memset(seps[0][0..4], false);
    }
    const rows = try a.alloc(Stacked.Row, sep_h + 2);
    rows[0] = .{ .dark = try a.dupe(bool, &top), .height = @floatFromInt(top_h), .bars = true };
    for (0..sep_h) |k| rows[k + 1] = .{ .dark = try a.dupe(bool, &seps[k]), .height = 1, .bars = false };
    rows[sep_h + 1] = .{ .dark = try a.dupe(bool, &bottom), .height = @floatFromInt(bottom_h), .bars = true };
    return .{ .stacked = .{ .width = 50, .rows = rows, .quiet = 1 } };
}

/// DataBar Limited's left and right characters (14 elements each, odd
/// and even alternating) and their checksum (0-88).
fn dbarLtdChars(value: u64) struct { left: [14]u8, right: [14]u8, check: usize } {
    const g_sum = [7]i64{ 0, 183064, 820064, 1000776, 1491021, 1979845, 1996939 };
    const t_even = [7]i64{ 28, 728, 6454, 203, 2408, 1, 16632 };
    const mod_odd = [7]i64{ 17, 13, 9, 15, 11, 19, 7 };
    const mod_even = [7]i64{ 9, 13, 17, 11, 15, 7, 19 };
    const wide_odd = [7]i64{ 6, 5, 3, 5, 4, 8, 1 };
    const wide_even = [7]i64{ 3, 4, 6, 4, 5, 1, 8 };
    var out: [2][14]u8 = undefined;
    const halves = [2]i64{ @intCast(value / 2013571), @intCast(value % 2013571) };
    for (halves, 0..) |c, h| {
        var g: usize = 0;
        while (g < 6 and c >= g_sum[g + 1]) g += 1;
        const v = c - g_sum[g];
        const odd = dbarWidths(@divTrunc(v, t_even[g]), mod_odd[g], 7, wide_odd[g], true);
        const even = dbarWidths(@mod(v, t_even[g]), mod_even[g], 7, wide_even[g], false);
        for (0..7) |k| {
            out[h][2 * k] = odd[k];
            out[h][2 * k + 1] = even[k];
        }
    }
    var sum: usize = 0;
    var weight: usize = 1;
    for (0..2) |h| for (0..14) |k| {
        sum += weight * out[h][k];
        weight = weight * 3 % 89;
    };
    return .{ .left = out[0], .right = out[1], .check = sum % 89 };
}

/// DataBar Limited's check characters by checksum (ISO/IEC 24724 table 7).
const dbar_ltd_checks = [89]*const [14]u8{
    "11111111113311", "11111111123211", "11111111133111", "11111112113211", "11111112123111", "11111113113111",
    "11111211113211", "11111211123111", "11111212113111", "11111311113111", "11121111113211", "11121111123111",
    "11121112113111", "11121211113111", "11131111113111", "12111111113211", "12111111123111", "12111112113111",
    "12111211113111", "12121111113111", "13111111113111", "11111111212311", "11111111222211", "11111111232111",
    "11111112212211", "11111112222111", "11111113212111", "11111211212211", "11111211222111", "11111212212111",
    "11111311212111", "11121111212211", "11121111222111", "11121112212111", "11121211212111", "11131111212111",
    "12111111212211", "12111111222111", "12111112212111", "12111211212111", "12121111212111", "13111111212111",
    "11111111311311", "11111111321211", "11111112311211", "11121111311211", "12111111311211", "11111121112311",
    "11111121122211", "11111121132111", "11111122112211", "11121121112211", "11121121122111", "11121122112111",
    "11121221112111", "11131121112111", "12111121112211", "12111121122111", "12121121112111", "11112111112311",
    "11112111122211", "11112111132111", "11112112112211", "11112112122111", "11112211112211", "12112111112211",
    "12112111122111", "12112112112111", "12112211112111", "12122111112111", "13112111112111", "11211111112311",
    "11211111122211", "11211111132111", "11211112112211", "11211112122111", "11211113112111", "11211211112211",
    "11211211122111", "11221111112211", "21111111122211", "21111111132111", "21111112112211", "21111112122111",
    "21111113112111", "21111211122111", "21111212112111", "21121111122111", "21111111221211",
};

fn dbarLimited(a: Allocator, data: []const u8) Error!Linear {
    const g = try dbarGtin(a, data);
    // Only indicator digits 0 and 1.
    if (g.value >= 2_000_000_000_000) return error.InvalidData;
    const c = dbarLtdChars(g.value);
    var e: [47]u8 = undefined;
    e[0] = 1;
    e[1] = 1;
    @memcpy(e[2..16], &c.left);
    for (dbar_ltd_checks[c.check], 16..) |x, i| e[i] = x - '0';
    @memcpy(e[30..44], &c.right);
    e[44] = 1;
    e[45] = 1;
    e[46] = 5;
    var l = try dbarLinear(a, &e, g.text);
    l.quiet = 5;
    return l;
}

// GS1 DataBar Expanded (ISO/IEC 24724 7), after libzint (LICENSE)

const GfMode = enum { numeric, alnum, iso };

/// A character's set in the general-purpose data field: FNC1 (GS) counts
/// as numeric; null for characters it cannot encode.
fn gfType(c: u8) ?GfMode {
    if (c == 0x1D or std.ascii.isDigit(c)) return .numeric;
    if (std.ascii.isUpper(c) or std.mem.indexOfScalar(u8, "*,-./", c) != null) return .alnum;
    if (std.ascii.isLower(c) or std.mem.indexOfScalar(u8, gf_iso_punct, c) != null) return .iso;
    return null;
}

const gf_iso_punct = "!\"%&'()*+,-./:;<=>?_ ";

fn gfDigit(c: u8) u32 {
    return if (c == 0x1D) 10 else c - '0';
}

/// The next `n` characters are of set `t` (or `t2`).
fn gfNext(s: []const u8, i: usize, n: usize, t: GfMode, t2: ?GfMode) bool {
    if (i + n > s.len) return false;
    for (s[i .. i + n]) |c| {
        const ct = gfType(c);
        if (ct != t and (t2 == null or ct != t2)) return false;
    }
    return true;
}

/// The data ends with at least `n` and at most `max` numeric characters
/// from `i`.
fn gfNumericToEnd(s: []const u8, i: usize, n: usize, max: usize) bool {
    if (i + max < s.len or s.len - i < n) return false;
    for (s[i..]) |c| if (gfType(c) != .numeric) return false;
    return true;
}

/// None of the next `n` characters (or to the end) are ISO/IEC 646 ones.
fn gfNoneIso(s: []const u8, i: usize, n: usize) bool {
    for (s[i..@min(s.len, i + n)]) |c| if (gfType(c) == .iso) return false;
    return true;
}

/// The general-purpose data field (7.2.5.5): numeric pairs, alphanumeric
/// and ISO/IEC 646 characters, with the latches between them. Returns a
/// last digit left over in numeric mode.
fn gfEncode(bits: *BitBuf, s: []const u8, mode: *GfMode) Error!?u8 {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        const t = gfType(c) orelse return error.InvalidData;
        switch (mode.*) {
            .numeric => {
                if (t != .numeric or (i + 1 < s.len and gfType(s[i + 1]) != .numeric)) {
                    try bits.put(0, 4);
                    mode.* = .alnum;
                } else if (i + 1 < s.len) {
                    try bits.put(11 * gfDigit(c) + gfDigit(s[i + 1]) + 8, 7);
                    i += 2;
                } else {
                    return c;
                }
            },
            .alnum => {
                if (c == 0x1D) {
                    try bits.put(15, 5);
                    mode.* = .numeric;
                    i += 1;
                } else if (t == .iso) {
                    try bits.put(4, 5);
                    mode.* = .iso;
                } else if (gfNext(s, i, 6, .numeric, null) or gfNumericToEnd(s, i, 4, 5)) {
                    try bits.put(0, 3);
                    mode.* = .numeric;
                } else {
                    if (std.ascii.isDigit(c)) {
                        try bits.put(c - 43, 5);
                    } else if (std.ascii.isUpper(c)) {
                        try bits.put(c - 33, 6);
                    } else {
                        try bits.put(@as(u32, @intCast(std.mem.indexOfScalar(u8, "*,-./", c).?)) + 58, 6);
                    }
                    i += 1;
                }
            },
            .iso => {
                const none_iso = c != 0x1D and gfNoneIso(s, i, 10);
                if (c == 0x1D) {
                    try bits.put(15, 5);
                    mode.* = .numeric;
                    i += 1;
                } else if (none_iso and gfNext(s, i, 4, .numeric, null)) {
                    try bits.put(0, 3);
                    mode.* = .numeric;
                } else if (none_iso and gfNext(s, i, 5, .alnum, .numeric)) {
                    try bits.put(4, 5);
                    mode.* = .alnum;
                } else {
                    if (std.ascii.isDigit(c)) {
                        try bits.put(c - 43, 5);
                    } else if (std.ascii.isUpper(c)) {
                        try bits.put(c - 1, 7);
                    } else if (std.ascii.isLower(c)) {
                        try bits.put(c - 7, 7);
                    } else {
                        try bits.put(@as(u32, @intCast(std.mem.indexOfScalar(u8, gf_iso_punct, c).?)) + 232, 8);
                    }
                    i += 1;
                }
            },
        }
    }
    return null;
}

/// Weights of the check character: 3^k mod 211 (table 14).
const dbar_exp_weights = blk: {
    var w: [184]u16 = undefined;
    var x: u16 = 1;
    for (&w) |*v| {
        v.* = x;
        x = x * 3 % 211;
    }
    break :blk w;
};

/// Finder patterns A to F, each followed by its reversed form (table 15).
const dbar_exp_finders = [12][5]u8{
    .{ 1, 8, 4, 1, 1 }, .{ 1, 1, 4, 8, 1 }, .{ 3, 6, 4, 1, 1 }, .{ 1, 1, 4, 6, 3 },
    .{ 3, 4, 6, 1, 1 }, .{ 1, 1, 6, 4, 3 }, .{ 3, 2, 8, 1, 1 }, .{ 1, 1, 8, 2, 3 },
    .{ 2, 6, 5, 1, 1 }, .{ 1, 1, 5, 6, 2 }, .{ 2, 2, 9, 1, 1 }, .{ 1, 1, 9, 2, 2 },
};

/// The finder patterns of symbols of 4 to 22 characters (table 16).
const dbar_exp_sequences = [10][11]u8{
    .{ 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 4, 3, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 6, 3, 8, 0, 0, 0, 0, 0, 0, 0 },
    .{ 1, 10, 3, 8, 5, 0, 0, 0, 0, 0, 0 },
    .{ 1, 10, 3, 8, 7, 12, 0, 0, 0, 0, 0 },
    .{ 1, 10, 3, 8, 9, 12, 11, 0, 0, 0, 0 },
    .{ 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0 },
    .{ 1, 2, 3, 4, 5, 6, 7, 10, 9, 0, 0 },
    .{ 1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 0 },
    .{ 1, 2, 3, 4, 5, 8, 7, 10, 9, 12, 11 },
};

/// Per data character, the row of weights its elements take.
const dbar_exp_weight_rows = [10][21]u8{
    .{ 0, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 5, 6, 3, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 9, 10, 3, 4, 13, 14, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 17, 18, 3, 4, 13, 14, 7, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 17, 18, 3, 4, 13, 14, 11, 12, 21, 22, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 17, 18, 3, 4, 13, 14, 15, 16, 21, 22, 19, 20, 0, 0, 0, 0, 0, 0, 0, 0 },
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 0, 0, 0, 0, 0, 0 },
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 17, 18, 15, 16, 0, 0, 0, 0 },
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 17, 18, 19, 20, 21, 22, 0, 0 },
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 13, 14, 11, 12, 17, 18, 15, 16, 21, 22, 19, 20 },
};

/// The eight element widths (odd and even alternating) of a 12-bit
/// DataBar Expanded character.
fn dbarExpChar(v: u32) [8]u8 {
    const g_sum = [5]u32{ 0, 348, 1388, 2948, 3988 };
    const t_even = [5]u32{ 4, 20, 52, 104, 204 };
    const mod_odd = [5]i64{ 12, 10, 8, 6, 4 };
    const mod_even = [5]i64{ 5, 7, 9, 11, 13 };
    const wide_odd = [5]i64{ 7, 5, 4, 3, 1 };
    const wide_even = [5]i64{ 2, 4, 5, 6, 8 };
    var g: usize = 0;
    while (g < 4 and v >= g_sum[g + 1]) g += 1;
    const odd = dbarWidths((v - g_sum[g]) / t_even[g], mod_odd[g], 4, wide_odd[g], false);
    const even = dbarWidths((v - g_sum[g]) % t_even[g], mod_even[g], 4, wide_even[g], true);
    var w: [8]u8 = undefined;
    for (0..4) |k| {
        w[2 * k] = odd[k];
        w[2 * k + 1] = even[k];
    }
    return w;
}

/// Digits as a number; null unless all are digits.
fn digitsValue(s: []const u8) ?u32 {
    if (s.len == 0 or !allDigits(s)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// A YYMMDD date as DataBar Expanded encodes it; null if invalid.
fn dbarDate(s: []const u8) ?u32 {
    const yy = digitsValue(s[0..2]) orelse return null;
    const mm = digitsValue(s[2..4]) orelse return null;
    const dd = digitsValue(s[4..6]) orelse return null;
    if (mm == 0 or mm > 12 or dd > 31) return null;
    return yy * 384 + (mm - 1) * 32 + dd;
}

/// The encodation method (7.2.5.4, table 10) of element strings: 1 for
/// (01) first, 3 to 14 for (01) of a GTIN starting with 9 followed by a
/// weight (310x, 320x; with a date by 11, 13, 15 or 17), a price (392x)
/// or a price and its currency (393x), else 2.
fn dbarMethod(d: []const u8) u8 {
    if (d.len < 16 or !std.mem.startsWith(u8, d, "01")) return 2;
    if (d.len < 20 or d[2] != '9' or d[16] != '3') return 1;
    const dated = d.len == 34 and d[26] == '1' and std.mem.indexOfScalar(u8, "1357", d[27]) != null and dbarDate(d[28..34]) != null;
    if (d.len >= 26 and (d[17] == '1' or d[17] == '2') and d[18] == '0') {
        const weight = digitsValue(d[20..26]) orelse return 1;
        if (weight > 99999) return 1;
        const metric = d[17] == '1';
        if (d.len == 26) {
            if (metric) return if (d[19] == '3' and weight <= 32767) 3 else 7;
            return if ((d[19] == '2' and weight <= 9999) or (d[19] == '3' and weight <= 22767)) 4 else 8;
        }
        if (dated) return @as(u8, if (metric) 6 else 7) + (d[27] - '0');
        return 1;
    }
    if (d[17] == '9' and d[19] >= '0' and d[19] <= '3') {
        if (d[18] == '2') return 5;
        if (d[18] == '3' and d.len >= 23 and digitsValue(d[20..23]) != null) return 6;
    }
    return 1;
}

/// GS1 DataBar Expanded: the element strings ("(01)98898765432106(3202)
/// 012345", or unbracketed with GS separating them): the compressed
/// field of their encodation method, then the general-purpose field.
fn dbarExpanded(a: Allocator, data: []const u8) Error!Linear {
    const g = try gs1Parse(a, data);
    // The data after the implied FNC1, FNC1 as GS.
    var src: std.ArrayList(u8) = .empty;
    for (g.syms.items[1..]) |s| try src.append(a, if (s == fnc1) 0x1D else @intCast(s));
    const d = src.items;
    if (d.len > 77) return error.TooLong;
    var bits: BitBuf = .{ .a = a };
    try bits.put(0, 1); // no composite component
    const method = dbarMethod(d);
    if (method != 2) {
        // The GTIN's check digit, which the reader computes.
        const gtin = d[2..16];
        if (!allDigits(gtin) or gs1Check(gtin[0..13]) != gtin[13] - '0') return error.InvalidData;
    }
    const read: usize = switch (method) {
        1 => 16,
        2 => 0,
        3, 4 => 26,
        5 => 20,
        6 => 23,
        else => d.len,
    };
    for (d[0..read]) |c| if (!std.ascii.isDigit(c)) return error.InvalidData;
    switch (method) {
        1 => try bits.put(4, 3),
        2 => try bits.put(0, 4),
        3, 4 => try bits.put(4 + @as(u32, method - 3), 4),
        5 => try bits.put(0x30, 7),
        6 => try bits.put(0x34, 7),
        else => try bits.put(56 + @as(u32, method - 7), 7),
    }
    // The GTIN's twelve digits after its first (method 1) or after the
    // 9 the others imply, in threes.
    if (method == 1) try bits.put(d[2] - '0', 4);
    if (method != 2) {
        var i: usize = 3;
        while (i < 15) : (i += 3) try bits.put(digitsValue(d[i .. i + 3]).?, 10);
    }
    switch (method) {
        3, 4 => {
            const weight = digitsValue(d[20..26]).?;
            try bits.put(if (method == 4 and d[19] == '3') weight + 10000 else weight, 15);
        },
        5, 6 => {
            try bits.put(d[19] - '0', 2);
            if (method == 6) try bits.put(digitsValue(d[20..23]).?, 10);
        },
        7...14 => {
            // The decimal point's position and five digits of weight.
            try bits.put(@as(u32, d[19] - '0') * 100000 + digitsValue(d[21..26]).?, 20);
            try bits.put(if (d.len == 34) dbarDate(d[28..34]).? else 38400, 16);
        },
        else => {},
    }
    var mode: GfMode = .numeric;
    const last = try gfEncode(&bits, d[read..], &mode);
    var chars = @max(4, (bits.len() + 11) / 12 + 1);
    if (last) |c| {
        const room = 12 * (chars - 1) - bits.len();
        if (room >= 4 and room <= 6) {
            try bits.put(c - '0' + 1, 4);
        } else {
            try bits.put(11 * (c - '0') + 10 + 8, 7);
        }
        chars = @max(4, (bits.len() + 11) / 12 + 1);
    }
    if (bits.len() > 21 * 12) return error.TooLong;
    // Padding (7.2.5.5.4): a numeric latch, then alphanumeric latches.
    var pad: isize = @intCast(12 * (chars - 1) - bits.len());
    if (mode == .numeric) {
        try bits.put(0, 4);
        pad -= 4;
    }
    while (pad > 0) : (pad -= 5) try bits.put(4, 5);
    // The variable length field (methods 1, 2, 5 and 6): the characters'
    // parity, and more than 14.
    const vl: ?usize = switch (method) {
        1 => 2,
        2 => 3,
        5, 6 => 6,
        else => null,
    };
    if (vl) |v| {
        bits.bits.items[v] = @intCast(chars & 1);
        bits.bits.items[v + 1] = @intFromBool(chars > 14);
    }

    const n = bits.len() / 12;
    var widths: [21][8]u8 = undefined;
    var sum: u32 = 0;
    for (0..n) |i| {
        var v: u32 = 0;
        for (bits.bits.items[i * 12 ..][0..12]) |b| v = v << 1 | b;
        widths[i] = dbarExpChar(v);
        const row: usize = dbar_exp_weight_rows[(n - 2) / 2][i];
        for (widths[i], 0..) |w, k| sum += w * dbar_exp_weights[row * 8 + k];
    }
    const check = dbarExpChar(@intCast(211 * (n + 1 - 4) + sum % 211));
    const total = n + 1;
    const blocks = (total + 1) / 2;
    const e = try a.alloc(u8, blocks * 5 + total * 8 + 4);
    @memset(e, 0);
    const seq = dbar_exp_sequences[(total - 2) / 2 + (total & 1) - 1];
    for (0..blocks) |i| @memcpy(e[21 * i + 10 ..][0..5], &dbar_exp_finders[seq[i] - 1]);
    @memcpy(e[2..10], &check);
    for (0..n) |i| {
        // Characters left of a finder read right to left.
        if (i % 2 == 1) {
            @memcpy(e[(i - 1) / 2 * 21 + 23 ..][0..8], &widths[i]);
        } else for (0..8) |k| {
            e[i / 2 * 21 + 15 + k] = widths[i][7 - k];
        }
    }
    e[0] = 1;
    e[1] = 1;
    e[e.len - 2] = 1;
    e[e.len - 1] = 1;
    return dbarLinear(a, e, g.text);
}

// Postal symbols

const full_bar: Bar = .{ .top = 0, .bottom = 1 };
const ascender: Bar = .{ .top = 0, .bottom = 2.0 / 3.0 };
const descender: Bar = .{ .top = 1.0 / 3.0, .bottom = 1 };
const tracker: Bar = .{ .top = 1.0 / 3.0, .bottom = 2.0 / 3.0 };

/// Digits of a postal code, spaces and hyphens left out.
fn postalDigits(a: Allocator, data: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (data) |c| {
        if (std.ascii.isDigit(c)) {
            try out.append(a, c);
        } else if (c != ' ' and c != '-') return error.InvalidData;
        if (out.items.len > 64) return error.TooLong;
    }
    return out.items;
}

/// POSTNET: ZIP (5 digits), ZIP+4 (9) or delivery point (11), with a
/// mod 10 check digit between full-height frame bars.
fn postnet(a: Allocator, data: []const u8, lengths: []const usize) Error!Postal {
    const d = try postalDigits(a, data);
    if (std.mem.indexOfScalar(usize, lengths, d.len) == null) return error.InvalidData;
    const patterns = [10]u5{ 0b11000, 0b00011, 0b00101, 0b00110, 0b01001, 0b01010, 0b01100, 0b10001, 0b10010, 0b10100 };
    const half: Bar = .{ .top = 0.6, .bottom = 1 };
    var bars: std.ArrayList(Bar) = .empty;
    try bars.append(a, full_bar);
    var sum: u32 = 0;
    for (d) |c| sum += c - '0';
    const check: u8 = @intCast((10 - sum % 10) % 10);
    for (0..d.len + 1) |i| {
        const v = if (i < d.len) d[i] - '0' else check;
        for (0..5) |k| try bars.append(a, if ((patterns[v] >> @intCast(4 - k)) & 1 == 1) full_bar else half);
    }
    try bars.append(a, full_bar);
    return .{ .bars = bars.items, .text = d };
}

/// Royal Mail 4-State Customer Code: letters and digits, each four bars,
/// a check character, start and stop bars.
fn rm4scc(a: Allocator, data: []const u8) Error!Postal {
    const set = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    const halves = [6]u4{ 0b0011, 0b0101, 0b0110, 0b1001, 0b1010, 0b1100 };
    if (data.len > 50) return error.TooLong;
    var text: std.ArrayList(u8) = .empty;
    var bars: std.ArrayList(Bar) = .empty;
    try bars.append(a, ascender);
    var rows: usize = 0;
    var cols: usize = 0;
    const put = struct {
        fn f(al: Allocator, list: *std.ArrayList(Bar), i: usize) Error!void {
            const up = halves[i / 6];
            const down = halves[i % 6];
            for (0..4) |k| {
                const asc = (up >> @intCast(3 - k)) & 1 == 1;
                const desc = (down >> @intCast(3 - k)) & 1 == 1;
                try list.append(al, if (asc and desc) full_bar else if (asc) ascender else if (desc) descender else tracker);
            }
        }
    }.f;
    for (data) |c0| {
        if (c0 == ' ') continue;
        const c = std.ascii.toUpper(c0);
        const i = std.mem.indexOfScalar(u8, set, c) orelse return error.InvalidData;
        try text.append(a, c);
        rows += i / 6 + 1;
        cols += i % 6 + 1;
        try put(a, &bars, i);
    }
    if (text.items.len == 0) return error.InvalidData;
    try put(a, &bars, (rows + 5) % 6 * 6 + (cols + 5) % 6);
    try bars.append(a, full_bar);
    return .{ .bars = bars.items, .text = text.items };
}

/// Australia Post 4-state: the format control code of the type, the
/// 8-digit delivery point identifier, customer information (digits, or
/// letters, digits, space and '#') and Reed-Solomon parity over GF(64).
fn ausPost(a: Allocator, data: []const u8, fcc: []const u8, info_bars: usize) Error!Postal {
    const n_table = [10]*const [2]u8{ "00", "01", "02", "10", "11", "12", "20", "21", "22", "30" };
    const c_set = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz #";
    const c_table = [64]*const [3]u8{
        "222", "300", "301", "302", "310", "311", "312", "320", "321", "322",
        "000", "001", "002", "010", "011", "012", "020", "021", "022", "100",
        "101", "102", "110", "111", "112", "120", "121", "122", "200", "201",
        "202", "210", "211", "212", "220", "221", "023", "030", "031", "032",
        "033", "103", "113", "123", "130", "131", "132", "133", "203", "213",
        "223", "230", "231", "232", "233", "303", "313", "323", "330", "331",
        "332", "333", "003", "013",
    };
    if (data.len > 64) return error.TooLong;
    if (data.len < 8 or !allDigits(data[0..8])) return error.InvalidData;
    const info = data[8..];
    var v: std.ArrayList(u8) = .empty; // bar values 0-3
    for (fcc) |c| try v.appendSlice(a, n_table[c - '0']);
    for (data[0..8]) |c| try v.appendSlice(a, n_table[c - '0']);
    if (allDigits(info)) {
        for (info) |c| try v.appendSlice(a, n_table[c - '0']);
    } else for (info) |c| {
        try v.appendSlice(a, c_table[std.mem.indexOfScalar(u8, c_set, c) orelse return error.InvalidData]);
    }
    if (v.items.len > 20 + info_bars) return error.TooLong;
    try v.appendNTimes(a, '3', 20 + info_bars - v.items.len);
    for (v.items) |*x| x.* -= '0';
    // Reed-Solomon over bar triples.
    const syms = try a.alloc(u16, v.items.len / 3);
    for (syms, 0..) |*sym, i| sym.* = @as(u16, v.items[3 * i]) * 16 + v.items[3 * i + 1] * 4 + v.items[3 * i + 2];
    const F = Gf2m(6, 0x43);
    var parity: [4]u16 = undefined;
    F.remainder(syms, try F.generator(a, 4), &parity);
    for (parity) |p| for (0..3) |k| try v.append(a, @intCast((p >> @intCast(4 - 2 * k)) & 3));
    var bars: std.ArrayList(Bar) = .empty;
    const bar = [4]Bar{ full_bar, ascender, descender, tracker };
    try bars.appendSlice(a, &.{ ascender, tracker });
    for (v.items) |x| try bars.append(a, bar[x]);
    try bars.appendSlice(a, &.{ ascender, tracker });
    return .{ .bars = bars.items, .text = data };
}

/// USPS Intelligent Mail: the ten 13-bit characters of a tracking code
/// (20 digits) and routing code (0, 5, 9 or 11 digits).
fn imbChars(tracking: []const u8, routing: []const u8) Error![10]u16 {
    if (tracking.len != 20 or tracking[1] > '4') return error.InvalidData;
    if (!allDigits(tracking) or !allDigits(routing)) return error.InvalidData;
    const r: u128 = if (routing.len == 0) 0 else std.fmt.parseInt(u128, routing, 10) catch return error.InvalidData;
    var v: u128 = switch (routing.len) {
        0 => 0,
        5 => r + 1,
        9 => r + 100000 + 1,
        11 => r + 1000000000 + 100000 + 1,
        else => return error.InvalidData,
    };
    v = v * 10 + (tracking[0] - '0');
    v = v * 5 + (tracking[1] - '0');
    for (tracking[2..]) |c| v = v * 10 + (c - '0');
    // Frame check sequence: CRC-11 over the 102 bits, as 13 bytes.
    var fcs: u16 = 0x7FF;
    for (0..13) |k| {
        const byte: u16 = @intCast((v >> @intCast(8 * (12 - k))) & 0xFF);
        var data: u16 = byte << 3;
        for (0..8) |b| {
            if (k == 0 and b < 2) {
                data <<= 1;
                continue;
            }
            fcs = if ((fcs ^ data) & 0x400 != 0) (fcs << 1) ^ 0x0F35 else fcs << 1;
            fcs &= 0x7FF;
            data <<= 1;
        }
    }
    var cw: [10]u32 = undefined;
    cw[9] = @intCast(v % 636);
    v /= 636;
    var i: usize = 9;
    while (i > 0) {
        i -= 1;
        cw[i] = @intCast(v % 1365);
        v /= 1365;
    }
    cw[9] *= 2;
    if (fcs & 0x400 != 0) cw[0] += 659;
    var chars: [10]u16 = undefined;
    for (cw, 0..) |c, k| {
        chars[k] = if (c < 1287) imb_tables.five[c] else imb_tables.two[c - 1287];
        if ((fcs >> @intCast(k)) & 1 == 1) chars[k] = ~chars[k] & 0x1FFF;
    }
    return chars;
}

/// The 13-bit characters with five and with two bits set, in the
/// order USPS-B-3200 builds them.
const imb_tables = blk: {
    @setEvalBranchQuota(200000);
    break :blk .{ .five = nOf13(5, 1287), .two = nOf13(2, 78) };
};

fn nOf13(comptime n: u4, comptime len: usize) [len]u16 {
    var t: [len]u16 = undefined;
    var lo: usize = 0;
    var hi: usize = len - 1;
    for (0..8192) |c| {
        if (@popCount(@as(u13, c)) != n) continue;
        const r: u16 = @bitReverse(@as(u13, c));
        if (r < c) continue;
        if (r == c) {
            t[hi] = c;
            hi -%= 1;
        } else {
            t[lo] = c;
            t[lo + 1] = r;
            lo += 2;
        }
    }
    return t;
}

/// Per bar: the character and bit of its descender, then of its
/// ascender (USPS-B-3200 bar-to-character table).
const imb_bars = [65][4]u8{
    .{ 7, 2, 4, 3 },  .{ 1, 10, 0, 0 },  .{ 9, 12, 2, 8 }, .{ 5, 5, 6, 11 }, .{ 8, 9, 3, 1 },
    .{ 0, 1, 5, 12 }, .{ 2, 5, 1, 8 },   .{ 4, 4, 9, 11 }, .{ 6, 3, 8, 10 }, .{ 3, 9, 7, 6 },
    .{ 5, 11, 1, 4 }, .{ 8, 5, 2, 12 },  .{ 9, 10, 0, 2 }, .{ 7, 1, 6, 7 },  .{ 3, 6, 4, 9 },
    .{ 0, 3, 8, 6 },  .{ 6, 4, 2, 7 },   .{ 1, 1, 9, 9 },  .{ 7, 10, 5, 2 }, .{ 4, 0, 3, 8 },
    .{ 6, 2, 0, 4 },  .{ 8, 11, 1, 0 },  .{ 9, 8, 3, 12 }, .{ 2, 6, 7, 7 },  .{ 5, 1, 4, 10 },
    .{ 1, 12, 6, 9 }, .{ 7, 3, 8, 0 },   .{ 5, 8, 9, 7 },  .{ 4, 6, 2, 10 }, .{ 3, 4, 0, 5 },
    .{ 8, 4, 5, 7 },  .{ 7, 11, 1, 9 },  .{ 6, 0, 9, 6 },  .{ 0, 6, 4, 8 },  .{ 2, 1, 3, 2 },
    .{ 5, 9, 8, 12 }, .{ 4, 11, 6, 1 },  .{ 9, 5, 7, 4 },  .{ 3, 3, 1, 2 },  .{ 0, 7, 2, 0 },
    .{ 1, 3, 4, 1 },  .{ 6, 10, 3, 5 },  .{ 8, 7, 9, 4 },  .{ 2, 11, 5, 6 }, .{ 0, 8, 7, 12 },
    .{ 4, 2, 8, 1 },  .{ 5, 10, 3, 0 },  .{ 9, 3, 0, 9 },  .{ 6, 5, 2, 4 },  .{ 7, 8, 1, 7 },
    .{ 5, 0, 4, 5 },  .{ 2, 3, 0, 10 },  .{ 6, 12, 9, 2 }, .{ 3, 11, 1, 6 }, .{ 8, 8, 7, 9 },
    .{ 5, 4, 0, 11 }, .{ 1, 5, 2, 2 },   .{ 9, 1, 4, 12 }, .{ 8, 3, 6, 6 },  .{ 7, 0, 3, 7 },
    .{ 4, 7, 7, 5 },  .{ 0, 12, 1, 11 }, .{ 2, 9, 9, 0 },  .{ 6, 8, 5, 3 },  .{ 3, 10, 8, 2 },
};

fn intelligentMail(a: Allocator, data: []const u8) Error!Postal {
    const d = try postalDigits(a, data);
    if (d.len < 20) return error.InvalidData;
    const chars = try imbChars(d[0..20], d[20..]);
    const bars = try a.alloc(Bar, 65);
    for (bars, imb_bars) |*b, m| {
        const desc = (chars[m[0]] >> @intCast(m[1])) & 1 == 1;
        const asc = (chars[m[2]] >> @intCast(m[3])) & 1 == 1;
        b.* = if (asc and desc) full_bar else if (asc) ascender else if (desc) descender else tracker;
    }
    return .{ .bars = bars, .text = d };
}

/// Facing Identification Marks A to E: nine positions, a bar or none.
fn fim(a: Allocator, data: []const u8) Error!Linear {
    const t = std.mem.trim(u8, data, " ");
    if (t.len != 1) return error.InvalidData;
    const marks = [5]u9{ 0b110010011, 0b101101101, 0b110101011, 0b111010111, 0b101000101 };
    const i = std.ascii.toUpper(t[0]) -% 'A';
    if (i >= marks.len) return error.InvalidData;
    var b: Bars = .{ .a = a };
    var gap: f64 = 0;
    for (0..9) |k| {
        if ((marks[i] >> @intCast(8 - k)) & 1 == 1) {
            if (k > 0) try b.elem(gap, false);
            try b.elem(1, false);
            gap = 1;
        } else gap += 2;
    }
    return b.finish(&.{}, 0);
}

// Tests

const testing = std.testing;

/// A linear symbol as modules, '1' dark (wide elements must be whole).
fn testModules(a: Allocator, l: Linear) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (l.widths, 0..) |w, i| try out.appendNTimes(a, if (i % 2 == 0) '1' else '0', @intFromFloat(w));
    return out.items;
}

/// A stacked symbol's rows, each once, with its height after a colon.
fn testRows(a: Allocator, st: Stacked) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (st.rows, 0..) |row, i| {
        if (i > 0) try out.append(a, '/');
        for (row.dark) |d| try out.append(a, if (d) '1' else '0');
        try out.print(a, ":{d}", .{row.height});
    }
    return out.items;
}

fn testGrid(a: Allocator, m: Matrix) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..m.height) |y| {
        if (y > 0) try out.append(a, '/');
        for (0..m.width) |x| try out.append(a, if (m.at(x, y)) '1' else '0');
    }
    return out.items;
}

test "kinds and checksums by their XFA names" {
    try testing.expectEqual(Kind.code3Of9extended, kindFromXfa("CODE3OF9EXTENDED").?);
    try testing.expectEqual(Kind.QRCode, kindFromXfa(" qrcode ").?);
    try testing.expectEqual(Kind.upcAadd5, kindFromXfa("upcAadd5").?);
    try testing.expect(kindFromXfa("nope") == null);
    try testing.expect(kindFromXfa("rfid") == null);
    try testing.expectEqual(Kind.rss14Expanded, kindFromXfa("RSS14expanded").?);
    try testing.expectEqual(UpsMode.secure_symbol, upsModeFromXfa("secureSymbol"));
    try testing.expectEqual(UpsMode.us_carrier, upsModeFromXfa(""));
    try testing.expectEqual(Checksum.mod10_1_mod11_1, checksumFromXfa("1mod10_1mod11"));
    try testing.expectEqual(Checksum.mod10_2, checksumFromXfa("2MOD10"));
    try testing.expectEqual(Checksum.auto, checksumFromXfa("bogus"));
}

test "check digits" {
    try testing.expectEqual(@as(u8, 7), gs1Check("590123412345"));
    try testing.expectEqual(@as(u8, 2), gs1Check("03600029145"));
    try testing.expectEqual(@as(u8, 3), luhn("7992739871"));
    // Every digit changed changes the check digit.
    var buf = "590123412345".*;
    for (0..buf.len) |i| {
        const orig = buf[i];
        for ("0123456789") |d| {
            if (d == orig) continue;
            buf[i] = d;
            try testing.expect(gs1Check(&buf) != 7);
        }
        buf[i] = orig;
    }
}

test "EAN-13, UPC-A and Code 128 known modules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The same modules from zint.
    const ean = (try encode(a, .ean13, "590123412345", .{})).linear;
    try testing.expectEqualStrings("10100010110100111011001100100110111101001110101010110011011011001000010101110010011101000100101", try testModules(a, ean));
    try testing.expectEqualStrings("5", ean.text[0].text);
    try testing.expectEqualStrings("901234", ean.text[1].text);
    try testing.expectEqualStrings("123457", ean.text[2].text);
    try testing.expectEqual(@as(usize, 30), ean.guard.len);
    const ean2 = (try encode(a, .ean13, "5901234123457", .{})).linear;
    try testing.expectEqualStrings(try testModules(a, ean), try testModules(a, ean2));
    try testing.expectError(error.InvalidData, encode(a, .ean13, "5901234123458", .{}));
    const upc = (try encode(a, .upcA, "036000291452", .{})).linear;
    try testing.expectEqualStrings("10100011010111101010111100011010001101000110101010110110011101001100110101110010011101101100101", try testModules(a, upc));
    const c128 = (try encode(a, .code128, "Wikipedia", .{})).linear;
    try testing.expectEqualStrings("11010010000111010001101000011010011000010010100001101001010011110010110010000100001001101000011010010010110000111100100101100011101011", try testModules(a, c128));
}

test "Code 128 picks the shortest code sets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var syms: [10]u16 = undefined;
    for ("1234567890", 0..) |c, i| syms[i] = c;
    // Start C and five digit pairs.
    try testing.expectEqualSlices(u8, &.{ 105, 12, 34, 56, 78, 90 }, try code128Values(a, &syms, null));
    // A control character and lower case: a shift, not two latches.
    const mixed = [_]u16{ 'a', 1, 'b' };
    try testing.expectEqualSlices(u8, &.{ 104, 65, 98, 65, 66 }, try code128Values(a, &mixed, null));
    // Code 128A, B and C keep to their set while the data allows.
    const c = [_]u16{ '1', '2', 'a', '3', '4' };
    try testing.expectEqualSlices(u8, &.{ 105, 12, 100, 65, 99, 34 }, try code128Values(a, &c, 2));
    const b = [_]u16{ '1', '2', '3', '4' };
    try testing.expectEqualSlices(u8, &.{ 104, 17, 18, 19, 20 }, try code128Values(a, &b, 1));
}

test "QR Code 1-M codewords (ISO/IEC 18004 annex I) and modules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = [_]u8{ 0x10, 0x20, 0x0C, 0x56, 0x61, 0x80, 0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11 };
    const cw = try qrInterleave(a, &data, 1, 1);
    try testing.expectEqualSlices(u8, &(data ++ [_]u8{ 165, 36, 212, 193, 237, 54, 199, 135, 44, 85 }), cw);
    // The same symbol from Nayuki's QR Code generator (mask 0).
    const m = (try encode(a, .QRCode, "01234567", .{ .ec_level = 1 })).matrix;
    try testing.expectEqual(@as(u32, 21), m.width);
    try testing.expectEqualStrings("111111100011101111111/100000101110001000001/101110100110001011101/101110100101101011101/101110101101101011101/100000100001001000001/111111101010101111111/000000000000000000000/101010100010100010010/110100001011010100010/000110111011011101110/110011010101110110010/001001110111011100001/000000001010001000010/111111100000100010001/100000100010001001011/101110101110101011101/101110100101010101110/101110101101011100101/100000100001110111000/111111101001011100101", try testGrid(a, m));
}

test "QR Code capacity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const digits = try a.alloc(u8, 7090);
    @memset(digits, '7');
    const m = (try encode(a, .QRCode, digits[0..7089], .{})).matrix;
    try testing.expectEqual(@as(u32, 177), m.width);
    try testing.expectError(error.TooLong, encode(a, .QRCode, digits, .{}));
    try testing.expectError(error.TooLong, encode(a, .QRCode, digits[0..3058], .{ .ec_level = 3 }));
}

test "Data Matrix known modules and sizes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The same symbol from zint.
    const m = (try encode(a, .dataMatrix, "123456", .{})).matrix;
    try testing.expectEqualStrings("1010101010/1100101101/1100000100/1100011101/1100001000/1000001111/1110110000/1111011001/1001110100/1111111111", try testGrid(a, m));
    const r = (try encode(a, .dataMatrix, "ABC", .{ .data_rows = 8, .data_columns = 18 })).matrix;
    try testing.expectEqual(@as(u32, 18), r.width);
    try testing.expectEqual(@as(u32, 8), r.height);
    const big = try a.alloc(u8, 3117);
    @memset(big, '1');
    try testing.expectEqual(@as(u32, 144), (try encode(a, .dataMatrix, big[0..3116], .{})).matrix.width);
    try testing.expectError(error.TooLong, encode(a, .dataMatrix, big, .{}));
}

test "Reed-Solomon check codewords are codewords" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // GF(929): the codeword polynomial vanishes at 3^1 .. 3^k.
    const data = [_]u16{ 5, 453, 178, 121, 239, 900, 900 };
    for ([_]usize{ 2, 8, 64 }) |k| {
        const ec = try pdfEcc(a, &data, k);
        for (1..k + 1) |i| {
            var x: u32 = 1;
            for (0..i) |_| x = x * 3 % 929;
            var acc: u32 = 0;
            for (data) |d| acc = (acc * x + d) % 929;
            for (ec) |e| acc = (acc * x + e) % 929;
            try testing.expectEqual(@as(u32, 0), acc);
        }
    }
    // GF(256), Data Matrix: roots 2^1 .. 2^k.
    const msg = "Data Matrix";
    const gen = try Dm.generator(a, 10, 1);
    var rem: [10]u8 = undefined;
    Dm.remainder(msg, gen, &rem);
    for (1..11) |i| {
        const x = Dm.pow2(i);
        var acc: u8 = 0;
        for (msg) |d| acc = Dm.mul(acc, x) ^ d;
        for (rem) |e| acc = Dm.mul(acc, x) ^ e;
        try testing.expectEqual(@as(u8, 0), acc);
    }
}

test "PDF417 compaction" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Text: "PDF" in Alpha is 15, 3, 5 -> 15*30+3, 5*30+29 (padded).
    try testing.expectEqualSlices(u16, &.{ 453, 179 }, try pdfCodewords(a, "PDF"));
    // Numeric: 13 digits latch to numeric compaction.
    const n = try pdfCodewords(a, "1234567890123");
    try testing.expectEqual(@as(u16, pdf_numeric_latch), n[0]);
    // Six bytes are five codewords after latch 924.
    const b = try pdfCodewords(a, "\x00\x01\x02\x80\x81\xff");
    try testing.expectEqual(@as(u16, pdf_byte_latch6), b[0]);
    try testing.expectEqual(@as(usize, 6), b.len);
    const m = (try encode(a, .pdf417, "PDF417", .{ .data_columns = 2, .ec_level = 1 })).matrix;
    try testing.expectEqual(@as(u32, 69 + 2 * 17), m.width);
    const t = (try encode(a, .pdf417, "PDF417", .{ .data_columns = 2, .truncate = true })).matrix;
    try testing.expectEqual(@as(u32, 35 + 2 * 17), t.width);
}

/// Postal bars as letters: F full, A ascender, D descender, T tracker.
fn testBars(a: Allocator, p: Postal) ![]const u8 {
    const out = try a.alloc(u8, p.bars.len);
    for (p.bars, out) |b, *c| {
        const top = b.top < 0.1;
        const bottom = b.bottom > 0.9;
        c.* = if (top and bottom) 'F' else if (top) 'A' else if (bottom) 'D' else 'T';
    }
    return out;
}

test "postal bars" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The same bars from zint.
    try testing.expectEqualStrings("AFTFTFDTADTAFDTFAFTADTFADTDAFDADAADDAF", try testBars(a, (try encode(a, .postUKRM4SCC, "SN34RD1A", .{})).postal));
    try testing.expectEqualStrings("FDDDFFDDFDFDDFFDDFDDFDFDFDDFDFDF", try testBars(a, (try encode(a, .postUSStandard, "12345", .{})).postal));
    try testing.expectEqualStrings("ATFAFAAFTFTFDDDAADFDFFTTFDADATAFTFDAT", try testBars(a, (try encode(a, .postAUSStandard, "39987520", .{})).postal));
    try testing.expectEqual(@as(usize, 52), (try encode(a, .postAUSCust2, "39987520abc", .{})).postal.bars.len);
    try testing.expectEqual(@as(usize, 67), (try encode(a, .postAUSCust3, "39987520123", .{})).postal.bars.len);
    try testing.expectError(error.InvalidData, encode(a, .postUS5Zip, "1234", .{}));
    try testing.expectError(error.InvalidData, encode(a, .postAUSStandard, "3998752", .{}));
    // USPS-B-3200's example.
    try testing.expectEqualStrings("AADTFFDFTDADTAADAATFDTDDAAADDTDTTDAFADADDDTFFFDDTTTADFAAADFTDAADA", try testBars(a, (try encode(a, .postUSIMB, "01234567094987654321-01234567891", .{})).postal));
    try testing.expectError(error.InvalidData, encode(a, .postUSIMB, "05234567094987654321", .{}));
    try testing.expectError(error.InvalidData, encode(a, .postUSIMB, "01234567094987654321-1234", .{}));
    const f = (try encode(a, .fim, "a", .{})).linear;
    try testing.expectEqualStrings("10100000100000101", try testModules(a, f));
}

test "Aztec Code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // ISO/IEC 24778's example message; the same symbol from zint.
    const m = (try encode(a, .aztec, "Code 2D!", .{})).matrix;
    try testing.expectEqualStrings("000110001100000/000000110000010/101100001000101/011111111111100/111100000001101/000101111101100/100101000101111/001101010101001/001101000101010/010101111101001/100100000001011/100111111111101/010001100010010/011000011011010/111001101100000", try testGrid(a, m));
    // Full-range symbols have a reference grid: 32 layers are 151 modules.
    const big = try a.alloc(u8, 3833);
    @memset(big, '7');
    try testing.expectEqual(@as(u32, 151), (try encode(a, .aztec, big[0..3832], .{})).matrix.width);
    try testing.expectError(error.TooLong, encode(a, .aztec, big, .{}));
}

test "GS1 DataBar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The same modules from zint, without its leading and trailing spaces.
    const omni = (try encode(a, .rss14, "0950110153000", .{})).linear;
    try testing.expectEqualStrings("10000010100000101000111111110010111101101011100100011011011000101111110000011001110110111001101", try testModules(a, omni));
    try testing.expectEqualStrings("(01)09501101530003", omni.text[0].text);
    try testing.expectError(error.InvalidData, encode(a, .rss14, "09501101530004", .{}));
    const ltd = (try encode(a, .rss14Limited, "(01)09501101530003", .{})).linear;
    try testing.expectEqualStrings("1011000011001111011010100010010101011101001010010001011011001001110011101", try testModules(a, ltd));
    try testing.expectError(error.InvalidData, encode(a, .rss14Limited, "2001234567890", .{}));
    const stk = (try encode(a, .rss14Stacked, "0950110153000", .{})).stacked;
    try testing.expectEqualStrings("01000001010000010100011111111001011110110101110010:5/" ++
        "00001100101101101010100001010100100001001010100000:1/" ++
        "10100011011011000101111110000011001110110111001101:7", try testRows(a, stk));
    const so = (try encode(a, .rss14StackedOmni, "0950110153000", .{})).stacked;
    const h = try testRows(a, so);
    try testing.expectEqual(@as(usize, 5), so.rows.len);
    try testing.expectEqualStrings("00001110101111101010100000000100100001001010000000:1/" ++
        "00000101010101010101010101010101010101010101010000:1/" ++
        "00001100100100111010000001010100110001001000110000:1", h[54 .. 54 + 3 * 53 - 1]);
    // Expanded: method 1, and the compressed weight and date of method
    // 12; the same modules from zint.
    const exp = (try encode(a, .rss14Expanded, "(01)98898765432106(3202)012345(15)991231", .{})).linear;
    try testing.expectEqualStrings("1001000011000110110111111110000101110000110010100011010000001100010101111110000111010011100000010010100111110111001100011111100001011101100000100100100011110010110001011111111001110001101111010000101", try testModules(a, exp));
    try testing.expectEqualStrings("(01)98898765432106(3202)012345(15)991231", exp.text[0].text);
    const gp = (try encode(a, .rss14Expanded, "(10)ABc-12(21)x", .{})).linear;
    try testing.expectEqualStrings("10001001110000101101111111100001010100010000011000101111110011110101011111000000110111110011010111101110010111001111000111111000010100100000111101001100100110100000010111111110011100111101111101011000100001110110010001111000000101", try testModules(a, gp));
    try testing.expectError(error.InvalidData, encode(a, .rss14Expanded, "(01)98898765432107", .{}));
    try testing.expectError(error.InvalidData, encode(a, .rss14Expanded, "(10)A#B", .{}));
    try testing.expectError(error.TooLong, encode(a, .rss14Expanded, "(10)" ++ @as([60]u8, @splat('A')), .{}));
}

test "Code 49" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The same rows from zint, between bars a module high.
    const st = (try encode(a, .code49, "MULTIPLE ROWS IN CODE 49", .{})).stacked;
    const bar = @as([70]u8, @splat('1')) ++ ":1";
    try testing.expectEqualStrings(bar ++ "/1011111011001011101011100110000110111101011011111010111101000100001111:10/" ++
        bar ++ "/1010100001000010001001111000101110100110001111010010001011100011001111:10/" ++
        bar ++ "/1011001100000101101101110111000010110010110000111011101011110001101111:10/" ++
        bar ++ "/1010011001100100001111010010001100101011101111110011010001001111101111:10/" ++
        bar ++ "/1011001111001011101000000101001110111110111010001011010001101111101111:10/" ++ bar, try testRows(a, st));
    const two = (try encode(a, .code49, "A", .{})).stacked;
    try testing.expectEqual(@as(usize, 5), two.rows.len);
    const second = try testRows(a, .{ .width = 70, .rows = two.rows[1..2], .quiet = 0 });
    try testing.expectEqualStrings("1011100011001001001100111100101110110011110010111011101011000011101111", second[0..70]);
    try testing.expectError(error.InvalidData, encode(a, .code49, "caf\xe9", .{}));
    try testing.expectError(error.TooLong, encode(a, .code49, &@as([49]u8, @splat('a')), .{}));
}

test "MaxiCode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Row = struct {
        fn of(m: *const maxicode.Modules, r: usize) [30]u8 {
            var out: [30]u8 = undefined;
            for (&out, 0..) |*c, x| c.* = if (m[r * 30 + x]) '1' else '0';
            return out;
        }
        fn dark(m: *const maxicode.Modules) usize {
            var n: usize = 0;
            for (m) |d| n += @intFromBool(d);
            return n;
        }
    };
    // Mode 4; the same modules from zint.
    const m4 = (try encode(a, .maxicode, "MaxiCode (19 chars)", .{})).maxicode;
    try testing.expectEqualStrings("000111011111010000001010110111", &Row.of(m4, 0));
    try testing.expectEqualStrings("101101010001110001000000110110", &Row.of(m4, 1));
    try testing.expectEqualStrings("000000001000000000001000000010", &Row.of(m4, 16));
    try testing.expectEqual(@as(usize, 366), Row.dark(m4));
    // A UPS structured carrier message, mode 2 (zint given its primary
    // message and the header's version).
    const ups = "[)>\x1e01\x1d96152382802\x1d840\x1d001\x1d1Z12345678\x1dUPSN\x1e\x04";
    const m2 = (try encode(a, .upsMaxicode, ups, .{})).maxicode;
    try testing.expectEqualStrings("110101110110111110111111101111", &Row.of(m2, 0));
    try testing.expectEqualStrings("010101010111000011011000010010", &Row.of(m2, 1));
    try testing.expectEqualStrings("110110110001001010100110011001", &Row.of(m2, 2));
    try testing.expectEqual(@as(usize, 396), Row.dark(m2));
    // The same data in standardSymbol mode is mode 4: other modules.
    const s4 = (try encode(a, .upsMaxicode, ups, .{ .ups_mode = .standard_symbol })).maxicode;
    try testing.expect(!std.mem.eql(bool, m2, s4));
    try testing.expectError(error.TooLong, encode(a, .maxicode, &@as([140]u8, @splat('a')), .{}));
}

test "hostile input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const huge = try a.alloc(u8, 100 * 1024);
    @memset(huge, '1');
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var buf: [600]u8 = undefined;
    const option_sets = [_]Options{
        .{},
        .{ .checksum = .mod10_1_mod11_1, .print_check_digit = true },
        .{ .ec_level = 99, .data_rows = 100000, .data_columns = 100000, .wide_ratio = std.math.nan(f64) },
        .{ .ec_level = 8, .data_rows = 0, .data_columns = 1, .row_column_ratio = -1, .wide_ratio = -5, .truncate = true },
        .{ .start_char = 0, .end_char = 255, .wide_ratio = std.math.inf(f64), .row_column_ratio = std.math.inf(f64) },
    };
    for (std.meta.tags(Kind)) |k| {
        try testing.expectError(error.InvalidData, encode(a, k, "", .{}));
        try testing.expectError(error.TooLong, encode(a, k, huge, .{}));
        for (0..40) |round| {
            const len = rnd.intRangeAtMost(usize, 1, if (round < 30) 40 else buf.len);
            for (buf[0..len]) |*c| c.* = switch (round % 4) {
                0 => rnd.intRangeAtMost(u8, '0', '9'),
                1 => rnd.intRangeAtMost(u8, 32, 126),
                2 => rnd.int(u8),
                else => "0123456789 +-()A"[rnd.uintLessThan(usize, 16)],
            };
            const sym = encode(a, k, buf[0..len], option_sets[round % option_sets.len]) catch |e| switch (e) {
                error.InvalidData, error.TooLong => continue,
                error.OutOfMemory => return e,
            };
            switch (sym) {
                .linear => |l| {
                    try testing.expect(l.widths.len % 2 == 1);
                    for (l.widths) |w| try testing.expect(w >= 1 and w <= 10);
                    try testing.expect(l.guard.len == 0 or l.guard.len == (l.widths.len + 1) / 2);
                },
                .matrix => |m| try testing.expectEqual(@as(usize, m.width) * m.height, m.dark.len),
                .stacked => |st| for (st.rows) |row| {
                    try testing.expectEqual(@as(usize, st.width), row.dark.len);
                    try testing.expect(row.height >= 1);
                },
                .maxicode => {},
                .postal => |p| for (p.bars) |bar| try testing.expect(bar.top >= 0 and bar.top < bar.bottom and bar.bottom <= 1),
            }
        }
    }
}
