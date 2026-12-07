//! Type 1 font programs (Adobe Type 1 Font Format; PDF /FontFile): the PFB,
//! PFA and PDF forms, eexec and charstring decryption, the Private
//! dictionary (lenIV, Subrs, CharStrings) and a charstring interpreter that
//! produces glyph outlines in em units (the FontMatrix is applied).
//!
//! The interpreter also runs CFF charstrings of CharstringType 1 (see
//! `Source` and `runCharstring`), and `Outline` is the outline builder
//! shared with the CFF parser.
//!
//!   var font = try type1.Font.parse(gpa, bytes);
//!   defer font.deinit();
//!   const advance = try font.glyphPath("A", &path); // em units, y up
//!
//! Font programs are untrusted: every read is bounds-checked, subroutine
//! nesting, operand stacks, executed operators and outline points are
//! capped, and a failed glyph leaves the path as it was.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const encnames = @import("encnames.zig");

/// InvalidFont: the font program cannot be used at all. BadCharstring: one
/// glyph's charstring is malformed or exceeds a limit.
pub const Error = error{ InvalidFont, BadCharstring } || Allocator.Error;

/// Most points one glyph may add to a path.
pub const max_glyph_points = 100_000;
/// Most charstring bytes interpreted for one glyph, subroutines included
/// (bounds the work of deep subroutine trees).
pub const max_glyph_ops = 1 << 18;
/// Deepest subroutine nesting (both the Type 1 and Type 2 limit).
pub const max_subr_depth = 10;

/// Operand stack size: the spec allows 24, tolerate a little more.
const max_stack = 64;
/// Results of OtherSubrs waiting for `pop`.
const max_ps_stack = 32;
/// Upper bound on the Subrs array length.
const max_subrs = 1 << 16;

const eexec_key: u16 = 55665;
const charstring_key: u16 = 4330;

/// Decrypt eexec- or charstring-encrypted bytes in place (Type 1 spec 7).
pub fn decrypt(buf: []u8, key: u16) void {
    var r = key;
    for (buf) |*b| {
        const c = b.*;
        b.* = c ^ @as(u8, @truncate(r >> 8));
        r = (@as(u16, c) +% r) *% 52845 +% 22719;
    }
}

/// Encrypt in place (the inverse of `decrypt`); used to build test fonts.
pub fn encrypt(buf: []u8, key: u16) void {
    var r = key;
    for (buf) |*b| {
        const c = b.* ^ @as(u8, @truncate(r >> 8));
        b.* = c;
        r = (@as(u16, c) +% r) *% 52845 +% 22719;
    }
}

// ---------------------------------------------------------------------------
// Outline building (shared with cff.zig)

/// Turns charstring drawing commands into a `geom.Path`.
///
/// Coordinates are in charstring units; points are mapped through `m` (the
/// font matrix) as they are appended. A subpath starts lazily at its first
/// segment, so a moveto followed by nothing adds nothing, and a segment
/// after closepath starts at the current point (Type 1 closepath does not
/// move it). With `path` null nothing is recorded (width-only runs).
pub const Outline = struct {
    path: ?*geom.Path,
    m: geom.Matrix,
    /// Offset of the component being drawn (seac accents), in charstring units.
    dx: f64 = 0,
    dy: f64 = 0,
    /// Current point.
    x: f64 = 0,
    y: f64 = 0,
    /// Whether the current subpath has been started in `path`.
    open: bool = false,
    points: usize = 0,

    fn map(o: *const Outline, x: f64, y: f64) Error!geom.Point {
        const q = o.m.apply(x + o.dx, y + o.dy);
        if (!std.math.isFinite(q.x) or !std.math.isFinite(q.y)) return error.BadCharstring;
        return q;
    }

    /// The path to draw `n` more points into, starting the subpath if needed.
    fn begin(o: *Outline, n: usize) Error!?*geom.Path {
        const p = o.path orelse return null;
        o.points += n;
        if (o.points > max_glyph_points) return error.BadCharstring;
        if (!o.open) {
            const s = try o.map(o.x, o.y);
            try p.moveTo(s.x, s.y);
            o.open = true;
        }
        return p;
    }

    pub fn moveTo(o: *Outline, x: f64, y: f64) Error!void {
        try o.closePath();
        o.x = x;
        o.y = y;
    }

    pub fn lineTo(o: *Outline, x: f64, y: f64) Error!void {
        if (try o.begin(2)) |p| {
            const q = try o.map(x, y);
            try p.lineTo(q.x, q.y);
        }
        o.x = x;
        o.y = y;
    }

    pub fn curveTo(o: *Outline, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) Error!void {
        if (try o.begin(4)) |p| {
            const a = try o.map(x1, y1);
            const b = try o.map(x2, y2);
            const c = try o.map(x3, y3);
            try p.curveTo(a.x, a.y, b.x, b.y, c.x, c.y);
        }
        o.x = x3;
        o.y = y3;
    }

    pub fn closePath(o: *Outline) Error!void {
        if (!o.open) return;
        if (o.path) |p| try p.close();
        o.open = false;
    }
};

/// The state of a path before a glyph was appended, to undo a failed glyph.
pub const PathMark = struct {
    verbs: usize,
    points: usize,
    start: geom.Point,
    open: bool,
    /// A trailing moveto, which the next moveTo replaces in place.
    last_move: ?geom.Point,

    pub fn of(p: *const geom.Path) PathMark {
        const v = p.verbs.items;
        const trailing_move = v.len > 0 and v[v.len - 1] == .move and p.points.items.len > 0;
        return .{
            .verbs = v.len,
            .points = p.points.items.len,
            .start = p.start,
            .open = p.open,
            .last_move = if (trailing_move) p.points.items[p.points.items.len - 1] else null,
        };
    }

    pub fn restore(m: PathMark, p: *geom.Path) void {
        p.verbs.shrinkRetainingCapacity(m.verbs);
        p.points.shrinkRetainingCapacity(m.points);
        if (m.last_move) |pt| p.points.items[m.points - 1] = pt;
        p.start = m.start;
        p.open = m.open;
    }
};

/// Convert an operand to an integer (truncating), rejecting NaN, infinities
/// and values out of i32 range.
pub fn toInt(v: f64) ?i32 {
    if (!(v > -2147483648.0 and v < 2147483648.0)) return null;
    return @intFromFloat(@trunc(v));
}

// ---------------------------------------------------------------------------
// Type 1 charstring interpreter

/// Where a charstring finds its subroutines and the components of accented
/// characters (seac).
pub const Source = struct {
    ctx: *const anyopaque,
    /// Subrs entry `i`, decrypted; null if there is none.
    subr: *const fn (ctx: *const anyopaque, i: usize) ?[]const u8,
    /// Charstring of the glyph that StandardEncoding maps `code` to.
    std_glyph: *const fn (ctx: *const anyopaque, code: u8) ?[]const u8,
};

/// Side bearing and advance from hsbw/sbw, in charstring units.
pub const Metrics = struct {
    sb_x: f64 = 0,
    sb_y: f64 = 0,
    width_x: f64 = 0,
    width_y: f64 = 0,
};

/// Run a decrypted charstring, drawing into `out`. With `out.path` null it
/// stops at hsbw/sbw and only reports the metrics.
pub fn runCharstring(src: Source, cs: []const u8, out: *Outline) Error!Metrics {
    var ops: u32 = 0;
    var m: Machine = .{ .src = src, .out = out, .ops = &ops, .allow_seac = true };
    _ = try m.exec(cs, 0);
    try out.closePath();
    return m.metrics;
}

