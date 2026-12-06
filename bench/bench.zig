// SPDX-License-Identifier: CC0-1.0

//! Opening shared libraries and filling tables of entry points, timed, on the
//! library every process on this platform already has: what a renderer does
//! at start-up, when it probes for the graphics APIs and loads a table of a
//! few hundred commands.
//!
//!   zig build bench                          timings, printed
//!   zig build bench -- --out dyn.json        and written as fluxion-bench-v1
//!   zig build bench -- --only table          the cases whose name has this in it
//!   zig build bench -- --rounds 15           more rounds (9 by default)
//!
//! Nothing is random here; the inputs are names fixed in this file. Each
//! round repeats the operation until it has taken at least 30 ms; the median
//! and the 95th percentile of the rounds are kept, per operation.

const std = @import("std");
const builtin = @import("builtin");
const dyn = @import("fluxion_dyn");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const lib_name = "dyn";

const is_windows = builtin.target.os.tag == .windows;
const is_apple = builtin.target.os.tag.isDarwin();

/// A library every process here already has loaded, and entry points it
/// certainly exports.
const host_library: [:0]const u8 = if (is_windows) "kernel32.dll" else if (is_apple) "libSystem.B.dylib" else "libc.so.6";
const host_symbol: [:0]const u8 = if (is_windows) "GetTickCount64" else "clock";

const host_exports: []const [:0]const u8 = if (is_windows) &.{
    "GetTickCount64",            "GetCurrentProcessId",     "GetCurrentThreadId",        "GetLastError",
    "SetLastError",              "Sleep",                   "SleepEx",                   "CloseHandle",
    "CreateFileW",               "ReadFile",                "WriteFile",                 "GetFileSizeEx",
    "SetFilePointerEx",          "FlushFileBuffers",        "DeleteFileW",               "MoveFileExW",
    "CreateDirectoryW",          "RemoveDirectoryW",        "FindFirstFileW",            "FindNextFileW",
    "FindClose",                 "GetFileAttributesW",      "GetFileAttributesExW",      "GetFullPathNameW",
    "GetModuleHandleW",          "GetModuleFileNameW",      "LoadLibraryExW",            "FreeLibrary",
    "GetProcAddress",            "VirtualAlloc",            "VirtualFree",               "VirtualProtect",
    "HeapAlloc",                 "HeapFree",                "GetProcessHeap",            "CreateEventW",
    "SetEvent",                  "ResetEvent",              "WaitForSingleObject",       "WaitForMultipleObjects",
    "CreateThread",              "ExitThread",              "GetExitCodeThread",         "QueryPerformanceCounter",
    "QueryPerformanceFrequency", "GetSystemInfo",           "GetSystemTimeAsFileTime",   "MultiByteToWideChar",
    "WideCharToMultiByte",       "GetEnvironmentVariableW", "SetEnvironmentVariableW",   "GetCommandLineW",
    "GetStdHandle",              "WriteConsoleW",           "InitializeCriticalSection", "EnterCriticalSection",
    "LeaveCriticalSection",      "DeleteCriticalSection",   "InitializeSRWLock",         "AcquireSRWLockExclusive",
    "ReleaseSRWLockExclusive",   "CreateIoCompletionPort",  "GetQueuedCompletionStatus", "ReadDirectoryChangesW",
} else &.{
    "malloc",  "free",    "calloc",   "realloc",  "memcpy",  "memmove",   "memset", "memcmp",
    "strlen",  "strcmp",  "strncmp",  "strchr",   "strrchr", "strstr",    "strdup", "strtol",
    "strtod",  "printf",  "fprintf",  "snprintf", "puts",    "fputs",     "fwrite", "fread",
    "fopen",   "fclose",  "fflush",   "fseek",    "ftell",   "open",      "close",  "read",
    "write",   "lseek",   "stat",     "fstat",    "unlink",  "rename",    "mkdir",  "rmdir",
    "opendir", "readdir", "closedir", "getenv",   "setenv",  "clock",     "time",   "nanosleep",
    "getpid",  "abort",   "exit",     "atexit",   "qsort",   "bsearch",   "abs",    "labs",
    "isalpha", "isdigit", "isspace",  "tolower",  "toupper", "sigaction", "raise",  "dlopen",
};

