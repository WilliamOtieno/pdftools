//! HTJ2K block decoder (ITU-T T.814 | ISO/IEC 15444-15, clause 7): the HT
//! cleanup, SigProp and MagRef passes of one HT set of a code-block, with
//! the CxtVLC tables of Annex C. jpx.zig parses the packets, splits the
//! code-block data into HT segments and picks the HT set (Annex B).
//!
//! The input is untrusted: every byte-stream reads padding past its end
//! (as clause 7.1 does for the MagSgn and SigProp streams), a codeword that
//! matches no table entry or an exponent bound that cannot fit 63 bits ends
//! the code-block, and whatever was decoded so far is kept.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// CxtVLC_table_0 (Annex C), one entry per codeword: c | rho << 3 | uoff << 7 |
/// ek << 8 | e1 << 12 | w << 16 | lw << 23.
const cxt_vlc_0 = [_]u32{
    0x2060008, 0x3BF1188, 0x1800010, 0x3FF2290, 0x2910018, 0x3DF2298, 0x39F1398, 0x1820020,
    0x31344A0, 0x28E0028, 0x32344A8, 0x38F15A8, 0x3030030, 0x3EF00B0, 0x3AF0038, 0x3CF22B8,
    0x30D02B8, 0x1840040, 0x33D88C0, 0x31D0048, 0x32D00C8, 0x2810050, 0x33588D0, 0x3F72AD0,
    0x3B70058, 0x3D711D8, 0x30901D8, 0x29E0060, 0x397CCE0, 0x3154CE0, 0x3258CE0, 0x3E70068,
    0x3A711E8, 0x3C745E8, 0x3878DE8, 0x3FB0070, 0x3CB22F0, 0x3058AF0, 0x3BB4EF0, 0x3DB0078,
    0x39B99F8, 0x3EBABF8, 0x3ABCFF8, 0x3398FF8, 0x3F36EF8, 0x3192EF8, 0x38B5FF8, 0x3294FF8,
    0x3B31FF8, 0x1000001, 0x20E0009, 0x39F1189, 0x2060011, 0x33B2291, 0x31B0019, 0x33D0099,
    0x20A0021, 0x32B44A1, 0x30B0029, 0x33344A9, 0x3FF15A9, 0x3130031, 0x32300B1, 0x3BF0039,
    0x3DF22B9, 0x30302B9, 0x2020041, 0x31D88C1, 0x32D0049, 0x30D00C9, 0x3350051, 0x31588D1,
    0x3EF2AD1, 0x3AF0059, 0x3CF11D9, 0x31101D9, 0x2810061, 0x32588E1, 0x3054CE1, 0x38F0069,
    0x39711E9, 0x33945E9, 0x3F78DE9, 0x3B70071, 0x3D722F1, 0x3198AF1, 0x3E74EF1, 0x3870079,
    0x3298BF9, 0x3A788F9, 0x3092AF9, 0x3314EF9, 0x3C71FF9, 0x1000002, 0x20E000A, 0x31B118A,
    0x2060012, 0x3BF2292, 0x32B001A, 0x333119A, 0x3FF239A, 0x20A0022, 0x30B44A2, 0x281002A,
    0x3AF55AA, 0x31315AA, 0x32345AA, 0x3030032, 0x3DF00B2, 0x39F003A, 0x3EF22BA, 0x31113BA,
    0x3B747BA, 0x2020042, 0x3CF88C2, 0x33D004A, 0x31D00CA, 0x32D0052, 0x30D00D2, 0x38F005A,
    0x3F722DA, 0x33502DA, 0x3150062, 0x32544E2, 0x3D78CE2, 0x397006A, 0x30588EA, 0x3394CEA,
    0x3E71DEA, 0x3A70072, 0x3FB22F2, 0x31902F2, 0x3C7007A, 0x3291FFA, 0x30911FA, 0x38723FA,
    0x33147FA, 0x3BB8FFA, 0x1800003, 0x204000B, 0x33D118B, 0x28C0013, 0x3CF2293, 0x31D001B,
    0x305119B, 0x3FF239B, 0x2960023, 0x32D44A3, 0x286002B, 0x29A55AB, 0x30D15AB, 0x33545AB,
    0x3BF0033, 0x3DF44B3, 0x39F26B3, 0x3EF003B, 0x3AF66BB, 0x31546BB, 0x3F737BB, 0x32517BB,
    0x38F27BB, 0x28A0043, 0x38788C3, 0x339004B, 0x3B711CB, 0x3D789CB, 0x3190053, 0x32988D3,
    0x3972AD3, 0x3E7005B, 0x3A71BDB, 0x3C711DB, 0x30923DB, 0x3FB8BDB, 0x3310063, 0x31144E3,
    0x3BB8CE3, 0x3DB006B, 0x39B99EB, 0x3AB5DEB, 0x3211DEB, 0x3EBCDEB, 0x3014DEB, 0x3CB8DEB,
    0x38B0073, 0x3F34EF3, 0x39344F3, 0x33E8CF3, 0x3B32EF3, 0x3D3007B, 0x30EAAFB, 0x3E39BFB,
    0x383CFFB, 0x2928FFB, 0x3A36EFB, 0x31E5FFB, 0x2824FFB, 0x3C33FFB, 0x29C1FFB, 0x32E2FFB,
    0x1000004, 0x20E000C, 0x3BF118C, 0x2060014, 0x31B2294, 0x32B001C, 0x33D229C, 0x3FF139C,
    0x20A0024, 0x3DF44A4, 0x30B002C, 0x33300AC, 0x3130034, 0x32300B4, 0x39F003C, 0x3EF44BC,
    0x30304BC, 0x2020044, 0x31D88C4, 0x311004C, 0x3F700CC, 0x2810054, 0x3AFAAD4, 0x32D2AD4,
    0x30D8AD4, 0x3CF005C, 0x38F2BDC, 0x33500DC, 0x3150064, 0x32588E4, 0x3B74CE4, 0x3D7006C,
    0x38711EC, 0x30501EC, 0x3970074, 0x33944F4, 0x3198CF4, 0x3E72EF4, 0x3A7007C, 0x3C799FC,
    0x32919FC, 0x3FB67FC, 0x30927FC, 0x3318BFC, 0x3BB4FFC, 0x1800005, 0x29A000D, 0x3FF118D,
    0x28A0015, 0x31D2295, 0x32D001D, 0x3DF339D, 0x339239D, 0x3BF139D, 0x2920025, 0x39F44A5,
    0x30D002D, 0x33544AD, 0x3EF15AD, 0x3150035, 0x32522B5, 0x3AF46B5, 0x3CF003D, 0x3D766BD,
    0x30546BD, 0x38F37BD, 0x3F727BD, 0x3B717BD, 0x2820045, 0x31988C5, 0x326004D, 0x39788CD,
    0x3E719CD, 0x29C0055, 0x329AAD5, 0x3092AD5, 0x3318AD5, 0x3A7005D, 0x38799DD, 0x31189DD,
    0x3C73BDD, 0x3212BDD, 0x3FB1BDD, 0x3010065, 0x33E88E5, 0x3BB4CE5, 0x3DB006D, 0x3EB99ED,
    0x31E89ED, 0x39B5DED, 0x32E4DED, 0x3AB1DED, 0x3CB0075, 0x38B66F5, 0x3B3AEF5, 0x30E2EF5,
    0x3F3CEF5, 0x3368EF5, 0x3D34EF5, 0x393007D, 0x3C377FD, 0x31667FD, 0x3E357FD, 0x3A3CFFD,
    0x28C4FFD, 0x3839DFD, 0x3BDAFFD, 0x2948FFD, 0x3FD3FFD, 0x2842FFD, 0x3061FFD, 0x1800006,
    0x204000E, 0x303118E, 0x28C0016, 0x30D2296, 0x29A001E, 0x33D339E, 0x31D139E, 0x32D239E,
    0x28A0026, 0x3BF44A6, 0x335002E, 0x31511AE, 0x3FF45AE, 0x3250036, 0x3DF22B6, 0x39F46B6,
    0x3EF003E, 0x3CF66BE, 0x30546BE, 0x3AF37BE, 0x33617BE, 0x3F727BE, 0x2920046, 0x38F88C6,
    0x339004E, 0x3B711CE, 0x3D789CE, 0x3190056, 0x32922D6, 0x3978AD6, 0x3E7005E, 0x3C799DE,
    0x30919DE, 0x3A7ABDE, 0x3312BDE, 0x3FB8BDE, 0x3110066, 0x387CCE6, 0x3218CE6, 0x3BB4CE6,
    0x3DB006E, 0x3B355EE, 0x30145EE, 0x39B8CEE, 0x3EB1DEE, 0x3AB0076, 0x3CB2EF6, 0x38B22F6,
    0x3F3CEF6, 0x33E8EF6, 0x3D34EF6, 0x393007E, 0x31E66FE, 0x32EAEFE, 0x30E3FFE, 0x2822FFE,
    0x3E39BFE, 0x316CFFE, 0x3068FFE, 0x3A35FFE, 0x29C1FFE, 0x3264FFE, 0x2920007, 0x305000F,
    0x3FF118F, 0x3390017, 0x3BF2297, 0x3DF001F, 0x39F339F, 0x3EF239F, 0x3AF139F, 0x3CF0027,
    0x38F44A7, 0x3D7002F, 0x31911AF, 0x3F745AF, 0x3B70037, 0x32900B7, 0x397003F, 0x3E766BF,
    0x3A737BF, 0x3C727BF, 0x39B57BF, 0x30917BF, 0x38747BF, 0x3FB0047, 0x3BB88C7, 0x3DB004F,
    0x33100CF, 0x3D30057, 0x31122D7, 0x3EB8AD7, 0x3AB005F, 0x3CB99DF, 0x38B3BDF, 0x3F31BDF,
    0x3B3ABDF, 0x3212BDF, 0x3938BDF, 0x3E30067, 0x3A388E7, 0x3C34CE7, 0x383006F, 0x3FD99EF,
    0x3DD5DEF, 0x3011DEF, 0x3BDCDEF, 0x33E4DEF, 0x39D8DEF, 0x3ED0077, 0x3AD66F7, 0x38DAEF7,
    0x31E2EF7, 0x3CDCEF7, 0x30E8EF7, 0x3F54EF7, 0x395007F, 0x286FFFF, 0x3B5DFFF, 0x3D57FFF,
    0x29A5FFF, 0x3A5BFFF, 0x28A3FFF, 0x32E9FFF, 0x2001FFF, 0x3E5EFFF, 0x3366FFF, 0x282AFFF,
    0x20C2FFF, 0x316CFFF, 0x2048FFF, 0x2084FFF,
};