const Flow = enum { ret, end };

const Machine = struct {
    src: Source,
    out: *Outline,
    ops: *u32,
    allow_seac: bool,
    stack: [max_stack]f64 = undefined,
    sp: usize = 0,
    /// PostScript operand stack: OtherSubrs results for `pop`.
    ps: [max_ps_stack]f64 = undefined,
    ps_n: usize = 0,
    flex: bool = false,
    flex_n: usize = 0,
    flex_from: geom.Point = .{ .x = 0, .y = 0 },
    flex_pts: [7]geom.Point = undefined,
    metrics: Metrics = .{},

    fn push(m: *Machine, v: f64) Error!void {
        if (m.sp >= max_stack) return error.BadCharstring;
        m.stack[m.sp] = v;
        m.sp += 1;
    }

    fn pop(m: *Machine) Error!f64 {
        if (m.sp == 0) return error.BadCharstring;
        m.sp -= 1;
        return m.stack[m.sp];
    }

    /// The top `n` operands, bottom first; clears the stack.
    fn args(m: *Machine, comptime n: usize) Error![n]f64 {
        if (m.sp < n) return error.BadCharstring;
        var a: [n]f64 = undefined;
        @memcpy(&a, m.stack[m.sp - n .. m.sp]);
        m.sp = 0;
        return a;
    }

    fn rmove(m: *Machine, dx: f64, dy: f64) Error!void {
        // Inside flex the movetos only collect the reference points.
        if (m.flex) {
            m.out.x += dx;
            m.out.y += dy;
            return;
        }
        try m.out.moveTo(m.out.x + dx, m.out.y + dy);
    }

    fn rline(m: *Machine, dx: f64, dy: f64) Error!void {
        try m.out.lineTo(m.out.x + dx, m.out.y + dy);
    }

    fn rcurve(m: *Machine, dx1: f64, dy1: f64, dx2: f64, dy2: f64, dx3: f64, dy3: f64) Error!void {
        const x1 = m.out.x + dx1;
        const y1 = m.out.y + dy1;
        const x2 = x1 + dx2;
        const y2 = y1 + dy2;
        try m.out.curveTo(x1, y1, x2, y2, x2 + dx3, y2 + dy3);
    }

    fn exec(m: *Machine, cs: []const u8, depth: u32) Error!Flow {
        var i: usize = 0;
        while (i < cs.len) {
            m.ops.* += 1;
            if (m.ops.* > max_glyph_ops) return error.BadCharstring;
            const v = cs[i];
            i += 1;
            if (v >= 32) {
                var num: i32 = undefined;
                if (v <= 246) {
                    num = @as(i32, v) - 139;
                } else if (v == 255) {
                    if (cs.len - i < 4) return error.BadCharstring;
                    num = std.mem.readInt(i32, cs[i..][0..4], .big);
                    i += 4;
                } else {
                    if (i >= cs.len) return error.BadCharstring;
                    const w: i32 = cs[i];
                    i += 1;
                    num = if (v <= 250) (@as(i32, v) - 247) * 256 + w + 108 else -(@as(i32, v) - 251) * 256 - w - 108;
                }
                try m.push(@floatFromInt(num));
                continue;
            }
            switch (v) {
                1, 3 => m.sp = 0, // hstem, vstem
                4 => { // vmoveto
                    const a = try m.args(1);
                    try m.rmove(0, a[0]);
                },
                5 => { // rlineto
                    const a = try m.args(2);
                    try m.rline(a[0], a[1]);
                },
                6 => { // hlineto
                    const a = try m.args(1);
                    try m.rline(a[0], 0);
                },
                7 => { // vlineto
                    const a = try m.args(1);
                    try m.rline(0, a[0]);
                },
                8 => { // rrcurveto
                    const a = try m.args(6);
                    try m.rcurve(a[0], a[1], a[2], a[3], a[4], a[5]);
                },
                9 => { // closepath
                    m.sp = 0;
                    try m.out.closePath();
                },
                10 => { // callsubr
                    const idx = toInt(try m.pop()) orelse return error.BadCharstring;
                    if (idx < 0 or depth >= max_subr_depth) return error.BadCharstring;
                    const sub = m.src.subr(m.src.ctx, @intCast(idx)) orelse return error.BadCharstring;
                    if (try m.exec(sub, depth + 1) == .end) return .end;
                },
                11 => return .ret,
                12 => {
                    if (i >= cs.len) return error.BadCharstring;
                    const e = cs[i];
                    i += 1;
                    if (try m.escape(e) == .end) return .end;
                },
                13 => { // hsbw
                    const a = try m.args(2);
                    m.metrics = .{ .sb_x = a[0], .width_x = a[1] };
                    m.out.x = a[0];
                    m.out.y = 0;
                    if (m.out.path == null) return .end;
                },
                14 => { // endchar
                    m.sp = 0;
                    try m.out.closePath();
                    return .end;
                },
                21 => { // rmoveto
                    const a = try m.args(2);
                    try m.rmove(a[0], a[1]);
                },
                22 => { // hmoveto
                    const a = try m.args(1);
                    try m.rmove(a[0], 0);
                },
                30 => { // vhcurveto
                    const a = try m.args(4);
                    try m.rcurve(0, a[0], a[1], a[2], a[3], 0);
                },
                31 => { // hvcurveto
                    const a = try m.args(4);
                    try m.rcurve(a[0], 0, a[1], a[2], 0, a[3]);
                },
                else => return error.BadCharstring,
            }
        }
        return .ret;
    }

    fn escape(m: *Machine, e: u8) Error!Flow {
        switch (e) {
            0, 1, 2 => m.sp = 0, // dotsection, vstem3, hstem3
            6 => return m.seac(),
            7 => { // sbw
                const a = try m.args(4);
                m.metrics = .{ .sb_x = a[0], .sb_y = a[1], .width_x = a[2], .width_y = a[3] };
                m.out.x = a[0];
                m.out.y = a[1];
                if (m.out.path == null) return .end;
            },
            12 => { // div
                const b = try m.pop();
                const a = try m.pop();
                try m.push(if (b == 0) 0 else a / b);
            },
            16 => try m.callOtherSubr(),
            17 => { // pop
                if (m.ps_n == 0) return error.BadCharstring;
                m.ps_n -= 1;
                try m.push(m.ps[m.ps_n]);
            },
            33 => { // setcurrentpoint
                const a = try m.args(2);
                m.out.x = a[0];
                m.out.y = a[1];
            },
            else => return error.BadCharstring,
        }
        return .ret;
    }

    fn callOtherSubr(m: *Machine) Error!void {
        const which = toInt(try m.pop()) orelse return error.BadCharstring;
        const n = toInt(try m.pop()) orelse return error.BadCharstring;
        if (n < 0 or n > m.sp) return error.BadCharstring;
        const nu: usize = @intCast(n);
        const a = m.stack[m.sp - nu .. m.sp];
        m.ps_n = 0;
        switch (which) {
            0 => try m.flexEnd(),
            1 => { // start flex
                m.flex = true;
                m.flex_n = 0;
                m.flex_from = .{ .x = m.out.x, .y = m.out.y };
            },
            2 => if (m.flex) { // add a flex point
                if (m.flex_n < m.flex_pts.len) m.flex_pts[m.flex_n] = .{ .x = m.out.x, .y = m.out.y };
                m.flex_n += 1;
            },
            // Hint replacement: hints are ignored, so return 3 for
            // `pop callsubr` to call Subrs 3, which only returns.
            3 => {
                m.ps[0] = 3;
                m.ps_n = 1;
            },
            // Anything else does nothing and leaves its arguments for
            // `pop`, as a no-op PostScript procedure would.
            else => {
                const k = @min(nu, max_ps_stack);
                @memcpy(m.ps[0..k], a[nu - k ..]);
                m.ps_n = k;
            },
        }
        m.sp -= nu;
    }

    /// OtherSubrs 0: draw the two flex curves from the 7 collected points
    /// and leave the end point for `pop pop setcurrentpoint`.
    fn flexEnd(m: *Machine) Error!void {
        if (m.flex) {
            m.flex = false;
            m.out.x = m.flex_from.x;
            m.out.y = m.flex_from.y;
            const p = &m.flex_pts;
            if (m.flex_n >= 7) {
                try m.out.curveTo(p[1].x, p[1].y, p[2].x, p[2].y, p[3].x, p[3].y);
                try m.out.curveTo(p[4].x, p[4].y, p[5].x, p[5].y, p[6].x, p[6].y);
            } else if (m.flex_n > 0) {
                try m.out.lineTo(p[m.flex_n - 1].x, p[m.flex_n - 1].y);
            }
        }
        // `pop` takes from the top: x first, then y.
        m.ps[0] = m.out.y;
        m.ps[1] = m.out.x;
        m.ps_n = 2;
    }

    /// seac: asb adx ady bchar achar. The base character is drawn at the
    /// origin and the accent offset so that its left side bearing point
    /// lands at (adx, ady) from the composite's.
    fn seac(m: *Machine) Error!Flow {
        const a = try m.args(5);
        if (!m.allow_seac) return error.BadCharstring;
        const bchar = toInt(a[3]) orelse return error.BadCharstring;
        const achar = toInt(a[4]) orelse return error.BadCharstring;
        if (bchar < 0 or bchar > 255 or achar < 0 or achar > 255) return error.BadCharstring;
        const base = m.src.std_glyph(m.src.ctx, @intCast(bchar)) orelse return error.BadCharstring;
        const accent = m.src.std_glyph(m.src.ctx, @intCast(achar));
        const out = m.out;
        const dx0 = out.dx;
        const dy0 = out.dy;
        defer {
            out.dx = dx0;
            out.dy = dy0;
        }
        try out.closePath();
        try m.component(base, dx0, dy0);
        if (accent) |acs| try m.component(acs, dx0 + a[1] - a[0] + m.metrics.sb_x, dy0 + a[2]);
        return .end;
    }

    fn component(m: *Machine, cs: []const u8, dx: f64, dy: f64) Error!void {
        m.out.dx = dx;
        m.out.dy = dy;
        m.out.x = 0;
        m.out.y = 0;
        var sub: Machine = .{ .src = m.src, .out = m.out, .ops = m.ops, .allow_seac = false };
        _ = try sub.exec(cs, 0);
        try m.out.closePath();
    }
};

