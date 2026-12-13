//! Starting through Android's system linker.
//!
//! Termux on Android 10 and later cannot execute files in its data
//! directory, so it starts every program as `/system/bin/linker64 <program>
//! <args>`. The linker loads and relocates the program, then jumps to its
//! entry point with the start-up block the kernel wrote for the linker:
//! argv[0] is the linker, and AT_PHDR, AT_PHNUM and AT_ENTRY describe the
//! linker's image. Zig's start code finds the program headers through
//! AT_PHDR, to relocate the program and to set up thread-local storage, so
//! the Linux release builds enter at `start`, which corrects the block and
//! then continues at Zig's `_start`.
//!
//! Such a process cannot execute those files either, so `linker_path`
//! records the linker for the programs this one starts.
//!
//! The linker has already relocated the program when it gets here; Zig's
//! start code relocates it again with the same load address, which writes
//! the same values. build.zig leaves out the RELRO segment, which the linker
//! would otherwise make read-only before that second pass.

const std = @import("std");
const builtin = @import("builtin");

/// Whether this build enters at `start`: the static position-independent
/// Linux release builds, which build.zig gives this entry point.
pub const enabled = builtin.os.tag == .linux and
    builtin.link_mode == .static and
    builtin.position_independent_executable and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

pub const entry_symbol = "pdftools_start";

/// The system linker this process was started through, or null when the
/// kernel started it.
pub var linker_path: ?[*:0]const u8 = null;

comptime {
    if (enabled) {
        @export(&start, .{ .name = entry_symbol });
        // Named, so that `start` can pass its address without relocation.
        @export(&linker_path, .{ .name = "pdftools_linker_path", .visibility = .hidden });
    }
}

/// The linker refuses an arm64 program whose TLS segment is aligned to less
/// than 64 bytes (it keeps its own slots at the start of the thread's TLS).
/// This variable raises the segment's alignment to 64.
threadlocal var tls_alignment: u8 align(64) = 0;

/// Called first thing in main. Keeps `tls_alignment`, and with it the
/// segment's alignment, in the build. When the linker started the process,
/// its crash handlers are still installed for the signals that Zig's start
/// code leaves alone, SIGSYS from Android's seccomp filter among them. They
/// run bionic code that expects bionic's thread data, so they fault in turn
/// and the process dies of SIGSEGV with no report; the default actions are
/// restored instead.
pub fn init() void {
    if (!enabled) return;
    std.mem.doNotOptimizeAway(&tls_alignment);
    if (linker_path == null) return;
    const linux = std.os.linux;
    const default: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    // 35 is bionic's debugger signal.
    for ([_]linux.SIG{ .ABRT, .STKFLT, .SYS, .TRAP, @fromBackingInt(@intCast(35)) }) |sig| {
        _ = linux.sigaction(sig, &default, null);
    }
    if (!std.options.enable_segfault_handler) {
        for ([_]linux.SIG{ .SEGV, .ILL, .BUS, .FPE }) |sig| _ = linux.sigaction(sig, &default, null);
    }
}

/// Passes the start-up block, this image's ELF header and `linker_path` to
/// `fixStartBlock`, then continues at Zig's entry point with the stack as it
/// was.
fn start() callconv(.naked) noreturn {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ mov x0, sp
            \\ adrp x1, __ehdr_start
            \\ add x1, x1, :lo12:__ehdr_start
            \\ adrp x2, pdftools_linker_path
            \\ add x2, x2, :lo12:pdftools_linker_path
            \\ bl %[fix]
            \\ b _start
            :
            : [fix] "X" (&fixStartBlock),
        ),
        .x86_64 => asm volatile (
            \\ movq %%rsp, %%rdi
            \\ leaq __ehdr_start(%%rip), %%rsi
            \\ leaq pdftools_linker_path(%%rip), %%rdx
            \\ callq %[fix:P]
            \\ jmp _start
            :
            : [fix] "X" (&fixStartBlock),
        ),
        else => unreachable,
    }
}

/// Runs before relocation and before thread-local storage exists, so it
/// reads and writes only through its arguments.
fn fixStartBlock(
    block: [*]usize,
    ehdr: *const std.elf.Elf64_Ehdr,
    linker: *?[*:0]const u8,
) callconv(.c) void {
    @setRuntimeSafety(false);
    @disableInstrumentation();

    // argc, argv and its null, the environment and its null, then the
    // auxiliary vector of (type, value) pairs ending with AT_NULL.
    const argc = block[0];
    var i: usize = argc + 2;
    while (block[i] != 0) i += 1;
    i += 1;
    const auxv = i;
    var at_entry: usize = 0;
    while (block[i] != std.elf.AT.NULL) : (i += 2) {
        if (block[i] == std.elf.AT.ENTRY) at_entry = block[i + 1];
    }
    const end = i + 2;

    const base = @intFromPtr(ehdr);
    const entry = base + ehdr.e_entry;
    // The kernel started the program itself.
    if (at_entry == entry or argc < 2) return;

    linker.* = @ptrFromInt(block[1]);

    // Drop the linker from argv by moving everything after argc down one
    // word. Volatile, so that the loop is not turned into a memmove call.
    const w: [*]volatile usize = block;
    w[0] = argc - 1;
    var j: usize = 1;
    while (j < end - 1) : (j += 1) w[j] = w[j + 1];

    var k = auxv - 1;
    while (w[k] != std.elf.AT.NULL) : (k += 2) {
        const t = w[k];
        if (t == std.elf.AT.PHDR) {
            w[k + 1] = base + ehdr.e_phoff;
        } else if (t == std.elf.AT.PHNUM) {
            w[k + 1] = ehdr.e_phnum;
        } else if (t == std.elf.AT.ENTRY) {
            w[k + 1] = entry;
        }
    }
}