/// CxtVLC_table_1 (Annex C), one entry per codeword: c | rho << 3 | uoff << 7 |
/// ek << 8 | e1 << 12 | w << 16 | lw << 23.
const cxt_vlc_1 = [_]u32{
    0x1800008, 0x3271188, 0x1860010, 0x3172290, 0x28D0018, 0x33B0098, 0x1820020, 0x30744A0,
    0x2950028, 0x32B00A8, 0x2810030, 0x3FF00B0, 0x39F0038, 0x31B00B8, 0x1840040, 0x28588C0,
    0x2990048, 0x31300C8, 0x2890050, 0x30B88D0, 0x3BF2AD0, 0x3DF0058, 0x33300D8, 0x2910060,
    0x32388E0, 0x3EF4CE0, 0x38F0068, 0x30300E8, 0x3AF0070, 0x3CF44F0, 0x33D04F0, 0x3F70078,
    0x3B711F8, 0x31D01F8, 0x0800001, 0x2050009, 0x3FF1189, 0x2090011, 0x39F2291, 0x29D0019,
    0x3BF1199, 0x3DF2399, 0x28D0021, 0x3B744A1, 0x3030029, 0x3EF00A9, 0x3AF0031, 0x3CF00B1,
    0x38F0039, 0x3F700B9, 0x2010041, 0x39788C1, 0x30B0049, 0x3D700C9, 0x3330051, 0x3E700D1,
    0x3A70059, 0x3AB00D9, 0x3130061, 0x3C700E1, 0x3870069, 0x3FB00E9, 0x3BB0071, 0x3DB00F1,
    0x39B0079, 0x3EB44F9, 0x32304F9, 0x0800002, 0x209000A, 0x3FF118A, 0x2010012, 0x3232292,
    0x33D001A, 0x3BF229A, 0x39F139A, 0x2950022, 0x3DF44A2, 0x303002A, 0x3EF00AA, 0x3AF0032,
    0x3CF00B2, 0x38F003A, 0x39700BA, 0x2850042, 0x3F788C2, 0x3B7004A, 0x3D700CA, 0x31D0052,
    0x3FBAAD2, 0x32D2AD2, 0x3E78AD2, 0x3A7005A, 0x3C72BDA, 0x38700DA, 0x30D0062, 0x3BB00E2,
    0x3DB006A, 0x39B00EA, 0x3EB0072, 0x3AB44F2, 0x3CB04F2, 0x38B007A, 0x3F344FA, 0x3B315FA,
    0x3D327FA, 0x3938FFA, 0x1000003, 0x20A000B, 0x30B118B, 0x2020013, 0x3232293, 0x28E001B,
    0x3FF339B, 0x333239B, 0x313139B, 0x2960023, 0x3BF44A3, 0x303002B, 0x33D11AB, 0x39F45AB,
    0x31D0033, 0x3DF00B3, 0x32D003B, 0x3AF44BB, 0x31E15BB, 0x3EF27BB, 0x2860043, 0x3CF88C3,
    0x30D004B, 0x33500CB, 0x3150053, 0x32522D3, 0x38F8AD3, 0x305005B, 0x33988DB, 0x3973BDB,
    0x3192BDB, 0x3F71BDB, 0x3290063, 0x30900E3, 0x3B7006B, 0x3D744EB, 0x33104EB, 0x3E70073,
    0x3A744F3, 0x3C78CF3, 0x3EB2EF3, 0x311007B, 0x38766FB, 0x3FB37FB, 0x3BBAFFB, 0x3212FFB,
    0x3018FFB, 0x3DB8AFB, 0x39B5FFB, 0x33E1FFB, 0x3AB4FFB, 0x0800004, 0x28D000C, 0x3FF118C,
    0x2950014, 0x3BF2294, 0x3DF001C, 0x3EF009C, 0x2090024, 0x32344A4, 0x333002C, 0x39F00AC,
    0x3130034, 0x3AF00B4, 0x3CF003C, 0x3D700BC, 0x2010044, 0x38F88C4, 0x3F7004C, 0x3B700CC,
    0x31D0054, 0x39700D4, 0x3E7005C, 0x3EB00DC, 0x2850064, 0x3A7CCE4, 0x3C78CE4, 0x3874CE4,
    0x3FB006C, 0x3BB00EC, 0x3DB0074, 0x39B22F4, 0x30302F4, 0x3AB007C, 0x3CB11FC, 0x38B23FC,
    0x33D03FC, 0x1000005, 0x29E000D, 0x33B118D, 0x28A0015, 0x3BF2295, 0x31B001D, 0x30B009D,
    0x2020025, 0x32B44A5, 0x28E002D, 0x33344AD, 0x3FF15AD, 0x3130035, 0x3EF00B5, 0x323003D,
    0x3DF22BD, 0x31502BD, 0x2960045, 0x30388C5, 0x33D004D, 0x39F00CD, 0x31D0055, 0x32D00D5,
    0x30D005D, 0x3CF11DD, 0x33501DD, 0x2860065, 0x32544E5, 0x3AF8CE5, 0x305006D, 0x3F711ED,
    0x33945ED, 0x38F8DED, 0x3190075, 0x3D722F5, 0x3018AF5, 0x3B74EF5, 0x29A007D, 0x39799FD,
    0x3E75DFD, 0x3873FFD, 0x3291FFD, 0x3A767FD, 0x309CFFD, 0x3314FFD, 0x3C7AFFD, 0x3118FFD,
    0x3212FFD, 0x1800006, 0x202000E, 0x303118E, 0x20C0016, 0x33D2296, 0x31D001E, 0x30D229E,
    0x3FF139E, 0x2040026, 0x32D44A6, 0x28A002E, 0x33544AE, 0x3AF15AE, 0x3150036, 0x3BF22B6,
    0x3DF46B6, 0x325003E, 0x32922BE, 0x39F13BE, 0x3EF47BE, 0x2960046, 0x30588C6, 0x339004E,
    0x31900CE, 0x2860056, 0x38FAAD6, 0x3092AD6, 0x3CF8AD6, 0x30E005E, 0x3F72BDE, 0x3B722DE,
    0x3D78ADE, 0x3C71BDE, 0x29A0066, 0x397CCE6, 0x3E78CE6, 0x3A74CE6, 0x331006E, 0x3874DEE,
    0x3FB44EE, 0x3BB8CEE, 0x3AB1DEE, 0x3110076, 0x3DB4EF6, 0x39B44F6, 0x3EBAEF6, 0x3218EF6,
    0x3B32EF6, 0x301007E, 0x3CB33FE, 0x38B67FE, 0x3F3AFFE, 0x33E2FFE, 0x3D39BFE, 0x3E3CFFE,
    0x31E8FFE, 0x3935FFE, 0x32E4FFE, 0x3A31FFE, 0x2040007, 0x333000F, 0x313118F, 0x3230017,
    0x3FF2297, 0x303001F, 0x3BF119F, 0x3EF239F, 0x32D0027, 0x3DF44A7, 0x296002F, 0x33D11AF,
    0x39F45AF, 0x31D0037, 0x3F700B7, 0x286003F, 0x3AF47BF, 0x3CF44BF, 0x38F37BF, 0x30D17BF,
    0x3D727BF, 0x3350047, 0x3B788C7, 0x315004F, 0x3A700CF, 0x3250057, 0x32900D7, 0x29A005F,
    0x3971BDF, 0x3E711DF, 0x30523DF, 0x3FB8BDF, 0x3390067, 0x31900E7, 0x28C006F, 0x3C71DEF,
    0x38711EF, 0x30945EF, 0x39B8DEF, 0x3310077, 0x3BB2EF7, 0x3DB22F7, 0x33E8AF7, 0x38B4EF7,
    0x180007F, 0x3EBFFFF, 0x3AB7FFF, 0x3CBBFFF, 0x3113FFF, 0x32167FF, 0x301AFFF, 0x28A2FFF,
    0x31E9BFF, 0x30ECFFF, 0x2928FFF, 0x32E5FFF, 0x2821FFF, 0x29C4FFF,
};