// ---------------------------------------------------------------------------
// PostScript tokens

const Span = struct { start: usize, len: usize };

/// Just enough of a PostScript tokenizer for font programs.
const Scanner = struct {
    buf: []const u8,
    pos: usize = 0,

    fn isWhite(c: u8) bool {
        return switch (c) {
            ' ', '\t', '\r', '\n', 0x0C, 0 => true,
            else => false,
        };
    }

    fn isDelim(c: u8) bool {
        return switch (c) {
            '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
            else => false,
        };
    }

    fn skipWhite(s: *Scanner) void {
        while (s.pos < s.buf.len) {
            const c = s.buf[s.pos];
            if (isWhite(c)) {
                s.pos += 1;
            } else if (c == '%') {
                while (s.pos < s.buf.len and s.buf[s.pos] != '\n' and s.buf[s.pos] != '\r') s.pos += 1;
            } else break;
        }
    }

    fn regular(s: *Scanner) void {
        while (s.pos < s.buf.len and !isWhite(s.buf[s.pos]) and !isDelim(s.buf[s.pos])) s.pos += 1;
    }

    /// The next token: a name with its slash, a number or operator, a
    /// bracket, or a whole string. Always consumes input.
    fn next(s: *Scanner) ?[]const u8 {
        s.skipWhite();
        if (s.pos >= s.buf.len) return null;
        const start = s.pos;
        const c = s.buf[s.pos];
        s.pos += 1;
        switch (c) {
            '[', ']', '{', '}', ')' => {},
            '(' => {
                var depth: usize = 1;
                while (s.pos < s.buf.len and depth > 0) : (s.pos += 1) {
                    switch (s.buf[s.pos]) {
                        '\\' => s.pos += 1,
                        '(' => depth += 1,
                        ')' => depth -= 1,
                        else => {},
                    }
                }
                s.pos = @min(s.pos, s.buf.len);
            },
            '<', '>' => {
                if (s.pos < s.buf.len and s.buf[s.pos] == c) {
                    s.pos += 1;
                } else if (c == '<') {
                    const close = std.mem.findScalarPos(u8, s.buf, s.pos, '>') orelse s.buf.len - 1;
                    s.pos = close + 1;
                }
            },
            '/' => s.regular(),
            else => s.regular(),
        }
        return s.buf[start..s.pos];
    }

    /// `len RD <len bytes>`: the binary data after a length and its
    /// read-string operator (RD, -| or any other spelling), which is
    /// followed by exactly one space.
    fn binary(s: *Scanner) ?Span {
        const len = parseInt(s.next() orelse return null) orelse return null;
        _ = s.next() orelse return null;
        if (s.pos >= s.buf.len) return null;
        s.pos += 1;
        if (len < 0 or len > s.buf.len - s.pos) return null;
        const span: Span = .{ .start = s.pos, .len = @intCast(len) };
        s.pos += span.len;
        return span;
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn oneOf(tok: []const u8, comptime set: []const []const u8) bool {
    inline for (set) |s| {
        if (eql(tok, s)) return true;
    }
    return false;
}

fn parseInt(tok: []const u8) ?i64 {
    return std.fmt.parseInt(i64, tok, 10) catch null;
}

fn parseNum(tok: []const u8) ?f64 {
    if (tok.len == 0 or tok.len > 64) return null;
    for (tok) |c| switch (c) {
        '0'...'9', '.', '-', '+', 'e', 'E' => {},
        else => return null,
    };
    const v = std.fmt.parseFloat(f64, tok) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn isHex(c: u8) bool {
    return switch (c) {
        '0'...'9', 'a'...'f', 'A'...'F' => true,
        else => false,
    };
}

fn hexVal(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => c - 'A' + 10,
    };
}

// ---------------------------------------------------------------------------
// Font program

/// The cleartext part and the (still encrypted) eexec part of a font program.
const Sections = struct {
    clear: []const u8,
    /// Backing store of `clear` when it was assembled from PFB segments.
    clear_owned: []u8,
    /// Owned copy of the binary eexec section.
    eexec: []u8,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// Position of the `eexec` operator that starts the encrypted section.
fn findEexec(data: []const u8) ?usize {
    if (std.mem.find(u8, data, "currentfile eexec")) |at| {
        const after = at + 17;
        if (after >= data.len or isSpace(data[after])) return at + 12;
    }
    var from: usize = 0;
    while (std.mem.findPos(u8, data, from, "eexec")) |at| {
        const after = at + 5;
        if (after >= data.len or isSpace(data[after])) return at;
        from = at + 1;
    }
    return null;
}

/// Split PFA or PDF /FontFile data at `eexec`. The encrypted part is hex if
/// its first four bytes are all hex digits, binary otherwise.
fn splitText(gpa: Allocator, data: []const u8) Error!Sections {
    const at = findEexec(data) orelse return error.InvalidFont;
    var pos = at + 5;
    while (pos < data.len and isSpace(data[pos])) pos += 1;
    const rest = data[pos..];
    if (rest.len < 4) return error.InvalidFont;
    const hex = for (rest[0..4]) |c| {
        if (!isHex(c)) break false;
    } else true;
    var buf: []u8 = undefined;
    if (hex) {
        var digits: usize = 0;
        for (rest) |c| {
            if (isHex(c)) digits += 1 else if (!Scanner.isWhite(c)) break;
        }
        buf = try gpa.alloc(u8, (digits + 1) / 2);
        var n: usize = 0;
        var hi: ?u8 = null;
        for (rest) |c| {
            if (isHex(c)) {
                if (hi) |h| {
                    buf[n] = h << 4 | hexVal(c);
                    n += 1;
                    hi = null;
                } else hi = hexVal(c);
            } else if (!Scanner.isWhite(c)) break;
        }
        if (hi) |h| buf[n] = h << 4;
    } else {
        buf = try gpa.dupe(u8, rest);
    }
    return .{ .clear = data[0..at], .clear_owned = &.{}, .eexec = buf };
}

/// PFB: segments of 0x80, type (1 text, 2 binary, 3 end), 4-byte length.
fn splitPfb(gpa: Allocator, data: []const u8) Error!Sections {
    var clear: std.ArrayList(u8) = .empty;
    defer clear.deinit(gpa);
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(gpa);
    var pos: usize = 0;
    while (data.len - pos >= 6 and data[pos] == 0x80) {
        const kind = data[pos + 1];
        if (kind != 1 and kind != 2) break;
        const len = std.mem.readInt(u32, data[pos + 2 ..][0..4], .little);
        pos += 6;
        const seg = data[pos..][0..@min(len, data.len - pos)];
        pos += seg.len;
        if (kind == 2) {
            try bin.appendSlice(gpa, seg);
        } else if (bin.items.len == 0) {
            try clear.appendSlice(gpa, seg);
        }
    }
    const owned = try clear.toOwnedSlice(gpa);
    errdefer gpa.free(owned);
    if (bin.items.len == 0) {
        // The eexec section is hex inside a text segment.
        var s = try splitText(gpa, owned);
        s.clear_owned = owned;
        return s;
    }
    return .{ .clear = owned, .clear_owned = owned, .eexec = try bin.toOwnedSlice(gpa) };
}

/// A parsed Type 1 font program. Glyph lookups are by name; the caller maps
/// codes through the PDF encoding or `encoding`.
pub const Font = struct {
    gpa: Allocator,
    /// Decrypted eexec section; glyph names, Subrs and CharStrings point into it.
    private: []u8,
    clear_owned: []u8,
    /// Maps charstring units to em units (default [0.001 0 0 0.001 0 0]).
    font_matrix: geom.Matrix,
    /// Built-in encoding: glyph name per code (null = undefined).
    encoding: [256]?[]const u8,
    /// Decrypted Subrs (null = missing entry).
    subrs: []?[]const u8,
    /// Glyph name -> decrypted charstring.
    glyphs: std.StringHashMapUnmanaged([]const u8),

    /// Parse; slices may point into `data`, which must outlive the Font.
    /// All allocations from `gpa`.
    pub fn parse(gpa: Allocator, data: []const u8) Error!Font {
        const pfb = data.len >= 6 and data[0] == 0x80 and (data[1] == 1 or data[1] == 2);
        const sec = if (pfb) try splitPfb(gpa, data) else try splitText(gpa, data);
        errdefer gpa.free(sec.clear_owned);
        errdefer gpa.free(sec.eexec);
        if (sec.eexec.len < 4) return error.InvalidFont;
        decrypt(sec.eexec, eexec_key);

        var f: Font = .{
            .gpa = gpa,
            .private = sec.eexec,
            .clear_owned = sec.clear_owned,
            .font_matrix = .{ .a = 0.001, .d = 0.001 },
            .encoding = encnames.standard,
            .subrs = &.{},
            .glyphs = .empty,
        };
        f.parseClear(sec.clear);
        errdefer f.glyphs.deinit(gpa);
        errdefer gpa.free(f.subrs);
        try f.parsePrivate(sec.eexec[4..], 4);
        if (f.glyphs.count() == 0) return error.InvalidFont;
        return f;
    }

    /// Free everything `parse` allocated.
    pub fn deinit(f: *Font) void {
        f.glyphs.deinit(f.gpa);
        f.gpa.free(f.subrs);
        f.gpa.free(f.private);
        f.gpa.free(f.clear_owned);
        f.* = undefined;
    }

    /// Whether the font has a charstring for `name`.
    pub fn hasGlyph(f: *const Font, name: []const u8) bool {
        return f.glyphs.contains(name);
    }

    /// Number of charstrings (glyphs).
    pub fn glyphCount(f: *const Font) usize {
        return f.glyphs.count();
    }

    /// Append the glyph outline in em units; returns the advance width in em
    /// units, or null if the glyph does not exist. On error the path is left
    /// as it was.
    pub fn glyphPath(f: *const Font, name: []const u8, path: *geom.Path) Error!?f64 {
        const cs = f.glyphs.get(name) orelse return null;
        const mark: PathMark = .of(path);
        errdefer mark.restore(path);
        var out: Outline = .{ .path = path, .m = f.font_matrix };
        const met = try runCharstring(f.source(), cs, &out);
        return f.font_matrix.applyVec(met.width_x, met.width_y).x;
    }

    /// Advance width in em units from the glyph's hsbw/sbw, or null if the
    /// glyph does not exist or its charstring is broken.
    pub fn advanceWidth(f: *const Font, name: []const u8) ?f64 {
        const cs = f.glyphs.get(name) orelse return null;
        var out: Outline = .{ .path = null, .m = f.font_matrix };
        const met = runCharstring(f.source(), cs, &out) catch return null;
        return f.font_matrix.applyVec(met.width_x, met.width_y).x;
    }

    fn source(f: *const Font) Source {
        return .{ .ctx = f, .subr = subrAt, .std_glyph = stdGlyph };
    }

    fn subrAt(ctx: *const anyopaque, i: usize) ?[]const u8 {
        const f: *const Font = @ptrCast(@alignCast(ctx));
        return if (i < f.subrs.len) f.subrs[i] else null;
    }

    fn stdGlyph(ctx: *const anyopaque, code: u8) ?[]const u8 {
        const f: *const Font = @ptrCast(@alignCast(ctx));
        return f.glyphs.get(encnames.standard[code] orelse return null);
    }

    /// FontMatrix and Encoding from the cleartext part.
    fn parseClear(f: *Font, clear: []const u8) void {
        var s: Scanner = .{ .buf = clear };
        var have_matrix = false;
        var have_encoding = false;
        while (s.next()) |tok| {
            if (!have_matrix and eql(tok, "/FontMatrix")) {
                have_matrix = true;
                if (parseMatrix(&s)) |m| f.font_matrix = m;
            } else if (!have_encoding and eql(tok, "/Encoding")) {
                have_encoding = true;
                parseEncoding(&s, &f.encoding);
            } else if (eql(tok, "eexec")) break;
        }
    }

    /// lenIV, Subrs and CharStrings from the decrypted part.
    fn parsePrivate(f: *Font, priv: []u8, default_len_iv: i64) Error!void {
        const gpa = f.gpa;
        var s: Scanner = .{ .buf = priv };
        var len_iv = default_len_iv;
        var subrs: std.ArrayList(?Span) = .empty;
        defer subrs.deinit(gpa);
        var extra: std.ArrayList(?Span) = .empty;
        defer extra.deinit(gpa);
        var glyphs: std.ArrayList(Glyph) = .empty;
        defer glyphs.deinit(gpa);
        var prev_int: ?i64 = null;
        while (s.next()) |tok| {
            var int: ?i64 = null;
            if (eql(tok, "/lenIV")) {
                if (s.next()) |t| len_iv = parseInt(t) orelse len_iv;
            } else if (eql(tok, "/Subrs")) {
                // Only the first Subrs array counts (synthetic fonts may carry more).
                if (subrs.items.len == 0) {
                    try parseSubrs(gpa, &s, &subrs);
                } else {
                    extra.clearRetainingCapacity();
                    try parseSubrs(gpa, &s, &extra);
                }
            } else if (eql(tok, "/CharStrings")) {
                try parseCharStrings(gpa, &s, &glyphs);
            } else if (prev_int != null and (eql(tok, "RD") or eql(tok, "-|"))) {
                // Binary data elsewhere: skip it.
                if (s.pos < priv.len) s.pos += 1;
                const n = prev_int.?;
                s.pos = if (n >= 0 and n <= priv.len - s.pos) s.pos + @as(usize, @intCast(n)) else priv.len;
            } else if (eql(tok, "closefile")) {
                break;
            } else {
                int = parseInt(tok);
            }
            prev_int = int;
        }

        const skip: ?usize = if (len_iv < 0) null else @intCast(@min(len_iv, std.math.maxInt(u32)));
        f.subrs = try gpa.alloc(?[]const u8, subrs.items.len);
        for (subrs.items, f.subrs) |span, *out| {
            out.* = if (span) |sp| decryptSpan(priv, sp, skip) else null;
        }
        try f.glyphs.ensureTotalCapacity(gpa, @intCast(@min(glyphs.items.len, std.math.maxInt(u32))));
        for (glyphs.items) |g| {
            const gop = f.glyphs.getOrPutAssumeCapacity(g.name);
            if (!gop.found_existing) gop.value_ptr.* = decryptSpan(priv, g.span, skip);
        }
    }
};

const Glyph = struct { name: []const u8, span: Span };

fn decryptSpan(buf: []u8, span: Span, skip: ?usize) []const u8 {
    const bytes = buf[span.start..][0..span.len];
    const n = skip orelse return bytes;
    decrypt(bytes, charstring_key);
    return bytes[@min(n, bytes.len)..];
}

fn parseMatrix(s: *Scanner) ?geom.Matrix {
    const open = s.next() orelse return null;
    if (!eql(open, "[") and !eql(open, "{")) return null;
    var v: [6]f64 = undefined;
    for (&v) |*x| x.* = parseNum(s.next() orelse return null) orelse return null;
    const m = geom.Matrix.fromArray(v);
    if (!m.isFinite() or m.det() == 0) return null;
    return m;
}

/// `/Encoding StandardEncoding def` or `/Encoding 256 array ... dup <code>
/// /<name> put ... def`. Other named encodings keep the default.
fn parseEncoding(s: *Scanner, enc: *[256]?[]const u8) void {
    const save = s.pos;
    const first = s.next() orelse return;
    if (eql(first, "StandardEncoding")) {
        enc.* = encnames.standard;
        return;
    }
    if (parseInt(first) == null) {
        s.pos = save;
        return;
    }
    enc.* = @splat(null);
    while (s.next()) |tok| {
        if (eql(tok, "def") or eql(tok, "eexec")) return;
        if (!eql(tok, "dup")) continue;
        const at = s.pos;
        const code = parseInt(s.next() orelse return) orelse {
            s.pos = at;
            continue;
        };
        const name = s.next() orelse return;
        if (name.len < 2 or name[0] != '/') {
            s.pos = at;
            continue;
        }
        if (code >= 0 and code < 256 and !eql(name, "/.notdef")) enc[@intCast(code)] = name[1..];
    }
}

/// `/Subrs n array dup i len RD <bin> NP ...`, any of the usual spellings.
fn parseSubrs(gpa: Allocator, s: *Scanner, list: *std.ArrayList(?Span)) Error!void {
    const count = parseInt(s.next() orelse return) orelse return;
    if (count <= 0) return;
    const n: usize = @intCast(@min(count, max_subrs, s.buf.len / 4 + 1));
    try list.appendNTimes(gpa, null, n);
    while (true) {
        const save = s.pos;
        const tok = s.next() orelse return;
        if (eql(tok, "dup")) {
            const idx = parseInt(s.next() orelse return) orelse return;
            const span = s.binary() orelse return;
            if (idx >= 0 and idx < n) list.items[@intCast(idx)] = span;
        } else if (!oneOf(tok, &.{ "NP", "|", "noaccess", "put", "readonly", "executeonly", "array" })) {
            s.pos = save;
            return;
        }
    }
}

/// `/CharStrings n dict dup begin /name len RD <bin> ND ... end`.
fn parseCharStrings(gpa: Allocator, s: *Scanner, list: *std.ArrayList(Glyph)) Error!void {
    var seen = false;
    while (true) {
        const save = s.pos;
        const tok = s.next() orelse return;
        if (tok[0] == '/') {
            const span = s.binary() orelse {
                s.pos = save;
                return;
            };
            try list.append(gpa, .{ .name = tok[1..], .span = span });
            seen = true;
        } else if (eql(tok, "end")) {
            return;
        } else if (oneOf(tok, &.{ "ND", "|-", "noaccess", "def", "readonly", "executeonly" }) or
            (!seen and (parseInt(tok) != null or oneOf(tok, &.{ "dict", "dup", "begin" }))))
        {
            continue;
        } else {
            s.pos = save;
            return;
        }
    }
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// Test charstring assembler: integers and operator names.
fn assemble(gpa: Allocator, src: []const u8) ![]u8 {
    const ops = [_]struct { []const u8, u16 }{
        .{ "hstem", 1 },               .{ "vstem", 3 },      .{ "vmoveto", 4 },           .{ "rlineto", 5 },
        .{ "hlineto", 6 },             .{ "vlineto", 7 },    .{ "rrcurveto", 8 },         .{ "closepath", 9 },
        .{ "callsubr", 10 },           .{ "return", 11 },    .{ "hsbw", 13 },             .{ "endchar", 14 },
        .{ "rmoveto", 21 },            .{ "hmoveto", 22 },   .{ "vhcurveto", 30 },        .{ "hvcurveto", 31 },
        .{ "dotsection", 0xC00 },      .{ "vstem3", 0xC01 }, .{ "hstem3", 0xC02 },        .{ "seac", 0xC06 },
        .{ "sbw", 0xC07 },             .{ "div", 0xC0C },    .{ "callothersubr", 0xC10 }, .{ "pop", 0xC11 },
        .{ "setcurrentpoint", 0xC21 },
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.tokenizeAny(u8, src, " \n");
    next: while (it.next()) |tok| {
        if (std.fmt.parseInt(i32, tok, 10)) |v| {
            if (v >= -107 and v <= 107) {
                try out.append(gpa, @intCast(v + 139));
            } else if (v >= 108 and v <= 1131) {
                const w = v - 108;
                try out.appendSlice(gpa, &.{ @intCast(@divTrunc(w, 256) + 247), @intCast(@mod(w, 256)) });
            } else if (v >= -1131 and v <= -108) {
                const w = -v - 108;
                try out.appendSlice(gpa, &.{ @intCast(@divTrunc(w, 256) + 251), @intCast(@mod(w, 256)) });
            } else {
                var b: [5]u8 = undefined;
                b[0] = 255;
                std.mem.writeInt(i32, b[1..5], v, .big);
                try out.appendSlice(gpa, &b);
            }
            continue;
        } else |_| {}
        for (ops) |op| {
            if (eql(tok, op[0])) {
                if (op[1] >= 0xC00) {
                    try out.appendSlice(gpa, &.{ 12, @intCast(op[1] & 0xFF) });
                } else {
                    try out.append(gpa, @intCast(op[1]));
                }
                continue :next;
            }
        }
        std.debug.panic("unknown charstring operator {s}", .{tok});
    }
    return out.toOwnedSlice(gpa);
}

const TestGlyph = struct { name: []const u8, cs: []const u8 };

const TestFont = struct {
    glyphs: []const TestGlyph,
    subrs: []const []const u8 = &.{},
    len_iv: i32 = 4,
    form: enum { pdf_binary, pdf_hex, pfa, pfb } = .pdf_binary,
    encoding: []const u8 = "/Encoding StandardEncoding def\n",
    matrix: []const u8 = "[0.001 0 0 0.001 0 0]",
    rd: []const u8 = "RD",
    nd: []const u8 = "ND",
    np: []const u8 = "NP",
    subrs_after: bool = false,
    /// Corrupt this many random bytes of the decrypted private part.
    corrupt: usize = 0,
    rnd: ?std.Random = null,
};

/// Standard flex and hint replacement subroutines (Type 1 spec 8.3, 8.4).
const std_subrs = [_][]const u8{
    "3 0 callothersubr pop pop setcurrentpoint return",
    "0 1 callothersubr return",
    "0 2 callothersubr return",
    "return",
    "1 3 callothersubr pop callsubr return",
};

fn appendCharstring(gpa: Allocator, out: *std.ArrayList(u8), t: TestFont, head: []const u8, src: []const u8, tail: []const u8) !void {
    const plain = try assemble(gpa, src);
    defer gpa.free(plain);
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(gpa);
    if (t.len_iv >= 0) try bin.appendNTimes(gpa, 0x5A, @intCast(t.len_iv));
    try bin.appendSlice(gpa, plain);
    if (t.len_iv >= 0) encrypt(bin.items, charstring_key);
    try out.print(gpa, "{s} {d} {s} ", .{ head, bin.items.len, t.rd });
    try out.appendSlice(gpa, bin.items);
    try out.print(gpa, " {s}\n", .{tail});
}

fn buildFont(gpa: Allocator, t: TestFont) ![]u8 {
    var priv: std.ArrayList(u8) = .empty;
    defer priv.deinit(gpa);
    try priv.appendSlice(gpa, "\x12\x34\x56\x78dup /Private 8 dict dup begin\n");
    try priv.print(gpa, "/{s}{{string currentfile exch readstring pop}}executeonly def\n", .{t.rd});
    try priv.print(gpa, "/{s}{{noaccess def}}executeonly def\n/{s}{{noaccess put}}executeonly def\n", .{ t.nd, t.np });
    try priv.appendSlice(gpa, "/BlueValues [-15 0 700 715] def\n/MinFeature{16 16}def\n/password 5839 def\n");
    if (t.len_iv != 4) try priv.print(gpa, "/lenIV {d} def\n", .{t.len_iv});
    try priv.appendSlice(gpa, "/OtherSubrs [ {} {} {} {systemdict /internaldict known not {pop 3} if} ] def\n");
    for (0..2) |pass| {
        if ((pass == 0) == t.subrs_after) {
            try priv.print(gpa, "2 index /CharStrings {d} dict dup begin\n", .{t.glyphs.len});
            for (t.glyphs) |g| {
                const head = try std.fmt.allocPrint(gpa, "/{s}", .{g.name});
                defer gpa.free(head);
                try appendCharstring(gpa, &priv, t, head, g.cs, t.nd);
            }
            try priv.appendSlice(gpa, "end\n");
        } else if (t.subrs.len > 0) {
            try priv.print(gpa, "/Subrs {d} array\n", .{t.subrs.len});
            for (t.subrs, 0..) |src, i| {
                const head = try std.fmt.allocPrint(gpa, "dup {d}", .{i});
                defer gpa.free(head);
                try appendCharstring(gpa, &priv, t, head, src, t.np);
            }
            try priv.print(gpa, "{s}\n", .{t.nd});
        }
    }
    try priv.appendSlice(gpa, "end\nreadonly put\nnoaccess put\ndup/FontName get exch definefont pop\nmark currentfile closefile\n");
    if (t.rnd) |rnd| {
        for (0..t.corrupt) |_| priv.items[4 + rnd.uintLessThan(usize, priv.items.len - 4)] = rnd.int(u8);
    }
    encrypt(priv.items, eexec_key);

    var clear: std.ArrayList(u8) = .empty;
    defer clear.deinit(gpa);
    try clear.print(gpa, "%!PS-AdobeFont-1.0: Test 001.000\n%%Title: (test (font))\n% decoy: eexec \n11 dict begin\n" ++
        "/FontInfo 2 dict dup begin /Notice (Test font: /FontMatrix [1 0 0 1 0 0]) readonly def end readonly def\n" ++
        "/FontName /Test def\n/PaintType 0 def\n/FontType 1 def\n/FontMatrix {s} readonly def\n{s}" ++
        "/FontBBox{{0 -250 1000 900}}readonly def\ncurrentdict end\ncurrentfile eexec\n", .{ t.matrix, t.encoding });

    const zeros = "0000000000000000000000000000000000000000000000000000000000000000\n";
    const trailer = zeros ++ zeros ++ zeros ++ zeros ++ zeros ++ zeros ++ zeros ++ zeros ++ "cleartomark\n";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    switch (t.form) {
        .pdf_binary => {
            try out.appendSlice(gpa, clear.items);
            try out.appendSlice(gpa, priv.items);
            try out.appendSlice(gpa, trailer);
        },
        .pdf_hex, .pfa => {
            try out.appendSlice(gpa, clear.items);
            for (priv.items, 0..) |b, i| {
                try out.print(gpa, "{x:0>2}", .{b});
                if (i % 32 == 31) try out.append(gpa, if (t.form == .pfa) '\n' else '\r');
            }
            try out.appendSlice(gpa, "\n" ++ trailer);
        },
        .pfb => {
            for ([_]struct { u8, []const u8 }{ .{ 1, clear.items }, .{ 2, priv.items }, .{ 1, trailer } }) |seg| {
                var h: [6]u8 = .{ 0x80, seg[0], 0, 0, 0, 0 };
                std.mem.writeInt(u32, h[2..6], @intCast(seg[1].len), .little);
                try out.appendSlice(gpa, &h);
                try out.appendSlice(gpa, seg[1]);
            }
            try out.appendSlice(gpa, &.{ 0x80, 3 });
        },
    }
    return out.toOwnedSlice(gpa);
}

fn expectPoints(p: *const geom.Path, want: []const [2]f64) !void {
    try testing.expectEqual(want.len, p.points.items.len);
    for (want, p.points.items) |w, got| {
        try testing.expectApproxEqAbs(w[0], got.x, 1e-9);
        try testing.expectApproxEqAbs(w[1], got.y, 1e-9);
    }
}

fn expectVerbs(p: *const geom.Path, want: []const geom.Verb) !void {
    try testing.expectEqualSlices(geom.Verb, want, p.verbs.items);
}

const square_glyphs = [_]TestGlyph{
    .{ .name = ".notdef", .cs = "0 250 hsbw endchar" },
    .{ .name = "A", .cs = "50 600 hsbw 0 0 rmoveto 500 hlineto 700 vlineto -500 0 rlineto closepath endchar" },
};

test "eexec round trip" {
    var buf = "hello, world".*;
    encrypt(&buf, eexec_key);
    try testing.expect(!eql(&buf, "hello, world"));
    decrypt(&buf, eexec_key);
    try testing.expectEqualStrings("hello, world", &buf);
}

test "lines, closepath and width in all file forms" {
    const gpa = testing.allocator;
    inline for (.{ .pdf_binary, .pdf_hex, .pfa, .pfb }) |form| {
        const data = try buildFont(gpa, .{ .glyphs = &square_glyphs, .form = form });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        try testing.expectEqual(@as(usize, 2), f.glyphCount());
        try testing.expect(f.hasGlyph("A"));
        try testing.expect(!f.hasGlyph("B"));
        try testing.expectEqualStrings("A", f.encoding['A'].?);
        try testing.expectEqualStrings("quoteright", f.encoding['\''].?);
        var p: geom.Path = .init(gpa);
        defer p.deinit();
        const w = (try f.glyphPath("A", &p)).?;
        try testing.expectApproxEqAbs(@as(f64, 0.6), w, 1e-12);
        try expectVerbs(&p, &.{ .move, .line, .line, .line, .close });
        try expectPoints(&p, &.{ .{ 0.05, 0 }, .{ 0.55, 0 }, .{ 0.55, 0.7 }, .{ 0.05, 0.7 } });
        try testing.expect(try f.glyphPath("B", &p) == null);
        try testing.expectApproxEqAbs(@as(f64, 0.25), f.advanceWidth(".notdef").?, 1e-12);
    }
}

test "curves, subroutines, div and big numbers" {
    const gpa = testing.allocator;
    const glyphs = [_]TestGlyph{
        .{ .name = "O", .cs = "0 1000 hsbw 100 0 rmoveto 100 100 100 100 vhcurveto " ++
            "100 -100 100 100 hvcurveto 10 10 10 10 10 10 rrcurveto 5 callsubr closepath " ++
            "3000 2 div 0 rmoveto 70000 hlineto 1 2 div 0 rlineto endchar" },
    };
    const subrs = std_subrs ++ [_][]const u8{ "6 callsubr 0 -50 rlineto return", "-50 hlineto return" };
    const data = try buildFont(gpa, .{ .glyphs = &glyphs, .subrs = &subrs });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    try testing.expectApproxEqAbs(@as(f64, 1), (try f.glyphPath("O", &p)).?, 1e-12);
    try expectVerbs(&p, &.{ .move, .cubic, .cubic, .cubic, .line, .line, .close, .move, .line, .line, .close });
    // vhcurveto from (100,0): (100,100) (200,200) (300,200)
    // hvcurveto: (400,200) (300,300) (300,400); rrcurveto +10s.
    try expectPoints(&p, &.{
        .{ 0.1, 0 },     .{ 0.1, 0.1 },    .{ 0.2, 0.2 },      .{ 0.3, 0.2 },
        .{ 0.4, 0.2 },   .{ 0.3, 0.3 },    .{ 0.3, 0.4 },      .{ 0.31, 0.41 },
        .{ 0.32, 0.42 }, .{ 0.33, 0.43 },  .{ 0.28, 0.43 },    .{ 0.28, 0.38 },
        // closepath keeps the current point (280,380); rmoveto 1500.
        .{ 1.78, 0.38 }, .{ 71.78, 0.38 }, .{ 71.7805, 0.38 },
    });
}

test "flex and hint replacement through OtherSubrs" {
    const gpa = testing.allocator;
    const glyphs = [_]TestGlyph{
        .{ .name = "f", .cs = "0 500 hsbw 0 0 rmoveto 100 0 rlineto " ++
            "1 callsubr 50 10 rmoveto 2 callsubr -40 0 rmoveto 2 callsubr 20 -10 rmoveto 2 callsubr " ++
            "20 0 rmoveto 2 callsubr 20 0 rmoveto 2 callsubr 20 10 rmoveto 2 callsubr 20 0 rmoveto 2 callsubr " ++
            "50 210 10 0 callsubr 5 4 callsubr 0 100 rlineto closepath endchar" },
    };
    const subrs = std_subrs ++ [_][]const u8{"0 20 hstem return"};
    for ([_]i32{ 4, -1 }) |len_iv| {
        const data = try buildFont(gpa, .{ .glyphs = &glyphs, .subrs = &subrs, .len_iv = len_iv, .rd = "-|", .nd = "|-", .np = "|" });
        defer gpa.free(data);
        var f = try Font.parse(gpa, data);
        defer f.deinit();
        var p: geom.Path = .init(gpa);
        defer p.deinit();
        _ = (try f.glyphPath("f", &p)).?;
        try expectVerbs(&p, &.{ .move, .line, .cubic, .cubic, .line, .close });
        // Reference point (150,10) is not drawn; curves through
        // (110,10) (130,0) (150,0) and (170,0) (190,10) (210,10).
        try expectPoints(&p, &.{
            .{ 0, 0 },    .{ 0.1, 0 },     .{ 0.11, 0.01 }, .{ 0.13, 0 },    .{ 0.15, 0 },
            .{ 0.17, 0 }, .{ 0.19, 0.01 }, .{ 0.21, 0.01 }, .{ 0.21, 0.11 },
        });
    }
}

test "seac composes accented characters" {
    const gpa = testing.allocator;
    const glyphs = [_]TestGlyph{
        .{ .name = "A", .cs = "20 600 hsbw 0 0 rmoveto 500 0 rlineto 0 600 rlineto closepath endchar" },
        .{ .name = "acute", .cs = "40 300 hsbw 0 0 rmoveto 100 0 rlineto 0 100 rlineto closepath endchar" },
        .{ .name = "Aacute", .cs = "20 600 hsbw 40 200 700 65 194 seac" },
    };
    const data = try buildFont(gpa, .{ .glyphs = &glyphs });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    try testing.expectApproxEqAbs(@as(f64, 0.6), (try f.glyphPath("Aacute", &p)).?, 1e-12);
    try expectVerbs(&p, &.{ .move, .line, .line, .close, .move, .line, .line, .close });
    // Accent at adx - asb + sb = 200 - 40 + 20 = 180, then its own sb 40.
    try expectPoints(&p, &.{
        .{ 0.02, 0 },   .{ 0.52, 0 },   .{ 0.52, 0.6 },
        .{ 0.22, 0.7 }, .{ 0.32, 0.7 }, .{ 0.32, 0.8 },
    });
}

test "custom encoding, font matrix, sbw and Subrs after CharStrings" {
    const gpa = testing.allocator;
    const glyphs = [_]TestGlyph{
        .{ .name = "a", .cs = "10 20 500 0 sbw 0 0 rmoveto 5 callsubr endchar" },
        .{ .name = "b.alt", .cs = "0 400 hsbw endchar" },
    };
    const subrs = std_subrs ++ [_][]const u8{"100 vlineto 100 hlineto return"};
    const data = try buildFont(gpa, .{
        .glyphs = &glyphs,
        .subrs = &subrs,
        .subrs_after = true,
        .matrix = "[0.0005 0 0.0001 0.0005 0.01 0]",
        .encoding = "/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\n" ++
            "dup 97 /a put\ndup 98/b.alt put dup 300 /x put dup 0 /.notdef put\nreadonly def\n",
    });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    try testing.expectEqualStrings("a", f.encoding['a'].?);
    try testing.expectEqualStrings("b.alt", f.encoding['b'].?);
    try testing.expect(f.encoding['A'] == null);
    try testing.expect(f.encoding[0] == null);
    try testing.expectApproxEqAbs(@as(f64, 0.0005), f.font_matrix.a, 1e-15);
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    try testing.expectApproxEqAbs(@as(f64, 0.25), (try f.glyphPath("a", &p)).?, 1e-12);
    // (10,20) -> (10,120) -> (110,120), through [0.0005 0 0.0001 0.0005 0.01 0].
    try expectPoints(&p, &.{ .{ 0.017, 0.01 }, .{ 0.027, 0.06 }, .{ 0.077, 0.06 } });
}

test "malformed glyphs fail without touching the path" {
    const gpa = testing.allocator;
    const glyphs = [_]TestGlyph{
        .{ .name = "loop", .cs = "0 500 hsbw 5 callsubr endchar" },
        .{ .name = "under", .cs = "0 500 hsbw 0 0 rmoveto 10 0 rlineto 5 rlineto endchar" },
        .{ .name = "nosubr", .cs = "0 500 hsbw 0 0 rmoveto 99 callsubr endchar" },
        .{ .name = "noend", .cs = "0 500 hsbw 0 0 rmoveto 10 0 rlineto 0 10 rlineto" },
    };
    const subrs = std_subrs ++ [_][]const u8{"0 0 rmoveto 5 callsubr return"};
    const data = try buildFont(gpa, .{ .glyphs = &glyphs, .subrs = &subrs });
    defer gpa.free(data);
    var f = try Font.parse(gpa, data);
    defer f.deinit();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    try p.moveTo(1, 1);
    try p.lineTo(2, 2);
    for ([_][]const u8{ "loop", "under", "nosubr" }) |name| {
        try testing.expectError(error.BadCharstring, f.glyphPath(name, &p));
        try expectVerbs(&p, &.{ .move, .line });
    }
    // A charstring that just ends still yields its (closed) outline.
    _ = (try f.glyphPath("noend", &p)).?;
    try expectVerbs(&p, &.{ .move, .line, .move, .line, .line, .close });
}

test "bad font programs" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidFont, Font.parse(gpa, ""));
    try testing.expectError(error.InvalidFont, Font.parse(gpa, "%!PS-AdobeFont-1.0\n/FontName /X def\n"));
    try testing.expectError(error.InvalidFont, Font.parse(gpa, "currentfile eexec\n"));
    try testing.expectError(error.InvalidFont, Font.parse(gpa, "currentfile eexec 0123456789abcdef"));
    try testing.expectError(error.InvalidFont, Font.parse(gpa, &.{ 0x80, 1, 0, 0, 0, 0, 0x80, 3 }));
}

test "fuzz: truncated, corrupted and random font programs" {
    const gpa = testing.allocator;
    const glyphs = [_]TestGlyph{
        square_glyphs[0],
        square_glyphs[1],
        .{ .name = "f", .cs = "0 500 hsbw 0 0 rmoveto 1 callsubr 50 10 rmoveto 2 callsubr -40 0 rmoveto 2 callsubr " ++
            "20 -10 rmoveto 2 callsubr 20 0 rmoveto 2 callsubr 20 0 rmoveto 2 callsubr 20 10 rmoveto 2 callsubr " ++
            "20 0 rmoveto 2 callsubr 50 200 0 0 callsubr 5 4 callsubr 0 100 rlineto closepath endchar" },
        .{ .name = "acute", .cs = "40 300 hsbw 0 0 rmoveto 100 0 rlineto 0 100 rlineto closepath endchar" },
        .{ .name = "Aacute", .cs = "20 600 hsbw 40 200 700 65 194 seac" },
    };
    const subrs = std_subrs ++ [_][]const u8{"0 20 hstem return"};
    var prng: std.Random.DefaultPrng = .init(0x7e57);
    const rnd = prng.random();
    var p: geom.Path = .init(gpa);
    defer p.deinit();
    inline for (.{ .pdf_binary, .pfa, .pfb }) |form| {
        const data = try buildFont(gpa, .{ .glyphs = &glyphs, .subrs = &subrs, .form = form });
        defer gpa.free(data);
        // Truncation at every offset.
        var cut: usize = 0;
        while (cut < data.len) : (cut += 7) {
            var f = Font.parse(gpa, data[0..cut]) catch continue;
            defer f.deinit();
            for (glyphs) |g| _ = f.glyphPath(g.name, &p) catch {};
            p.clear();
        }
        // Random byte corruption of the file (which garbles the rest of an
        // encrypted section) and of the decrypted private part.
        const copy = try gpa.dupe(u8, data);
        defer gpa.free(copy);
        for (0..600) |i| {
            const n = rnd.intRangeAtMost(usize, 1, 8);
            var bytes: []u8 = copy;
            var built: ?[]u8 = null;
            defer if (built) |b| gpa.free(b);
            if (i % 2 == 0) {
                @memcpy(copy, data);
                for (0..n) |_| copy[rnd.uintLessThan(usize, copy.len)] = rnd.int(u8);
            } else {
                built = try buildFont(gpa, .{ .glyphs = &glyphs, .subrs = &subrs, .form = form, .corrupt = n, .rnd = rnd });
                bytes = built.?;
            }
            var f = Font.parse(gpa, bytes) catch continue;
            defer f.deinit();
            for (glyphs) |g| _ = f.glyphPath(g.name, &p) catch {};
            for (glyphs) |g| _ = f.advanceWidth(g.name);
            p.clear();
        }
    }
    // Random charstrings and subroutines run directly.
    const Ctx = struct {
        subrs: [4][]const u8,
        glyph: []const u8,
        fn subr(ctx: *const anyopaque, i: usize) ?[]const u8 {
            const c: *const @This() = @ptrCast(@alignCast(ctx));
            return if (i < c.subrs.len) c.subrs[i] else null;
        }
        fn stdGlyph(ctx: *const anyopaque, code: u8) ?[]const u8 {
            const c: *const @This() = @ptrCast(@alignCast(ctx));
            return if (code < 128) c.glyph else null;
        }
    };
    var bufs: [5][64]u8 = undefined;
    for (0..20_000) |_| {
        for (&bufs) |*b| {
            for (b) |*x| {
                // Bias towards small numbers and operators.
                x.* = switch (rnd.uintLessThan(u8, 4)) {
                    0 => rnd.uintLessThan(u8, 32),
                    1, 2 => 32 + rnd.uintLessThan(u8, 215),
                    else => rnd.int(u8),
                };
            }
        }
        const ctx: Ctx = .{ .subrs = .{ bufs[0][0..rnd.uintLessThan(usize, 64)], &bufs[1], &bufs[2], &bufs[3] }, .glyph = &bufs[4] };
        var out: Outline = .{ .path = &p, .m = .{ .a = 0.001, .d = 0.001 } };
        _ = runCharstring(.{ .ctx = &ctx, .subr = Ctx.subr, .std_glyph = Ctx.stdGlyph }, &bufs[4], &out) catch {};
        for (p.points.items) |pt| try testing.expect(std.math.isFinite(pt.x) and std.math.isFinite(pt.y));
        p.clear();
    }
}