/// Names no library has, as a newer command a driver may lack: each costs a
/// lookup under every suffix as well.
const absent_names: []const [:0]const u8 = &.{
    "fxBenchAbsentEntryPoint00", "fxBenchAbsentEntryPoint01", "fxBenchAbsentEntryPoint02", "fxBenchAbsentEntryPoint03",
    "fxBenchAbsentEntryPoint04", "fxBenchAbsentEntryPoint05", "fxBenchAbsentEntryPoint06", "fxBenchAbsentEntryPoint07",
    "fxBenchAbsentEntryPoint08", "fxBenchAbsentEntryPoint09", "fxBenchAbsentEntryPoint10", "fxBenchAbsentEntryPoint11",
    "fxBenchAbsentEntryPoint12", "fxBenchAbsentEntryPoint13", "fxBenchAbsentEntryPoint14", "fxBenchAbsentEntryPoint15",
};

/// A table whose fields are `names`, every one an entry point asked about but
/// not described: `?*const anyopaque`.
fn TableOf(comptime names: []const [:0]const u8) type {
    var field_names: [names.len][]const u8 = undefined;
    for (names, 0..) |n, k| field_names[k] = n;
    return @Struct(.auto, null, &field_names, &@splat(?*const anyopaque), &@splat(.{}));
}

const HostTable = TableOf(host_exports);
const HostAndAbsentTable = TableOf(host_exports ++ absent_names);

/// The graphics libraries a renderer looks for, and the symbol that says each
/// is what it claims to be.
const Probe = struct { names: []const [:0]const u8, entry: [:0]const u8 };
const graphics: []const Probe = if (is_windows) &.{
    .{ .names = &.{"d3d12.dll"}, .entry = "D3D12CreateDevice" },
    .{ .names = &.{"d3d11.dll"}, .entry = "D3D11CreateDevice" },
    .{ .names = &.{"dxgi.dll"}, .entry = "CreateDXGIFactory1" },
    .{ .names = &.{"opengl32.dll"}, .entry = "wglGetProcAddress" },
    .{ .names = &.{"vulkan-1.dll"}, .entry = "vkGetInstanceProcAddr" },
} else if (is_apple) &.{
    .{ .names = &.{ "libvulkan.dylib", "libvulkan.1.dylib" }, .entry = "vkGetInstanceProcAddr" },
    .{ .names = &.{"libMoltenVK.dylib"}, .entry = "vkGetInstanceProcAddr" },
    .{ .names = &.{"libGLESv2.dylib"}, .entry = "glGetString" },
} else &.{
    .{ .names = &.{ "libvulkan.so.1", "libvulkan.so" }, .entry = "vkGetInstanceProcAddr" },
    .{ .names = &.{ "libGL.so.1", "libGL.so" }, .entry = "glXGetProcAddress" },
    .{ .names = &.{ "libGLESv2.so.2", "libGLESv2.so" }, .entry = "glGetString" },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_path: ?[]const u8 = null;
    var rounds: usize = 9;
    var only: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, a, "--out")) {
            out_path = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--only")) {
            only = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--rounds")) {
            rounds = try std.fmt.parseInt(usize, value, 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--quick")) {
            rounds = 5;
        } else {
            std.debug.print("unknown argument: {s}\n", .{a});
            return error.BadArgument;
        }
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    if (dyn.backend == .none) {
        try out.print("no shared libraries on this platform: nothing to time\n", .{});
        return;
    }

    var host = try dyn.openSystem(host_library);
    defer host.close();
    // Every name must be there, or the table cases would be timing misses.
    var check: HostTable = undefined;
    if (dyn.tryLoad(&check, &host, .{}).loaded != host_exports.len) {
        std.debug.print("{s} lacks {s}\n", .{ host_library, dyn.firstMissing(HostTable, &host) orelse "?" });
        return error.HostExportMissing;
    }

    var present: usize = 0;
    for (graphics) |g| {
        var lib = dyn.openAny(g.names) catch continue;
        present += 1;
        lib.close();
    }

    var h: Harness = .{ .gpa = gpa, .io = io, .arena = arena, .out = out, .rounds = rounds, .only = only };
    try h.header();

    try h.run("open-close-loaded-system-library", 0, 1, openClose, .{});
    try h.run("probe-graphics-libraries", 0, graphics.len, probeGraphics, .{});
    try h.run("probe-then-open-again-graphics-libraries", 0, graphics.len, probeThenOpenAgain, .{});
    try h.run("probe-and-hand-over-graphics-libraries", 0, graphics.len, probeAndHandOver, .{});
    try h.run("locate-graphics-libraries", 0, graphics.len, locateGraphics, .{});
    try h.run("get-symbol-found", 0, 1, getSymbol, .{ &host, host_symbol });
    try h.run("get-symbol-missing", 0, 1, getSymbol, .{ &host, absent_names[0] });
    try h.run(std.fmt.comptimePrint("bind-table-{d}", .{host_exports.len}), 0, host_exports.len, bindHost, .{&host});
    try h.run(std.fmt.comptimePrint("try-load-table-{d}-with-{d}-absent-2-suffixes", .{ host_exports.len, absent_names.len }), 0, host_exports.len + absent_names.len, tryLoadWithAbsent, .{&host});
    try h.run(std.fmt.comptimePrint("chain-bind-table-{d}-context-misses", .{host_exports.len}), 0, host_exports.len, bindThroughChain, .{&host});

    try out.print("\n{d} of {d} graphics libraries present here; {d} names in a table\n", .{ present, graphics.len, host_exports.len });

    if (out_path) |path| try h.writeJson(path);
}