/// Decoding table for one quad type, indexed by context << 7 | the next
/// seven VLC bits: rho | uoff << 4 | ek << 5 | e1 << 9 | length << 13, or 0
/// where no codeword matches.
const Lut = [8 * 128]u16;

fn buildLut(comptime entries: []const u32) Lut {
    @setEvalBranchQuota(200000);
    var t: Lut = @splat(0);
    for (entries) |e| {
        const c = e & 7;
        const w = (e >> 16) & 0x7F;
        const lw = (e >> 23) & 7;
        const v: u16 = @intCast(((e >> 3) & 0x1F) | ((e >> 8) & 0xFF) << 5 | lw << 13);
        var hi: u32 = 0;
        while (hi < (1 << (7 - lw))) : (hi += 1) t[c << 7 | hi << lw | w] = v;
    }
    return t;
}

const lut_first = buildLut(&cxt_vlc_0);
const lut_other = buildLut(&cxt_vlc_1);

/// Bits least significant first, forward through `data`, then `pad` bytes
/// for ever; after an FF byte only its seven low bits count (clauses 7.1.2
/// and 7.1.5: the MagSgn and SigProp byte-streams).
const Forward = struct {
    data: []const u8,
    pad: u8,
    pos: usize = 0,
    last: u8 = 0,
    acc: u64 = 0,
    n: u32 = 0,

    fn fill(r: *Forward) void {
        while (r.n <= 56) {
            var b = r.pad;
            if (r.pos < r.data.len) {
                b = r.data[r.pos];
                r.pos += 1;
            }
            const bits: u5 = if (r.last == 0xFF) 7 else 8;
            r.last = b;
            r.acc |= @as(u64, b & ((@as(u32, 1) << bits) - 1)) << @intCast(r.n);
            r.n += bits;
        }
    }

    /// The next `m` bits (at most 32) as an integer, first bit lowest.
    fn take(r: *Forward, m: u32) u64 {
        if (m == 0) return 0;
        if (r.n < m) r.fill();
        const v = r.acc & ((@as(u64, 1) << @intCast(m)) - 1);
        r.acc >>= @intCast(m);
        r.n -= m;
        return v;
    }

    fn takeWide(r: *Forward, m: u32) u64 {
        if (m <= 32) return r.take(m);
        const lo = r.take(32);
        return lo | r.take(m - 32) << 32;
    }
};

