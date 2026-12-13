//! JSON.parse and JSON.stringify.

const std = @import("std");
const num = @import("num.zig");
const ustr = @import("str.zig");
const I = @import("interp.zig");
const B = @import("builtins.zig");

const Interp = I.Interp;
const Value = I.Value;
const Object = I.Object;
const Native = I.Native;
const Call = I.Call;
const Key = I.Key;
const Err = I.Err;
const Attrs = I.Attrs;
const Desc = I.Desc;

pub const natives = [_]Native{
    B.method("parse", parse, 2),
    B.method("stringify", stringify, 3),
    B.tag("JSON"),
};

// parse

const Parser = struct {
    it: *Interp,
    s: []const u8,
    i: usize = 0,
    depth: usize = 0,

    fn fail(p: *Parser) Err {
        return p.it.throwError(.syntax_error, "JSON.parse: unexpected {s} at position {d}", .{ if (p.i < p.s.len) "character" else "end of data", p.i });
    }

    fn ws(p: *Parser) void {
        while (p.i < p.s.len) switch (p.s[p.i]) {
            ' ', '\t', '\n', '\r' => p.i += 1,
            else => return,
        };
    }

    fn value(p: *Parser) Err!Value {
        p.ws();
        if (p.i >= p.s.len) return p.fail();
        try p.it.step(1);
        switch (p.s[p.i]) {
            '{' => return p.object(),
            '[' => return p.array(),
            '"' => return Value.str(try p.string()),
            't' => return p.word("true", Value.bool_(true)),
            'f' => return p.word("false", Value.bool_(false)),
            'n' => return p.word("null", .null),
            '-', '0'...'9' => return p.number(),
            else => return p.fail(),
        }
    }

    fn word(p: *Parser, w: []const u8, v: Value) Err!Value {
        if (!std.mem.startsWith(u8, p.s[p.i..], w)) return p.fail();
        p.i += w.len;
        return v;
    }

    fn number(p: *Parser) Err!Value {
        const start = p.i;
        if (p.s[p.i] == '-') p.i += 1;
        if (p.i >= p.s.len) return p.fail();
        if (p.s[p.i] == '0') {
            p.i += 1;
        } else if (p.s[p.i] >= '1' and p.s[p.i] <= '9') {
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        } else return p.fail();
        if (p.i < p.s.len and p.s[p.i] == '.') {
            p.i += 1;
            const d = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            if (p.i == d) return p.fail();
        }
        if (p.i < p.s.len and (p.s[p.i] | 0x20) == 'e') {
            p.i += 1;
            if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) p.i += 1;
            const d = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            if (p.i == d) return p.fail();
        }
        return Value.num(num.parseDecimalText(p.s[start..p.i]));
    }

    fn string(p: *Parser) Err![]const u8 {
        p.i += 1;
        const start = p.i;
        // No escapes: the text itself.
        while (p.i < p.s.len and p.s[p.i] != '"' and p.s[p.i] != '\\' and p.s[p.i] >= 0x20) p.i += 1;
        if (p.i < p.s.len and p.s[p.i] == '"') {
            p.i += 1;
            return p.s[start .. p.i - 1];
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(p.it.a, p.s[start..p.i]);
        while (true) {
            if (p.i >= p.s.len) return p.fail();
            const c = p.s[p.i];
            if (c == '"') {
                p.i += 1;
                return out.items;
            }
            if (c < 0x20) return p.fail();
            if (c != '\\') {
                try out.append(p.it.a, c);
                p.i += 1;
                continue;
            }
            p.i += 1;
            if (p.i >= p.s.len) return p.fail();
            const e = p.s[p.i];
            p.i += 1;
            switch (e) {
                '"', '\\', '/' => try out.append(p.it.a, e),
                'b' => try out.append(p.it.a, 8),
                'f' => try out.append(p.it.a, 12),
                'n' => try out.append(p.it.a, '\n'),
                'r' => try out.append(p.it.a, '\r'),
                't' => try out.append(p.it.a, '\t'),
                'u' => {
                    if (p.i + 4 > p.s.len) return p.fail();
                    const u: u16 = @intCast(ustr.hexValue(p.s[p.i .. p.i + 4]) orelse return p.fail());
                    for (p.s[p.i .. p.i + 4]) |h| if (!std.ascii.isHex(h)) return p.fail();
                    p.i += 4;
                    try ustr.appendUnit(p.it.a, &out, u);
                },
                else => return p.fail(),
            }
        }
    }

    fn enter(p: *Parser) Err!void {
        p.depth += 1;
        if (p.depth > 1000) return p.it.throwError(.syntax_error, "JSON.parse: nested too deeply", .{});
        try p.it.budget.checkStack();
    }

    fn array(p: *Parser) Err!Value {
        try p.enter();
        defer p.depth -= 1;
        p.i += 1;
        var items: std.ArrayList(Value) = .empty;
        p.ws();
        if (p.i < p.s.len and p.s[p.i] == ']') {
            p.i += 1;
            return .{ .object = try p.it.newArray(&.{}) };
        }
        while (true) {
            try items.append(p.it.a, try p.value());
            p.ws();
            if (p.i >= p.s.len) return p.fail();
            if (p.s[p.i] == ',') {
                p.i += 1;
                continue;
            }
            if (p.s[p.i] == ']') {
                p.i += 1;
                return .{ .object = try p.it.newArray(items.items) };
            }
            return p.fail();
        }
    }

    fn object(p: *Parser) Err!Value {
        try p.enter();
        defer p.depth -= 1;
        p.i += 1;
        const o = try p.it.newPlain();
        p.ws();
        if (p.i < p.s.len and p.s[p.i] == '}') {
            p.i += 1;
            return .{ .object = o };
        }
        while (true) {
            p.ws();
            if (p.i >= p.s.len or p.s[p.i] != '"') return p.fail();
            const k = try p.string();
            p.ws();
            if (p.i >= p.s.len or p.s[p.i] != ':') return p.fail();
            p.i += 1;
            const v = try p.value();
            _ = try p.it.defineOwn(o, Key.of(k), Desc.data(v, Attrs.all), false);
            p.ws();
            if (p.i >= p.s.len) return p.fail();
            if (p.s[p.i] == ',') {
                p.i += 1;
                continue;
            }
            if (p.s[p.i] == '}') {
                p.i += 1;
                return .{ .object = o };
            }
            return p.fail();
        }
    }
};

