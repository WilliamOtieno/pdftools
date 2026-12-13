const std = @import("std");

/// build.zig.zon holds the version; the binary and the packages read it from here.
const manifest: struct {
    name: @EnumLiteral(),
    version: []const u8,
    fingerprint: u64,
    minimum_zig_version: []const u8,
    dependencies: struct {},
    paths: []const []const u8,
} = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);
    const options_mod = options.createModule();

    // The PDF library: object model, parser, writer, and all document operations.
    const pdf_mod = b.addModule("pdf", .{
        .root_source_file = b.path("src/pdf/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "pdftools",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "pdf", .module = pdf_mod },
                .{ .name = "build_options", .module = options_mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run pdftools");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // `zig build release`: optimized binaries for every supported platform
    // in zig-out/release/. ReleaseSafe keeps the runtime safety checks: a
    // bug reached by a hostile file stops the program instead of corrupting
    // memory, for about 10-25% more time than ReleaseFast.
    // -Drelease-target=<name>, once or more, builds only those platforms,
    // so CI can build them in parallel jobs.
    const release_step = b.step("release", "Build release binaries for all platforms");
    const release_only = b.option([]const []const u8, "release-target", "Build only this release platform, e.g. linux-x86_64; repeat for more (default: all)");
    const freebsd_min: std.Target.Query.OsVersion = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } };
    const release_targets = [_]struct { name: []const u8, query: std.Target.Query }{
        .{ .name = "linux-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl } },
        .{ .name = "linux-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl } },
        .{ .name = "macos-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos } },
        .{ .name = "macos-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos } },
        .{ .name = "windows-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu } },
        .{ .name = "windows-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu } },
        // FreeBSD binaries link the system libc; built for 14.0 they run on 14 and 15.
        .{ .name = "freebsd-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .freebsd, .os_version_min = freebsd_min } },
        .{ .name = "freebsd-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .freebsd, .os_version_min = freebsd_min } },
    };
    for (release_only orelse &.{}) |name| {
        for (release_targets) |rt| {
            if (std.mem.eql(u8, name, rt.name)) break;
        } else {
            var names: std.ArrayList(u8) = .empty;
            for (release_targets) |rt| names.print(b.allocator, " {s}", .{rt.name}) catch @panic("OOM");
            release_step.dependOn(&b.addFail(b.fmt("unknown release target '{s}'; the targets are:{s}", .{ name, names.items })).step);
        }
    }
    for (release_targets) |rt| {
        if (release_only) |only| {
            for (only) |name| {
                if (std.mem.eql(u8, name, rt.name)) break;
            } else continue;
        }
        const rel_target = b.resolveTargetQuery(rt.query);
        const rel_pdf = b.createModule(.{
            .root_source_file = b.path("src/pdf/root.zig"),
            .target = rel_target,
            .optimize = .ReleaseSafe,
        });
        const rel_exe = b.addExecutable(.{
            .name = "pdftools",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = rel_target,
                .optimize = .ReleaseSafe,
                .strip = true,
                .imports = &.{
                    .{ .name = "pdf", .module = rel_pdf },
                    .{ .name = "build_options", .module = options_mod },
                },
            }),
        });
        // Termux on recent Android starts programs through
        // /system/bin/linker64, which loads only position-independent
        // executables ("has unexpected e_type: 2" otherwise) and makes the
        // RELRO segment read-only before Zig's start code relocates it
        // again. src/linker_exec.zig is the entry point that prepares the
        // process for Zig's start code in that case.
        if (rel_target.result.os.tag == .linux) {
            rel_exe.pie = true;
            rel_exe.link_z_relro = false;
            rel_exe.entry = .{ .symbol_name = "pdftools_start" };
        }
        const install = b.addInstallArtifact(rel_exe, .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("release/{s}", .{rt.name}) } },
        });
        release_step.dependOn(&install.step);
    }

    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this");
    const filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};

    // -Dtest-optimize builds the tests in another mode than the program, so
    // one run can build Debug tests and a ReleaseSafe program side by side.
    const test_optimize = b.option(std.builtin.OptimizeMode, "test-optimize", "Optimization mode of the unit tests (default: -Doptimize)") orelse optimize;
    var test_pdf_mod = pdf_mod;
    var test_exe_mod = exe.root_module;
    if (test_optimize != optimize) {
        test_pdf_mod = b.createModule(.{
            .root_source_file = b.path("src/pdf/root.zig"),
            .target = target,
            .optimize = test_optimize,
        });
        test_exe_mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = test_optimize,
            .imports = &.{
                .{ .name = "pdf", .module = test_pdf_mod },
                .{ .name = "build_options", .module = options_mod },
            },
        });
    }

    const lib_tests = b.addTest(.{ .root_module = test_pdf_mod, .filters = filters });
    const exe_tests = b.addTest(.{ .root_module = test_exe_mod, .filters = filters });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
}