/// Bits least significant first, backward from `pos` down to `stop`, then
/// zero bytes; a byte whose seven low bits are all 1 after a byte above 8F
/// gives only those seven (clauses 7.1.4 and 7.1.6: the VLC and MagRef
/// byte-streams).
const Backward = struct {
    data: []const u8,
    pos: isize,
    stop: isize,
    last: u8,
    acc: u64 = 0,
    n: u32 = 0,

    fn fill(r: *Backward) void {
        while (r.n <= 56) {
            var b: u8 = 0;
            if (r.pos >= r.stop and r.pos >= 0) {
                b = r.data[@intCast(r.pos)];
                r.pos -= 1;
            }
            const bits: u5 = if (r.last > 0x8F and b & 0x7F == 0x7F) 7 else 8;
            r.last = b;
            r.acc |= @as(u64, b & ((@as(u32, 1) << bits) - 1)) << @intCast(r.n);
            r.n += bits;
        }
    }

    fn peek(r: *Backward, m: u5) u32 {
        if (r.n < m) r.fill();
        return @intCast(r.acc & ((@as(u64, 1) << m) - 1));
    }

    fn skip(r: *Backward, m: u32) void {
        if (r.n < m) r.fill();
        r.acc >>= @intCast(m);
        r.n -= m;
    }

    fn take(r: *Backward, m: u5) u32 {
        const v = r.peek(m);
        r.skip(m);
        return v;
    }
};

