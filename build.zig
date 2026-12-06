// SPDX-License-Identifier: CC0-1.0

const std = @import("std");

const c_flags = [_][]const u8{ "-std=c11", "-Wall", "-Wextra", "-Werror" };

/// The C core under the Zig API is optimised in a Debug build too, without
/// the sanitizer a Debug module turns on: it is the platform's loader and a
/// few loops.
const optimised_c_flags = [_][]const u8{ "-O2", "-fno-sanitize=all", "-Wno-unused-command-line-argument" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The importable module. Consumers do:
    //   const dyn = @import("fluxion_dyn");
    // The Zig API is over the C core
    // (Code/Foundation/System/Implementation/fluxion_dyn.c), which is always
    // built optimised, a Debug build included: it is the platform's loader
    // and a few loops, and a debug build of it says nothing anyone wants.
    const mod = b.addModule("fluxion_dyn", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCore(b, mod, target);

    // zig build test
    const tests = b.addTest(.{
        .name = "fluxion-dyn-tests",
        .root_module = mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the library test suite");
    test_step.dependOn(&run_tests.step);

    // The library as a wasm32 build has it - no run-time loading, every open
    // NotSupported - built and never run: a platform with nothing to load is
    // still one that has to build.
    const wasm = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm_lib = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = wasm, .optimize = .small });
    addCore(b, wasm_lib, wasm);
    const wasm_check = b.addExecutable(.{ .name = "fluxion-dyn-wasm-check", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/wasm_check.zig"),
        .target = wasm,
        .optimize = .small,
        .imports = &.{.{ .name = "fluxion_dyn", .module = wasm_lib }},
    }) });
    wasm_check.entry = .disabled;
    wasm_check.rdynamic = true;
    _ = wasm_check.getEmittedBin();
    test_step.dependOn(&wasm_check.step);

    // zig build example
    const example_mod = b.createModule(.{
        .root_source_file = b.path("Data/Samples/demo.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fluxion_dyn", .module = mod }},
    });
    const example = b.addExecutable(.{
        .name = "fluxion-dyn-demo",
        .root_module = example_mod,
    });
    b.installArtifact(example);

    const run_example = b.addRunArtifact(example);
    run_example.step.dependOn(b.getInstallStep());
    const example_step = b.step("example", "Build and run the demo program");
    example_step.dependOn(&run_example.step);

    // zig build bench [-- --out dyn.json]: opening libraries and loading
    // tables timed, written as fluxion-bench-v1 when asked. Always optimised,
    // the library too: an imported module keeps its own mode, so it gets a
    // copy built the bench's way.
    const bench_optimize: std.lang.Optimize = if (optimize == .debug) .fast else optimize;
    const bench_lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = bench_optimize,
    });
    addCore(b, bench_lib, target);
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("Tools/Bench/bench.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{.{ .name = "fluxion_dyn", .module = bench_lib }},
    });
    const bench = b.addExecutable(.{ .name = "fluxion-dyn-bench", .root_module = bench_mod });
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    b.step("bench", "Time opening libraries and loading tables").dependOn(&run_bench.step);

    // zig build native: the C core alone, as a shared library (what C#, C3
    // and any other language loads) and a static one, with its header. C
    // only; Zig is the compiler driver here and nothing of it is linked in.
    // Optimised in a Debug build too, as under the Zig API.
    const c_optimize: std.lang.Optimize = if (optimize == .debug) .fast else optimize;
    const static = b.addLibrary(.{ .name = "fluxion_dyn_static", .linkage = .static, .root_module = cModule(b, target, c_optimize, false) });
    const shared = b.addLibrary(.{ .name = "fluxion_dyn", .linkage = .dynamic, .root_module = cModule(b, target, c_optimize, true) });
    shared.installHeader(b.path("Code/Foundation/System/fluxion_dyn.h"), "fluxion_dyn.h");
    shared.installHeader(b.dependency("fluxion_foundation", .{}).path("Code/Foundation/Basics/fluxion_basics.h"), "fluxion_basics.h");
    const install_shared = b.addInstallArtifact(shared, .{});
    const install_static = b.addInstallArtifact(static, .{});
    const native_step = b.step("native", "Build the C core as a shared and a static library");
    native_step.dependOn(&install_shared.step);
    native_step.dependOn(&install_static.step);

    // zig build test-native: the C API from C, against the static library.
    const c_test_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    c_test_mod.addIncludePath(b.path("Code/Foundation/System"));
    useFoundation(b, c_test_mod);
    c_test_mod.addCSourceFile(.{ .file = b.path("UnitTests/FoundationTest/System/native_c.c"), .flags = &c_flags });
    c_test_mod.linkLibrary(static);
    const c_tests = b.addExecutable(.{ .name = "fluxion-dyn-c-tests", .root_module = c_test_mod });
    const native_tests = b.step("test-native", "Run the C API tests");
    native_tests.dependOn(&b.addRunArtifact(c_tests).step);
    test_step.dependOn(native_tests);

    // zig build test-bin: the Zig and C test programs built and installed
    // into zig-out/test, not run - for a target this machine cannot run.
    const test_bins = b.step("test-bin", "Build the test programs without running them");
    for ([_]*std.Build.Step.Compile{ tests, c_tests }) |artifact| {
        test_bins.dependOn(&b.addInstallArtifact(artifact, .{ .dest_dir = .{ .override = .{ .custom = "test" } } }).step);
    }

    // A C library Zig does not ship - Android's, from the NDK - named by a
    // libc paths file, as `zig libc` writes them.
    if (b.option([]const u8, "libc-file", "A libc paths file for the test programs and the native libraries (the Android NDK's)")) |libc| {
        for ([_]*std.Build.Step.Compile{ tests, c_tests, static, shared }) |artifact| artifact.setLibCFile(.{ .cwd_relative = libc });
        // An Android program is linked against the system's libc.so, never
        // statically.
        if (target.result.abi.isAndroid()) for ([_]*std.Build.Step.Compile{ tests, c_tests }) |artifact| {
            artifact.linkage = .dynamic;
        };
    }

    // zig build test-managed: the shared library, and the C# binding's tests
    // run against it (.NET 10).
    const dotnet = b.option([]const u8, "dotnet", "Path to the .NET SDK executable") orelse "dotnet";
    const managed = b.addSystemCommand(&.{ dotnet, "run", "--project" });
    managed.addFileArg(b.path("UnitTests/FoundationTest/System/Fluxion.Dyn.Tests/Fluxion.Dyn.Tests.csproj"));
    managed.addArgs(&.{ "--configuration", "Release" });
    managed.addDirectoryArg2(.{ .relative = .{ .base = if (target.result.os.tag == .windows) .install_bin else .install_lib } }, .{ .prefix = "--property:FluxionDynNativeDir=" });
    managed.step.dependOn(&install_shared.step);
    b.step("test-managed", "Build the shared library and run the C# tests against it").dependOn(&managed.step);

    // zig build test-c3: the C3 module's tests, compiled and run by c3c
    // (0.8 or later). Linked against the shared library on Windows, found in
    // the working directory there; against the static one elsewhere.
    const c3c = b.option([]const u8, "c3c", "Path to the C3 compiler") orelse "c3c";
    const c3 = b.addSystemCommand(&.{ c3c, "compile-test" });
    c3.addFileArg(b.path("Code/Foundation/System/C3/fluxion_dyn.c3"));
    c3.addFileArg(b.path("UnitTests/FoundationTest/System/dyn_tests.c3"));
    const windows = target.result.os.tag == .windows;
    const linked = if (windows) shared else static;
    const linked_dir = linked.getEmittedBin().dirname();
    c3.addArg("-L");
    c3.addDirectoryArg(linked_dir);
    c3.addArgs(&.{ "-l", if (windows) "fluxion_dyn" else "fluxion_dyn_static" });
    // Everything c3c writes goes into a directory of its own, never into the
    // one it links from.
    c3.addArg("--build-dir");
    _ = c3.addOutputDirectoryArg("build");
    c3.addArg("--obj-out");
    _ = c3.addOutputDirectoryArg("obj");
    c3.addArg("--output-dir");
    _ = c3.addOutputDirectoryArg("bin");
    c3.addArgs(&.{ "-o", "fluxion-dyn-c3-tests" });
    if (windows) {
        _ = shared.getEmittedImplib();
        c3.setCwd(linked_dir);
    }
    c3.has_side_effects = true;
    b.step("test-c3", "Run the C3 module's tests against the C core").dependOn(&c3.step);

    // zig build docs -> zig-out/docs
    const docs_lib = b.addLibrary(.{
        .name = "fluxion-dyn",
        .root_module = mod,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate API documentation into zig-out/docs");
    docs_step.dependOn(&install_docs.step);
}

/// Whether the target has run-time loading at all. The same list as
/// `library.backend`: what is not on it builds the C core with
/// `FX_DYN_NO_LOADER`, so the two never disagree.
fn hasLoader(target: std.Build.ResolvedTarget) enum { windows, posix, none } {
    return switch (target.result.os.tag) {
        .windows => .windows,
        .linux, .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos => .posix,
        else => .none,
    };
}

/// The C core under `mod`, compiled as part of whatever `mod` ends up in -
/// so a consumer's C library settings (an Android NDK's, say) reach it - and
/// optimised whatever `mod` is: the flags after Zig's own win.
fn addCore(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const loader = hasLoader(target);
    mod.addIncludePath(b.path("Code/Foundation/System"));
    useFoundation(b, mod);
    var flags: std.ArrayList([]const u8) = .empty;
    flags.appendSlice(b.allocator, &c_flags) catch @panic("OOM");
    flags.appendSlice(b.allocator, &optimised_c_flags) catch @panic("OOM");
    if (loader == .none) flags.append(b.allocator, "-DFX_DYN_NO_LOADER") catch @panic("OOM");
    mod.addCSourceFile(.{ .file = b.path("Code/Foundation/System/Implementation/fluxion_dyn.c"), .flags = flags.items });
    switch (loader) {
        // dlopen is the C library's, and on older glibc libdl's: linking libc
        // brings in whichever this one has.
        .posix => mod.link_libc = true,
        .windows => mod.linkSystemLibrary("kernel32", .{}),
        .none => {},
    }
}

/// The C core on its own: for a shared library, its API exported.
fn cModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, shared: bool) *std.Build.Module {
    const loader = hasLoader(target);
    const m = b.createModule(.{
        .target = target,
        .optimize = optimize,
        // libc for dlopen. Windows needs nothing but kernel32 - and a DLL,
        // the C runtime's entry point - and a platform with no loader
        // nothing at all.
        .link_libc = if (loader == .posix or (shared and loader == .windows)) true else null,
        .pic = if (target.result.cpu.arch.isWasm()) null else true,
    });
    if (loader == .windows) m.linkSystemLibrary("kernel32", .{});
    m.addIncludePath(b.path("Code/Foundation/System"));
    useFoundation(b, m);
    var flags: std.ArrayList([]const u8) = .empty;
    flags.appendSlice(b.allocator, &c_flags) catch @panic("OOM");
    if (shared) flags.appendSlice(b.allocator, &.{ "-DFX_DYN_SHARED", "-DFX_DYN_BUILD" }) catch @panic("OOM");
    if (loader == .none) flags.append(b.allocator, "-DFX_DYN_NO_LOADER") catch @panic("OOM");
    m.addCSourceFile(.{ .file = b.path("Code/Foundation/System/Implementation/fluxion_dyn.c"), .flags = flags.items });
    return m;
}

/// The Fluxion Foundation's headers: fluxion_basics.h, which the C header
/// includes, and fluxion_test.h, which the C tests do.
fn useFoundation(b: *std.Build, m: anytype) void {
    const foundation = b.dependency("fluxion_foundation", .{});
    m.addIncludePath(foundation.path("Code/Foundation/Basics"));
    m.addIncludePath(foundation.path("Code/Foundation/Testing"));
}