// -------------------------------------------------------------------------
// The operations
// -------------------------------------------------------------------------

fn openClose() !void {
    var lib = try dyn.openSystem(host_library);
    std.mem.doNotOptimizeAway(&lib);
    lib.close();
}

/// What a renderer does once at start-up: which APIs are installed, and is
/// each what it claims to be.
fn probeGraphics() !void {
    var found: usize = 0;
    for (graphics) |g| {
        var lib = dyn.openAny(g.names) catch continue;
        defer lib.close();
        found += @intFromBool(lib.get(g.entry) != null);
    }
    std.mem.doNotOptimizeAway(found);
}

/// What a probe that closes what it found costs the backend that is picked
/// after it: the library is loaded for the probe, unloaded, and loaded again.
fn probeThenOpenAgain() !void {
    var found: usize = 0;
    for (graphics) |g| {
        {
            var lib = dyn.openAny(g.names) catch continue;
            defer lib.close();
            if (lib.get(g.entry) == null) continue;
        }
        // The backend, opening what the probe found.
        var again = dyn.openAny(g.names) catch continue;
        defer again.close();
        found += @intFromBool(again.get(g.entry) != null);
    }
    std.mem.doNotOptimizeAway(found);
}

/// The same, with the probe handing what it found to the backend: loaded
/// once.
fn probeAndHandOver() !void {
    var found: usize = 0;
    for (graphics) |g| {
        var lib = dyn.probe(g.names, g.entry) catch continue;
        defer lib.close();
        found += @intFromBool(lib.get(g.entry) != null);
    }
    std.mem.doNotOptimizeAway(found);
}

/// Which are installed, asked without loading any: what a launcher listing
/// the backends this machine could run needs.
fn locateGraphics() !void {
    var found: usize = 0;
    for (graphics) |g| {
        for (g.names) |name| {
            if (dyn.locate(name) != .absent) {
                found += 1;
                break;
            }
        }
    }
    std.mem.doNotOptimizeAway(found);
}