const mel_e = [13]u5{ 0, 0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 4, 5 };

/// The MEL bit-stream (clause 7.1.3) and symbol decoder (clause 7.3.3).
const Mel = struct {
    cup: []const u8,
    pos: usize,
    tmp: u8 = 0,
    bits: u4 = 0,
    k: u8 = 0,
    run: u64 = 0,
    one: bool = false,

    fn bit(m: *Mel) u32 {
        if (m.bits == 0) {
            m.bits = if (m.tmp == 0xFF) 7 else 8;
            m.tmp = 0xFF;
            if (m.pos < m.cup.len) {
                m.tmp = modDcup(m.cup, m.pos);
                m.pos += 1;
            }
        }
        m.bits -= 1;
        return (m.tmp >> @intCast(m.bits)) & 1;
    }

    fn symbol(m: *Mel) u32 {
        if (m.run == 0 and !m.one) {
            var e = mel_e[m.k];
            if (m.bit() == 1) {
                m.run = @as(u64, 1) << e;
                m.k = @min(12, m.k + 1);
            } else {
                m.run = 0;
                while (e > 0) : (e -= 1) m.run = 2 * m.run + m.bit();
                m.k -|= 1;
                m.one = true;
            }
        }
        if (m.run > 0) {
            m.run -= 1;
            return 0;
        }
        m.one = false;
        return 1;
    }
};

/// Byte `pos` of the HT cleanup segment with its last 12 bits set to 1.
fn modDcup(d: []const u8, pos: usize) u8 {
    if (pos == d.len - 1) return 0xFF;
    if (pos == d.len - 2) return d[pos] | 0x0F;
    return d[pos];
}

/// Largest code-block: 4096 samples, at most 1024 in either direction.
const max_samples = 4096;
const max_width = 1024;

/// Per-sample state: significance from the cleanup pass, the sign, and the
/// refinement indicator and value of the SigProp and MagRef passes.
const s_sig = 1;
const s_neg = 2;
const s_z = 4;
const s_r = 8;

/// Buffers for one code-block at a time, kept between blocks.
pub const Scratch = struct {
    mag: []u64 = &.{},
    state: []u8 = &.{},
    /// Significance and exponents of the last row of the previous quad
    /// row, and of the current one.
    sig_prev: []u8 = &.{},
    sig_cur: []u8 = &.{},
    e_prev: []u8 = &.{},
    e_cur: []u8 = &.{},

    pub fn deinit(s: *Scratch, gpa: Allocator) void {
        gpa.free(s.mag);
        gpa.free(s.state);
        gpa.free(s.sig_prev);
        gpa.free(s.sig_cur);
        gpa.free(s.e_prev);
        gpa.free(s.e_cur);
        s.* = .{};
    }

    fn ensure(s: *Scratch, gpa: Allocator) Allocator.Error!void {
        if (s.mag.len > 0) return;
        errdefer s.deinit(gpa);
        s.mag = try gpa.alloc(u64, max_samples);
        // (w + 2)(h + 2) with w·h at most 4096.
        s.state = try gpa.alloc(u8, max_samples + 2 * (max_samples + 1) + 4);
        s.sig_prev = try gpa.alloc(u8, max_width + 4);
        s.sig_cur = try gpa.alloc(u8, max_width + 4);
        s.e_prev = try gpa.alloc(u8, max_width + 4);
        s.e_cur = try gpa.alloc(u8, max_width + 4);
    }
};

/// One HT set of a code-block (clause 7.1): the HT cleanup segment `cup`
/// and, when `z` (Z_blk, 1 to 3) is above 1, the HT refinement segment
/// `ref`.
pub const Set = struct {
    cup: []const u8,
    ref: []const u8 = &.{},
    z: u8 = 1,
};

/// Decodes a w × h HT code-block (at most 4096 samples and 1024 wide) into
/// `out` (row-major), in the representation jpx.zig's other block decoder
/// uses: each value is the decoded magnitude with a reconstruction bit
/// appended, i.e. (2m + 1) · 2^lsb for magnitude bits m and 0 for
/// insignificant samples, negative for negative samples. `lsb` is the
/// position of the cleanup pass's least significant magnitude bit (it can
/// be negative when the caller drops bit-planes; refinement bits go one
/// below). `vsc` selects the vertically causal SigProp neighbourhood.
/// Returns the number of samples visited, for the caller's work budget.
pub fn decode(gpa: Allocator, s: *Scratch, w: u32, h: u32, set: Set, vsc: bool, lsb: i32, out: []i64) Allocator.Error!u64 {
    std.debug.assert(w > 0 and h > 0 and w <= max_width and @as(u64, w) * h <= max_samples);
    try s.ensure(gpa);
    const n: usize = @as(usize, w) * h;
    @memset(s.mag[0..n], 0);
    const stride = w + 2;
    @memset(s.state[0 .. stride * (h + 2)], 0);
    @memset(out[0..n], 0);
    cleanup(s, w, h, set.cup);
    if (set.z >= 2) {
        sigProp(s, w, h, set.ref, vsc);
        if (set.z >= 3) magRef(s, w, h, set.ref);
    }
    // Output values (clause 7.6).
    for (0..h) |y| {
        for (0..w) |x| {
            const st = s.state[(y + 1) * stride + x + 1];
            var m = s.mag[y * w + x];
            var l = lsb;
            if (st & s_z != 0 and lsb >= 1) {
                m = m << 1 | @intFromBool(st & s_r != 0);
                l -= 1;
            }
            if (m == 0) continue;
            const v = scale(m, l);
            out[y * w + x] = if (st & s_neg != 0) -v else v;
        }
    }
    return 4 * @as(u64, n);
}

