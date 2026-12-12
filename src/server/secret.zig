//! Memory for secrets (private keys, passwords) that the server handles
//! for one request: an allocator that overwrites every block with zeros
//! before it gives it back, so nothing of a key stays in freed memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Wraps `parent` (which must be thread-safe when this one is shared).
/// Blocks are zeroed when freed and when shrunk; growing a block never
/// moves it here, since the copy left behind could not be cleared, so
/// callers allocate a new block, copy, and free (zero) the old one.
pub const ZeroingAllocator = struct {
    parent: Allocator,

    pub fn allocator(z: *ZeroingAllocator) Allocator {
        return .{ .ptr = z, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const z: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        return z.parent.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const z: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        // The tail is cleared before the parent is asked: once shrunk, it
        // may already belong to another allocation. A caller that shrinks
        // gives up the tail's contents whether or not it succeeds.
        if (new_len < memory.len) {
            std.crypto.secureZero(u8, memory[new_len..]);
        }
        return z.parent.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        // In place only: a moved block would leave its old copy behind.
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const z: *ZeroingAllocator = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        z.parent.rawFree(memory, alignment, ret_addr);
    }
};

test ZeroingAllocator {
    // A parent whose memory the test can inspect after the frees.
    var backing: [4096]u8 = undefined;
    @memset(&backing, 0xAA);
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    var z: ZeroingAllocator = .{ .parent = fba.allocator() };
    const a = z.allocator();

    const key = try a.alloc(u8, 64);
    @memset(key, 'k');
    a.free(key);

    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, "secret password");
    try list.appendNTimes(a, 's', 300); // grows: the old block is freed, zeroed
    list.shrinkAndFree(a, 4);
    list.deinit(a);

    var arena: std.heap.ArenaAllocator = .init(a);
    _ = try arena.allocator().dupe(u8, "-----BEGIN PRIVATE KEY-----");
    arena.deinit();

    // Whatever was handed out is zero again; the rest was never touched.
    for (backing) |b| if (b != 0 and b != 0xAA) return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOfScalar(u8, &backing, 0) != null);
}