fn getSymbol(lib: *dyn.Library, name: [:0]const u8) !void {
    std.mem.doNotOptimizeAway(lib.get(name));
}

fn bindHost(lib: *dyn.Library) !void {
    var table: HostTable = undefined;
    const status = dyn.tryLoad(&table, lib, .{});
    if (status.loaded != host_exports.len) return error.HostExportMissing;
    std.mem.doNotOptimizeAway(&table);
}

fn tryLoadWithAbsent(lib: *dyn.Library) !void {
    var table: HostAndAbsentTable = undefined;
    const status = dyn.tryLoad(&table, lib, .{ .suffixes = &.{ "ARB", "EXT" } });
    if (status.absent != absent_names.len) return error.UnexpectedEntryPoint;
    std.mem.doNotOptimizeAway(&table);
}

/// The context asked first and answering nothing, the library second: what
/// `wglGetProcAddress` does for every command OpenGL 1.1 already had.
fn noContext(name: [*:0]const u8) callconv(dyn.system) ?dyn.Proc {
    std.mem.doNotOptimizeAway(name);
    return null;
}

fn bindThroughChain(lib: *dyn.Library) !void {
    var chain: dyn.Chain = .{ .context = noContext, .library = lib };
    var table: HostTable = undefined;
    const status = dyn.tryLoad(&table, &chain, .{});
    if (status.loaded != host_exports.len) return error.HostExportMissing;
    std.mem.doNotOptimizeAway(&table);
}

// -------------------------------------------------------------------------
// Timing, and fluxion-bench-v1
// -------------------------------------------------------------------------

fn millis(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// A duration in the unit that suits it, twelve columns wide.
const Duration = struct {
    ns: u64,

    pub fn format(d: Duration, w: *Io.Writer) Io.Writer.Error!void {
        const ns: f64 = @floatFromInt(d.ns);
        if (d.ns < 10_000) {
            try w.print("{d:>9} ns", .{d.ns});
        } else if (d.ns < 10 * std.time.ns_per_ms) {
            try w.print("{d:>9.2} us", .{ns / std.time.ns_per_us});
        } else {
            try w.print("{d:>9.2} ms", .{ns / std.time.ns_per_ms});
        }
    }
};

fn ratio(a: u64, b: u64) f64 {
    return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(@max(b, 1)));
}

const Extra = struct { key: []const u8, value: f64 };

const Result = struct {
    name: []const u8,
    ns_median: u64,
    ns_p95: u64,
    iters: u64,
    /// Bytes read or written per operation, for MB/s; 0 where that means nothing.
    bytes: u64,
    /// Things handled per operation (records, keys, files), for a rate of those.
    items: u64,
    extras: [4]Extra = undefined,
    extra_count: usize = 0,

    fn addExtra(r: *Result, key: []const u8, value: f64) void {
        r.extras[r.extra_count] = .{ .key = key, .value = value };
        r.extra_count += 1;
    }

    fn spreadPercent(r: Result) f64 {
        return 100 * @as(f64, @floatFromInt(r.ns_p95 - r.ns_median)) / @as(f64, @floatFromInt(@max(r.ns_median, 1)));
    }

    fn mbPerSecond(r: Result) f64 {
        return @as(f64, @floatFromInt(r.bytes)) / (1024 * 1024) / (@as(f64, @floatFromInt(@max(r.ns_median, 1))) / std.time.ns_per_s);
    }

    fn perSecond(r: Result, count: u64) f64 {
        return @as(f64, @floatFromInt(count)) / (@as(f64, @floatFromInt(@max(r.ns_median, 1))) / std.time.ns_per_s);
    }
};