/// (2m + 1) · 2^l, saturating below 2^62.
fn scale(m: u64, l: i32) i64 {
    const limit: u64 = 1 << 62;
    if (m >= limit / 2) return @intCast(limit);
    const v = 2 * m + 1;
    if (l < 0) return @intCast(v >> @intCast(@min(63, -l)));
    if (l >= 62 or v >= limit >> @intCast(l)) return @intCast(limit);
    return @intCast(v << @intCast(l));
}

/// The HT cleanup pass (clause 7.3): magnitudes and signs of the samples
/// significant at its bit-plane.
fn cleanup(s: *Scratch, w: u32, h: u32, cup: []const u8) void {
    const lcup = cup.len;
    if (lcup < 2) return;
    const scup: usize = 16 * @as(usize, cup[lcup - 1]) + (cup[lcup - 2] & 0x0F);
    if (scup < 2 or scup > @min(lcup, 4079)) return;
    const pcup = lcup - scup;
    var ms: Forward = .{ .data = cup[0..pcup], .pad = 0xFF };
    var mel: Mel = .{ .cup = cup, .pos = pcup };
    const last = modDcup(cup, lcup - 2);
    var vlc: Backward = .{ .data = cup, .pos = @as(isize, @intCast(lcup)) - 3, .stop = @intCast(pcup), .last = last };
    // The first four (or three) bits come from the high nibble.
    const nib = last >> 4;
    vlc.n = if (nib & 7 < 7) 4 else 3;
    vlc.acc = nib & ((@as(u64, 1) << @intCast(vlc.n)) - 1);

    const qw = (w + 1) / 2;
    const qh = (h + 1) / 2;
    const stride = w + 2;
    const cols = 2 * qw;
    @memset(s.sig_prev[0 .. cols + 2], 0);
    @memset(s.e_prev[0 .. cols + 2], 0);
    var qy: u32 = 0;
    while (qy < qh) : (qy += 1) {
        const first = qy == 0;
        const lut = if (first) &lut_first else &lut_other;
        @memset(s.sig_cur[0 .. cols + 2], 0);
        @memset(s.e_cur[0 .. cols + 2], 0);
        var left: u32 = 0; // rho of the quad to the left
        var qx: u32 = 0;
        while (qx < qw) : (qx += 2) {
            const pair = qx + 1 < qw;
            var q: [2]Quad = .{ .{}, .{} };
            for (0..@as(usize, if (pair) 2 else 1)) |i| {
                const x: u32 = qx + @as(u32, @intCast(i));
                // Context (clause 7.3.5) from the left quad and the row above.
                var c: u32 = undefined;
                if (first) {
                    c = ((left & 1) | (left >> 1 & 1)) + 2 * (left >> 2 & 1) + 4 * (left >> 3 & 1);
                } else {
                    const col = 2 * x; // sig_prev[col + 1] is column col
                    const nw = s.sig_prev[col];
                    const nn = s.sig_prev[col + 1];
                    const ne = s.sig_prev[col + 2];
                    const nf = s.sig_prev[col + 3];
                    c = (nw | nn) + 2 * ((left >> 2 & 1) | (left >> 3 & 1)) + 4 * (ne | nf);
                }
                if (c == 0 and mel.symbol() == 0) {
                    left = 0;
                    continue;
                }
                const e = lut[c << 7 | vlc.peek(7)];
                const len = e >> 13;
                if (len == 0) return; // no such codeword: damaged
                vlc.skip(len);
                q[i] = .{ .rho = e & 15, .uoff = e >> 4 & 1, .ek = e >> 5 & 15, .e1 = e >> 9 & 15 };
                left = q[i].rho;
            }
            // Unsigned residuals (clause 7.3.6), interleaved for the pair.
            if (first and pair and q[0].uoff == 1 and q[1].uoff == 1) {
                if (mel.symbol() == 1) {
                    const p0 = prefix(&vlc);
                    const p1 = prefix(&vlc);
                    const s0 = suffix(&vlc, p0);
                    const s1 = suffix(&vlc, p1);
                    q[0].u = 2 + p0 + s0 + 4 * extension(&vlc, s0);
                    q[1].u = 2 + p1 + s1 + 4 * extension(&vlc, s1);
                } else {
                    const p0 = prefix(&vlc);
                    if (p0 > 2) {
                        q[1].u = vlc.take(1) + 1;
                        const s0 = suffix(&vlc, p0);
                        q[0].u = p0 + s0 + 4 * extension(&vlc, s0);
                    } else {
                        const p1 = prefix(&vlc);
                        const s0 = suffix(&vlc, p0);
                        const s1 = suffix(&vlc, p1);
                        q[0].u = p0 + s0 + 4 * extension(&vlc, s0);
                        q[1].u = p1 + s1 + 4 * extension(&vlc, s1);
                    }
                }
            } else {
                var p: [2]u32 = .{ 0, 0 };
                var sf: [2]u32 = .{ 0, 0 };
                for (0..2) |i| if (q[i].uoff == 1) {
                    p[i] = prefix(&vlc);
                };
                for (0..2) |i| if (q[i].uoff == 1) {
                    sf[i] = suffix(&vlc, p[i]);
                };
                for (0..2) |i| if (q[i].uoff == 1) {
                    q[i].u = p[i] + sf[i] + 4 * extension(&vlc, sf[i]);
                };
            }
            // Exponent bounds (clause 7.3.7) and MagSgn values (7.3.8).
            for (0..@as(usize, if (pair) 2 else 1)) |i| {
                const x: u32 = qx + @as(u32, @intCast(i));
                if (q[i].rho == 0) continue;
                var kappa: u32 = 1;
                if (!first and @popCount(q[i].rho) > 1) {
                    const col = 2 * x;
                    const emax = @max(@max(s.e_prev[col], s.e_prev[col + 1]), @max(s.e_prev[col + 2], s.e_prev[col + 3]));
                    kappa = @max(1, @as(u32, emax) -| 1);
                }
                const u_bound = kappa + q[i].u;
                if (u_bound > 63) return;
                for (0..4) |j| {
                    if (q[i].rho >> @intCast(j) & 1 == 0) continue;
                    const k: u32 = q[i].ek >> @intCast(j) & 1;
                    const one: u64 = q[i].e1 >> @intCast(j) & 1;
                    const m = u_bound - k;
                    if (m == 0) continue;
                    const v = ms.takeWide(m) | one << @intCast(m);
                    const mu = (v >> 1) + 1;
                    const sx = 2 * x + @as(u32, @intCast(j >> 1));
                    const sy = 2 * qy + @as(u32, @intCast(j & 1));
                    if (j & 1 == 1) {
                        s.sig_cur[sx + 1] = 1;
                        s.e_cur[sx + 1] = @intCast(65 - @clz(mu - 1));
                    }
                    if (sx < w and sy < h) {
                        s.mag[sy * w + sx] = mu;
                        s.state[(sy + 1) * stride + sx + 1] = s_sig | @as(u8, @intCast(v & 1)) * s_neg;
                    }
                }
            }
        }
        std.mem.swap([]u8, &s.sig_prev, &s.sig_cur);
        std.mem.swap([]u8, &s.e_prev, &s.e_cur);
    }
}