fn parse(it: *Interp, c: *const Call) Err!Value {
    const text = try it.toString(c.arg(0));
    // The scan of the text (blanks, strings, numbers), at once.
    try it.chargeBytes(text.len);
    var p: Parser = .{ .it = it, .s = text };
    const v = try p.value();
    p.ws();
    if (p.i != text.len) return p.fail();
    const reviver = c.arg(1);
    if (!reviver.isCallable()) return v;
    const root = try it.newPlain();
    try it.addData(root, "", v);
    return internalize(it, root, .{ .str = "" }, reviver);
}

fn internalize(it: *Interp, holder: *Object, key: Key, reviver: Value) Err!Value {
    try it.budget.checkStack();
    try it.step(1);
    const val = try it.get(holder, key);
    if (val == .object) {
        const o = val.object;
        if (try it.isArray(val)) {
            const len = try it.lengthOf(o);
            var i: u32 = 0;
            while (i < len) : (i += 1) try revive(it, o, .{ .idx = i }, reviver);
        } else {
            for (try it.ownKeys(o, true)) |k| try revive(it, o, k, reviver);
        }
    }
    return it.call(reviver, .{ .object = holder }, &.{ try it.keyValue(key), val });
}

fn revive(it: *Interp, o: *Object, k: Key, reviver: Value) Err!void {
    const nv = try internalize(it, o, k, reviver);
    if (nv == .undefined) {
        _ = try it.delete(o, k, false);
    } else _ = try it.defineOwn(o, k, Desc.data(nv, Attrs.all), false);
}

// stringify