const Harness = struct {
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    out: *Io.Writer,
    rounds: usize,
    only: ?[]const u8,
    results: std.ArrayList(Result) = .empty,

    const min_round_ns = 30 * std.time.ns_per_ms;
    const max_rounds = 64;

    fn header(h: *Harness) !void {
        try h.out.print("{s:<40}{s:>12}{s:>12}{s:>10}{s:>8}\n", .{ "case", "median", "p95", "MB/s", "spread" });
        try h.out.flush();
    }

    fn find(h: *Harness, name: []const u8) ?Result {
        for (h.results.items) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    /// Times `f(args...)`, which is one operation. Each round repeats it
    /// until the round has taken at least 30 ms.
    fn run(h: *Harness, name: []const u8, bytes: u64, items: u64, comptime f: anytype, args: anytype) !void {
        if (h.only) |o| if (std.mem.indexOf(u8, name, o) == null) return;
        const rounds = @min(h.rounds, max_rounds);

        // Warm up, then find how many operations fill a round.
        try @call(.auto, f, args);
        var reps: u64 = 1;
        while (true) {
            const t = Io.Timestamp.now(h.io, .awake);
            for (0..reps) |_| try @call(.auto, f, args);
            const took = nanosSince(h.io, t);
            if (took >= min_round_ns) break;
            reps = if (took == 0) reps * 16 else @max(reps + 1, reps * min_round_ns / took + reps / 8);
        }

        var samples: [max_rounds]u64 = undefined;
        for (samples[0..rounds]) |*s| {
            const t = Io.Timestamp.now(h.io, .awake);
            for (0..reps) |_| try @call(.auto, f, args);
            s.* = nanosSince(h.io, t) / reps;
        }
        const sorted = samples[0..rounds];
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        const p95_index = @min(sorted.len - 1, (sorted.len * 95 + 99) / 100 - 1);
        const r: Result = .{
            .name = name,
            .ns_median = sorted[sorted.len / 2],
            .ns_p95 = sorted[p95_index],
            .iters = reps * rounds,
            .bytes = bytes,
            .items = items,
        };
        try h.results.append(h.arena, r);
        try h.out.print("{s:<40}{f}{f}{d:>10.1}{d:>7.1}%\n", .{ name, Duration{ .ns = r.ns_median }, Duration{ .ns = r.ns_p95 }, r.mbPerSecond(), r.spreadPercent() });
        try h.out.flush();
    }

    fn writeJson(h: *Harness, path: []const u8) !void {
        var j: Io.Writer.Allocating = .init(h.gpa);
        defer j.deinit();
        const w = &j.writer;
        try w.print("{{\"schema\": \"fluxion-bench-v1\", \"lib\": \"{s}\", \"machine\": {{\"cpu\": \"{s}\", \"arch\": \"{s}\", \"os\": \"{s}\"}}, \"optimize\": \"{s}\", \"rounds\": {d},\n \"results\": [\n", .{
            lib_name, builtin.cpu.model.name, @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode), @min(h.rounds, max_rounds),
        });
        for (h.results.items, 0..) |r, k| {
            try w.print("  {{\"lib\": \"{s}\", \"case\": \"{s}\", \"better\": \"lower\", \"ns_median\": {d}, \"ns_p95\": {d}, \"bytes\": {d}, \"iters\": {d}, \"extra\": {{\"spread_pct\": {d:.2}, \"ops_s\": {d:.2}", .{
                lib_name, r.name, r.ns_median, r.ns_p95, r.bytes, r.iters, r.spreadPercent(), r.perSecond(1),
            });
            if (r.bytes > 0) try w.print(", \"mb_s\": {d:.2}", .{r.mbPerSecond()});
            if (r.items > 0) try w.print(", \"items\": {d}, \"items_s\": {d:.2}", .{ r.items, r.perSecond(r.items) });
            for (r.extras[0..r.extra_count]) |e| try w.print(", \"{s}\": {d:.3}", .{ e.key, e.value });
            try w.print("}}}}{s}\n", .{if (k + 1 < h.results.items.len) "," else ""});
        }
        try w.writeAll(" ]}\n");
        try Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = j.written() });
        try h.out.print("wrote {s}\n", .{path});
    }
};

fn nanosSince(io: Io, start: Io.Timestamp) u64 {
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake));
    return @intCast(elapsed.nanoseconds);
}