const Quad = struct { rho: u32 = 0, uoff: u32 = 0, ek: u32 = 0, e1: u32 = 0, u: u32 = 0 };

fn prefix(vlc: *Backward) u32 {
    if (vlc.take(1) == 1) return 1;
    if (vlc.take(1) == 1) return 2;
    return if (vlc.take(1) == 1) 3 else 5;
}

fn suffix(vlc: *Backward, p: u32) u32 {
    if (p < 3) return 0;
    if (p == 3) return vlc.take(1);
    return vlc.take(5);
}

fn extension(vlc: *Backward, sfx: u32) u32 {
    if (sfx < 28) return 0;
    return vlc.take(4);
}

/// The HT SigProp pass (clause 7.4).
fn sigProp(s: *Scratch, w: u32, h: u32, ref: []const u8, vsc: bool) void {
    var sp: Forward = .{ .data = ref, .pad = 0 };
    const stride = w + 2;
    const st = s.state;
    var y0: u32 = 0;
    while (y0 < h) : (y0 += 4) {
        const y1 = @min(y0 + 4, h);
        var x0: u32 = 0;
        while (x0 < w) : (x0 += 4) {
            const x1 = @min(x0 + 4, w);
            for (x0..x1) |x| {
                for (y0..y1) |y| {
                    const i = (y + 1) * stride + x + 1;
                    if (st[i] & s_sig != 0) continue;
                    // Significant neighbours (the row below the stripe only
                    // without vertically causal mode), then the causal ones
                    // that became significant in this pass.
                    var any = st[i - stride - 1] | st[i - stride] | st[i - stride + 1] | st[i - 1] | st[i + 1];
                    if (!(vsc and y == y0 + 3)) any |= st[i + stride - 1] | st[i + stride] | st[i + stride + 1];
                    var mbr = any & s_sig;
                    // Causal: the column to the left (in this stripe or
                    // above it), the sample above, and the row above the
                    // stripe.
                    var causal = st[i - stride - 1] | st[i - 1];
                    if (y + 1 < y1) causal |= st[i + stride - 1];
                    causal |= st[i - stride];
                    if (y == y0) causal |= st[i - stride + 1];
                    mbr |= causal & s_r;
                    if (mbr != 0) {
                        st[i] |= s_z;
                        if (sp.take(1) == 1) st[i] |= s_r;
                    }
                }
            }
            for (x0..x1) |x| {
                for (y0..y1) |y| {
                    const i = (y + 1) * stride + x + 1;
                    if (st[i] & (s_sig | s_r) == s_r and sp.take(1) == 1) st[i] |= s_neg;
                }
            }
        }
    }
}

/// The HT MagRef pass (clause 7.5): one bit for each sample significant in
/// the cleanup pass, read backward from the end of the refinement segment.
fn magRef(s: *Scratch, w: u32, h: u32, ref: []const u8) void {
    var mr: Backward = .{ .data = ref, .pos = @as(isize, @intCast(ref.len)) - 1, .stop = 0, .last = 0xFF };
    const stride = w + 2;
    const st = s.state;
    var y0: u32 = 0;
    while (y0 < h) : (y0 += 4) {
        const y1 = @min(y0 + 4, h);
        for (0..w) |x| {
            for (y0..y1) |y| {
                const i = (y + 1) * stride + x + 1;
                if (st[i] & s_sig == 0) continue;
                st[i] |= s_z;
                if (mr.take(1) == 1) st[i] |= s_r;
            }
        }
    }
}

const testing = std.testing;