const Stringifier = struct {
    it: *Interp,
    out: std.ArrayList(u8) = .empty,
    replacer: Value = .undefined,
    keys: ?[]const Key = null,
    gap: []const u8 = "",
    indent: std.ArrayList(u8) = .empty,
    stack: std.ArrayList(*Object) = .empty,

    fn append(s: *Stringifier, t: []const u8) Err!void {
        try s.out.appendSlice(s.it.a, t);
        try s.it.checkString(s.out.items.len);
    }

    /// SerializeJSONProperty: false when the value is not serializable.
    fn property(s: *Stringifier, holder: *Object, key: Key) Err!bool {
        const it = s.it;
        var v = try it.get(holder, key);
        return s.value(holder, key, &v);
    }

    fn value(s: *Stringifier, holder: *Object, key: Key, vp: *Value) Err!bool {
        const it = s.it;
        try it.step(1);
        var v = vp.*;
        if (v == .object) {
            const f = try it.get(v.object, .{ .str = "toJSON" });
            if (f.isCallable()) v = try it.call(f, v, &.{try it.keyValue(key)});
        }
        if (s.replacer.isCallable()) v = try it.call(s.replacer, .{ .object = holder }, &.{ try it.keyValue(key), v });
        if (v == .object) switch (v.object.class) {
            .number => v = Value.num(try it.toNumber(v)),
            .string => v = Value.str(try it.toString(v)),
            .boolean => v = v.object.data.prim,
            else => {},
        };
        switch (v) {
            .null => try s.append("null"),
            .boolean => |b| try s.append(if (b) "true" else "false"),
            .string => |t| try s.quote(t),
            .number => |x| try s.append(if (std.math.isFinite(x)) try num.toString(it.a, x) else "null"),
            .object => |o| {
                if (o.callable()) return false;
                if (try it.isArray(v)) try s.array(o) else try s.object(o);
            },
            .undefined, .symbol => return false,
        }
        return true;
    }

    fn quote(s: *Stringifier, t: []const u8) Err!void {
        const a = s.it.a;
        try s.out.append(a, '"');
        var i: usize = 0;
        while (i < t.len) {
            const u, const n = ustr.unitAt(t, i);
            switch (u) {
                '"' => try s.out.appendSlice(a, "\\\""),
                '\\' => try s.out.appendSlice(a, "\\\\"),
                8 => try s.out.appendSlice(a, "\\b"),
                12 => try s.out.appendSlice(a, "\\f"),
                '\n' => try s.out.appendSlice(a, "\\n"),
                '\r' => try s.out.appendSlice(a, "\\r"),
                '\t' => try s.out.appendSlice(a, "\\t"),
                0...7, 11, 14...0x1F => try s.out.print(a, "\\u{x:0>4}", .{u}),
                0xD800...0xDBFF => {
                    // A pair stays; a lone surrogate is escaped.
                    if (i + n < t.len) {
                        const v, _ = ustr.unitAt(t, i + n);
                        if (v >= 0xDC00 and v <= 0xDFFF) {
                            try s.out.appendSlice(a, t[i .. i + 2 * n]);
                            i += 2 * n;
                            continue;
                        }
                    }
                    try s.out.print(a, "\\u{x:0>4}", .{u});
                },
                0xDC00...0xDFFF => try s.out.print(a, "\\u{x:0>4}", .{u}),
                else => try s.out.appendSlice(a, t[i .. i + n]),
            }
            i += n;
        }
        try s.out.append(a, '"');
        try s.it.checkString(s.out.items.len);
    }

    fn enter(s: *Stringifier, o: *Object) Err!void {
        for (s.stack.items) |x| if (x == o) return s.it.throwError(.type_error, "JSON.stringify: cyclic structure", .{});
        try s.it.budget.checkStack();
        try s.stack.append(s.it.a, o);
        try s.indent.appendSlice(s.it.a, s.gap);
    }

    fn leave(s: *Stringifier) void {
        _ = s.stack.pop();
        s.indent.items.len -= s.gap.len;
    }

    fn newline(s: *Stringifier) Err!void {
        if (s.gap.len == 0) return;
        try s.out.append(s.it.a, '\n');
        try s.append(s.indent.items);
    }

    fn object(s: *Stringifier, o: *Object) Err!void {
        const it = s.it;
        try s.enter(o);
        const keys = s.keys orelse try it.ownKeys(o, true);
        try s.out.append(it.a, '{');
        var any = false;
        for (keys) |k| {
            const mark = s.out.items.len;
            if (any) try s.out.append(it.a, ',');
            try s.newline();
            var buf: [10]u8 = undefined;
            try s.quote(k.text(&buf));
            try s.out.append(it.a, ':');
            if (s.gap.len > 0) try s.out.append(it.a, ' ');
            if (try s.property(o, k)) {
                any = true;
            } else s.out.items.len = mark;
        }
        s.leave();
        if (any) try s.newline();
        try s.out.append(it.a, '}');
    }

    fn array(s: *Stringifier, o: *Object) Err!void {
        const it = s.it;
        try s.enter(o);
        const len = try it.lengthOf(o);
        try s.out.append(it.a, '[');
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            if (i > 0) try s.out.append(it.a, ',');
            try s.newline();
            if (!try s.property(o, .{ .idx = i })) try s.append("null");
        }
        s.leave();
        if (len > 0) try s.newline();
        try s.out.append(it.a, ']');
    }
};

fn stringify(it: *Interp, c: *const Call) Err!Value {
    var s: Stringifier = .{ .it = it };
    const replacer = c.arg(1);
    if (replacer.isCallable()) {
        s.replacer = replacer;
    } else if (try it.isArray(replacer)) {
        var keys: std.ArrayList(Key) = .empty;
        // The keys so far, by their text (a scan of them for each would
        // take time in proportion to the square of their number).
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        const r = replacer.object;
        const len = try it.lengthOf(r);
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            if (i % 64 == 0) try it.step(1);
            const v = try it.get(r, .{ .idx = i });
            var item: ?[]const u8 = null;
            switch (v) {
                .string => |t| item = t,
                .number => item = try it.toString(v),
                .object => |o| if (o.class == .string or o.class == .number) {
                    item = try it.toString(v);
                },
                else => {},
            }
            const t = item orelse continue;
            const k = Key.of(t);
            var b: [10]u8 = undefined;
            const text = k.text(&b);
            try it.chargeBytes(text.len);
            const gop = try seen.getOrPut(it.a, text);
            if (gop.found_existing) continue;
            if (k == .idx) gop.key_ptr.* = try it.a.dupe(u8, text);
            try keys.append(it.a, k);
        }
        s.keys = keys.items;
    }
    var space = c.arg(2);
    if (space == .object) switch (space.object.class) {
        .number => space = Value.num(try it.toNumber(space)),
        .string => space = Value.str(try it.toString(space)),
        else => {},
    };
    switch (space) {
        .number => |x| {
            const n: usize = @intFromFloat(@min(@max(num.toInteger(x), 0), 10));
            s.gap = "          "[0..n];
        },
        .string => |t| s.gap = ustr.slice(t, 0, 10),
        else => {},
    }
    const wrapper = try it.newPlain();
    try it.addData(wrapper, "", c.arg(0));
    if (!try s.property(wrapper, .{ .str = "" })) return .undefined;
    return Value.str(ustr.fit(u8, it.a, &s.out));
}