/// A 7 × 5 code-block made by scripts/j2kenc.py: the cleanup pass at
/// bit-plane 1 and both refinement passes at bit-plane 0.
const test_values = [35]i64{ 0, 3, -6, 8, 0, -10, 4, 11, 2, -7, 0, -2, -11, 3, 10, 1, 0, 1500, -3, 11, 0, 9, 0, -9, 5, -4, 0, 1, -70000, -1, -10, 4, 0, 9, 0 };
const test_cup = [_]u8{ 0x00, 0x68, 0x46, 0x12, 0xB4, 0x03, 0xB4, 0x13, 0x20, 0xC3, 0x5B, 0x44, 0xE4, 0x68, 0xFD, 0x70, 0x7F, 0xEE, 0x2F, 0x20, 0xB7, 0x2C, 0x8B, 0xC9, 0xB3, 0x3C, 0xBF, 0x00 };
const test_ref = [_]u8{ 0x02, 0x1A, 0x45, 0x94, 0xCD };

test "HT cleanup, SigProp and MagRef passes" {
    const gpa = testing.allocator;
    var s: Scratch = .{};
    defer s.deinit(gpa);
    var out: [35]i64 = undefined;
    // All three passes: magnitudes to bit-plane 0, except the samples
    // with magnitude 1 that no significant neighbour reaches.
    _ = try decode(gpa, &s, 7, 5, .{ .cup = &test_cup, .ref = &test_ref, .z = 3 }, false, 1, &out);
    for (test_values, out) |v, got| {
        const want: i64 = if (v == 0) 0 else if (v > 0) 2 * v + 1 else 2 * v - 1;
        try testing.expectEqual(want, got);
    }
    // The cleanup pass alone: magnitudes to bit-plane 1, reconstructed in
    // the middle of the interval.
    _ = try decode(gpa, &s, 7, 5, .{ .cup = &test_cup }, false, 1, &out);
    for (test_values, out) |v, got| {
        const m = @divTrunc(@as(i64, @intCast(@abs(v))), 2);
        const want: i64 = if (m == 0) 0 else (2 * m + 1) * 2;
        try testing.expectEqual(if (v < 0) -want else want, got);
    }
    // Bit-planes below the kept ones are dropped (lsb < 0).
    _ = try decode(gpa, &s, 7, 5, .{ .cup = &test_cup }, false, -2, &out);
    try testing.expectEqual(@as(i64, -((2 * 35000 + 1) >> 2)), out[28]);
}

test "HT byte-streams: stuffing and padding" {
    // MagSgn: seven bits after FF, then FF for ever.
    var f: Forward = .{ .data = &.{ 0xFF, 0x7F, 0x01 }, .pad = 0xFF };
    try testing.expectEqual(@as(u64, 0xFF), f.take(8));
    try testing.expectEqual(@as(u64, 0x7F), f.take(7));
    try testing.expectEqual(@as(u64, 0x01), f.take(8));
    try testing.expectEqual(@as(u64, 0xFFFF), f.take(16));
    // SigProp pads with zeros.
    var z: Forward = .{ .data = &.{0x80}, .pad = 0 };
    try testing.expectEqual(@as(u64, 0x80), z.takeWide(40));
    // VLC and MagRef: seven bits from a byte ending in 7F after one above
    // 8F, read backwards; zeros before the start.
    var b: Backward = .{ .data = &.{ 0x11, 0x7F, 0x90 }, .pos = 2, .stop = 0, .last = 0xFF };
    try testing.expectEqual(@as(u32, 0x90), b.take(8));
    try testing.expectEqual(@as(u32, 0x7F), b.take(7));
    try testing.expectEqual(@as(u32, 0x11), b.take(8));
    try testing.expectEqual(@as(u32, 0), b.take(16));
    // modDcup: the last byte reads as FF and the low nibble of the one
    // before it as F.
    try testing.expectEqual(@as(u8, 0xFF), modDcup(&.{ 0x12, 0x34, 0x56 }, 2));
    try testing.expectEqual(@as(u8, 0x3F), modDcup(&.{ 0x12, 0x34, 0x56 }, 1));
}

test "HT damaged segments never crash" {
    const gpa = testing.allocator;
    var s: Scratch = .{};
    defer s.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(0x48544a32);
    const rand = prng.random();
    var out: [4096]i64 = undefined;
    var cup: [300]u8 = undefined;
    var ref: [100]u8 = undefined;
    for (0..400) |i| {
        const w = 1 + rand.uintLessThan(u32, 64);
        const h = 1 + rand.uintLessThan(u32, 4096 / w);
        const nc = rand.uintLessThan(usize, cup.len);
        const nr = rand.uintLessThan(usize, ref.len);
        if (i % 2 == 0) {
            rand.bytes(cup[0..nc]);
        } else {
            // A valid cleanup segment with damage.
            @memcpy(cup[0..test_cup.len], &test_cup);
            cup[rand.uintLessThan(usize, test_cup.len)] = rand.int(u8);
        }
        rand.bytes(ref[0..nr]);
        const len = if (i % 2 == 0) nc else test_cup.len;
        const z: u8 = 1 + rand.uintLessThan(u8, 3);
        _ = try decode(gpa, &s, w, h, .{ .cup = cup[0..len], .ref = ref[0..nr], .z = z }, rand.boolean(), rand.intRangeAtMost(i32, -70, 70), out[0 .. w * h]);
    }
    // Exponent bounds past 63 bits stop the block.
    var big: [64]u8 = @splat(0);
    @memset(big[0..60], 0xFF);
    big[62] = 0x3F;
    big[63] = 0x00;
    _ = try decode(gpa, &s, 64, 64, .{ .cup = &big }, false, 0, &out);
}
