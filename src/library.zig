// SPDX-License-Identifier: CC0-1.0

//! Opening a shared library at run time, and getting entry points out of it.
//!
//! A graphics API is not a library you link against. `d3d12.dll` is absent
//! before Windows 10, `libvulkan.so.1` comes from a GPU driver, `opengl32.dll`
//! exports the commands of 1997 and nothing since. A program that imports any
//! of those the ordinary way does not start at all where one is missing: the
//! loader fails before `main`, with no way to fall back. So it asks at run
//! time instead, and decides for itself what a missing entry point means.
//!
//! ```zig
//! var lib = try Library.openSystem("vulkan-1.dll");
//! defer lib.close();
//!
//! const entry = lib.lookup(PfnGetInstanceProcAddr, "vkGetInstanceProcAddr") orelse
//!     return error.NotAVulkanLoader;
//! ```
//!
//! Four ways in, and the choice is about where the file may come from:
//!
//!   `openSystem`  a bare name, from the system's own directories and nowhere
//!                 else. For `vulkan-1.dll`, `opengl32.dll`, `d3d12.dll`.
//!   `open`        one name or path, searched however this platform searches.
//!                 For a library shipping beside the program: ANGLE's
//!                 `libGLESv2.dll`, a MoltenVK inside an app bundle.
//!   `openAny`     the first of a list that opens.
//!   `probe`       the first of a list that opens and exports an entry point,
//!                 handed over open - so the backend that uses it does not
//!                 load it a second time.
//!   `fromHandle`  a handle somebody else opened.
//!
//! And one way to ask without loading anything: `locate`, which looks where
//! the loader would look. A launcher listing the backends a machine could run
//! wants that, rather than a load and an unload of `opengl32.dll` - tens of
//! milliseconds - for each.
//!
//! **Why `openSystem` is not just `open` with a shorter name.** On Windows,
//! `LoadLibrary("d3d12.dll")` searches the program's own directory first, so
//! anyone who can write a file next to the executable can have it loaded with
//! the process's privileges. This is old, it has a name (DLL planting), and
//! the fix is one flag: `LOAD_LIBRARY_SEARCH_SYSTEM32`. On POSIX `dlopen`
//! already has that property. What is the same on both is the rule:
//! `openSystem` refuses a name with a path in it.
//!
//! **A `Library` is itself a resolver.** It has a `get`, so `table.load(&api,
//! &lib)` reads a whole table straight out of the export table, and `Chain`
//! puts one behind a context's `getProcAddress`.
//!
//! **All of it is the C core's** (`native/fluxion_dyn.c`, `fluxion_dyn.h`),
//! which C, C3 and C# reach as well: a `Library.handle` is the C core's
//! `fx_dyn_handle`, so one can be opened here and used there.
//!
//! **Where a platform has no run-time loading** - `wasm32`, freestanding -
//! `backend` is `.none` and every entry point returns `error.NotSupported`,
//! rather than refusing to build. A program there gets its entry points from
//! somewhere else entirely.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

const native = @import("native.zig");
const resolver = @import("resolver.zig");
const table = @import("table.zig");

const windows = std.os.windows;

const Proc = resolver.Proc;

/// How this platform opens a library at run time.
pub const Backend = enum {
    /// `LoadLibraryExW`, `GetProcAddress`, `FreeLibrary`, in the C core.
    windows,
    /// `dlopen`, `dlsym`, `dlclose`, in the C core, with the C library they
    /// come from linked in.
    posix,
    /// Nothing. Not a gap in this library - the platform has no run-time
    /// loading to reach, so there is nothing to open and the entry points have
    /// to come from somewhere else.
    none,
};

/// Which one this build got. Anything outside these lists is `.none` rather
/// than a compile error, so that a cross-platform build matrix still builds.
/// The C core is built to agree: `.none` compiles it with `FX_DYN_NO_LOADER`.
pub const backend: Backend = switch (builtin.target.os.tag) {
    .windows => .windows,
    .linux,
    .driverkit,
    .ios,
    .maccatalyst,
    .macos,
    .tvos,
    .visionos,
    .watchos,
    .freebsd,
    .netbsd,
    .openbsd,
    .dragonfly,
    .illumos,
    => .posix,
    else => .none,
};

pub const OpenError = error{
    /// Nothing opened under that name. Usually it is not installed - this is
    /// the answer on a machine with no GPU driver - but a library that fails
    /// its own initialisation arrives here too, and the platform does not say
    /// which of the two it was.
    LibraryNotFound,
    /// `openSystem` was given something that is not a bare file name: empty,
    /// too long, or with a directory separator in it.
    InvalidName,
    /// Windows only: a path longer than this library converts to UTF-16 in.
    /// Said rather than truncated: a truncated path can name a real file.
    NameTooLong,
    /// This platform has no run-time library loading at all - see `backend`.
    NotSupported,
};

/// What `probe` can say on top of `OpenError`: libraries opened, and none of
/// them had the entry point asked for.
pub const ProbeError = OpenError || error{SymbolNotFound};

/// The longest name `openSystem` takes, in bytes. A system library name is a
/// dozen characters; this is generous.
pub const max_name_len = native.max_name_len;

/// The longest path `open` takes on Windows, where the name is converted to
/// UTF-16 in a buffer on the stack. Windows itself allows longer; `open` says
/// so rather than truncating.
pub const max_path_len = native.max_path_len;

/// Where `probe`, `locate` and the C core's `fx_dyn_open_any` look.
pub const Search = enum {
    /// However this platform searches: `open`.
    default,
    /// The system's own directories, and bare names only: `openSystem`.
    system,
};

/// What `locate` could tell without loading anything.
pub const Presence = enum {
    absent,
    /// Already loaded in this process, or a file is where the loader would
    /// look. Not a promise that it opens - a file can be there and still fail
    /// to load - so the open that follows still has to be checked.
    present,
    /// This platform cannot say without loading: a system library on Apple
    /// platforms lives in the dyld shared cache rather than on disk, and an
    /// Android app's own libraries in its linker namespace.
    unknown,
};

fn openError(status: native.Status) OpenError {
    return switch (status) {
        .invalid_name => error.InvalidName,
        .name_too_long => error.NameTooLong,
        .not_supported => error.NotSupported,
        else => error.LibraryNotFound,
    };
}

fn cSearch(search: Search) native.Search {
    return switch (search) {
        .default => .default,
        .system => .system,
    };
}

/// An open shared library, and the one reference to it this value owns.
///
/// Closing it unmaps the code every entry point taken out of it points at, so
/// the order at shutdown is: let go of everything the library handed out, and
/// only then `close`.
pub const Library = struct {
    handle: Handle,
    /// The name it opened under, for when which one matters - `libMoltenVK`
    /// is a different answer from `libvulkan`. Kept rather than copied, so a
    /// path built at run time has to outlive the `Library`.
    name: [:0]const u8,

    /// The platform's own handle: an `HMODULE`, or what `dlopen` returned.
    /// It is also the C core's `fx_dyn_handle`.
    pub const Handle = switch (backend) {
        .windows => windows.HMODULE,
        .posix => *anyopaque,
        .none => noreturn,
    };

    /// What an open in the C core came back with, as a `Library` or the
    /// error it was.
    fn opened(status: native.Status, handle: ?native.Handle, name: [:0]const u8) OpenError!Library {
        if (status != .ok) return openError(status);
        return switch (backend) {
            .none => unreachable,
            else => .{ .handle = @ptrCast(@alignCast(handle.?)), .name = name },
        };
    }

    /// The handle as the C core's `fx_dyn_handle`.
    fn raw(self: *const Library) ?native.Handle {
        return switch (backend) {
            .none => unreachable,
            else => @ptrCast(self.handle),
        };
    }

    /// Open one library by name or path, searched however this platform
    /// searches. For a library that ships with the program; for one that
    /// belongs to the system, `openSystem` is the safer call.
    pub fn open(path: [:0]const u8) OpenError!Library {
        if (backend == .none) return error.NotSupported;
        var handle: ?native.Handle = null;
        return opened(native.fx_dyn_open(path.ptr, &handle), handle, path);
    }

    /// Open the first of `paths` that opens. `LibraryNotFound` only when none
    /// of them does - which is how a platform with a versioned name, an
    /// unversioned symlink and a fallback is handled in one call.
    pub fn openAny(paths: []const [:0]const u8) OpenError!Library {
        if (backend == .none) return error.NotSupported;
        for (paths) |path| {
            return open(path) catch continue;
        }
        return error.LibraryNotFound;
    }

    /// Open a library that belongs to the operating system, by bare name, from
    /// the system's own directories and nowhere else - see the module comment.
    /// A name with a directory separator is `error.InvalidName` everywhere.
    ///
    /// The system keeps one module per process and counts references, so a
    /// second open is cheap and gives the same handle - and needs its `close`.
    pub fn openSystem(name: [:0]const u8) OpenError!Library {
        // The C core checks too; checked here as well because a `[:0]` slice
        // may hold a zero before its end, and the rule is about all of it.
        if (name.len == 0 or name.len > max_name_len) return error.InvalidName;
        for (name) |char| {
            if (char == '\\' or char == '/' or char == ':' or char == 0) return error.InvalidName;
        }
        if (backend == .none) return error.NotSupported;
        var handle: ?native.Handle = null;
        return opened(native.fx_dyn_open_system(name.ptr, &handle), handle, name);
    }

    /// Wrap a handle that came from somewhere else - a `LoadLibraryEx` with
    /// flags this module does not offer, or a module already in the process.
    ///
    /// `close` frees it either way, so only wrap a handle whose reference this
    /// `Library` is meant to own. A `GetModuleHandle` result is not one.
    pub fn fromHandle(handle: Handle, name: [:0]const u8) Library {
        return .{ .handle = handle, .name = name };
    }

    /// Drop this reference. Every entry point the library handed out dies with
    /// the last one, so nothing may be called afterwards.
    pub fn close(self: *Library) void {
        // Unreachable with no backend: there is no way to have opened one.
        native.fx_dyn_close(self.raw());
        self.* = undefined;
    }

    /// One exported symbol, untyped, or null if the library has not got it.
    /// This is the `get` that makes a `Library` a resolver.
    pub fn get(self: *const Library, name: [*:0]const u8) ?Proc {
        return native.fx_dyn_symbol(self.raw(), name);
    }

    /// One exported symbol as the type you say it is, or null.
    ///
    /// Nothing checks `T` against what the library exports, so a wrong
    /// signature here is a corrupt stack later and worth reading twice. By
    /// name, never by ordinal: ordinals move between releases.
    pub fn lookup(self: *const Library, comptime T: type, symbol: [:0]const u8) ?T {
        const found = self.get(symbol.ptr) orelse return null;
        return @ptrCast(found);
    }

    /// Resolve a whole table of entry points in one call. See `table`, which
    /// this hands straight to: the field names are the symbol names, and an
    /// optional field is one the library is allowed not to have.
    pub fn bind(self: *Library, comptime Table: type) table.Error!Table {
        return table.bind(Table, self);
    }

    /// The name of the first required entry of `Table` this library does not
    /// export, or null if it exports them all. For turning a `bind` failure
    /// into a message that says what is actually wrong with the machine.
    pub fn firstMissing(self: *Library, comptime Table: type) ?[:0]const u8 {
        return table.firstMissing(Table, self);
    }

    /// The first of `names` that opens and exports `entry` (null: the first
    /// that opens), and it stays open: the `Library` is the caller's, to hand
    /// to whatever uses it. A probe that closed what it found would leave the
    /// backend to load it a second time, and `opengl32.dll` alone is tens of
    /// milliseconds a load.
    ///
    /// A library without `entry` is closed again. `SymbolNotFound` when some
    /// opened and none of them had it; `LibraryNotFound` when none opened.
    pub fn probe(names: []const [:0]const u8, search: Search, entry: ?[:0]const u8) ProbeError!Library {
        if (backend == .none) return error.NotSupported;
        // Handed to the C core a chunk at a time, through a list of pointers
        // on the stack.
        const chunk = 32;
        var pointers: [chunk]?[*:0]const u8 = undefined;
        var opened_without = false;
        var start: usize = 0;
        while (start < names.len) : (start += chunk) {
            const part = names[start..@min(names.len, start + chunk)];
            for (part, 0..) |name, k| pointers[k] = name.ptr;
            var handle: ?native.Handle = null;
            var index: usize = 0;
            switch (native.fx_dyn_probe(&pointers, part.len, cSearch(search), if (entry) |e| e.ptr else null, &handle, &index)) {
                .ok => return opened(.ok, handle, part[index]),
                .symbol_not_found => opened_without = true,
                .not_supported => return error.NotSupported,
                else => {},
            }
        }
        return if (opened_without) error.SymbolNotFound else error.LibraryNotFound;
    }

    /// Is it installed, asked without loading it? See `Presence`, and
    /// `locate`.
    pub fn locate(name: [:0]const u8, search: Search) Presence {
        if (backend == .none) return .absent;
        return switch (native.fx_dyn_locate(name.ptr, cSearch(search))) {
            .present => .present,
            .unknown => .unknown,
            else => .absent,
        };
    }

    /// Is a library of this name loaded in this process right now? Takes no
    /// reference, so it is a statement about this moment and no more.
    pub fn isLoaded(name: [:0]const u8) bool {
        if (backend == .none) return false;
        return native.fx_dyn_is_loaded(name.ptr) != 0;
    }
};

/// The first of `names` that opens and exports `entry`, kept open and handed
/// over: see `Library.probe`. Searched as `open` searches.
pub fn probe(names: []const [:0]const u8, entry: ?[:0]const u8) ProbeError!Library {
    return Library.probe(names, .default, entry);
}

/// `probe` from the system's own directories, bare names only: as
/// `openSystem` searches.
pub fn probeSystem(names: []const [:0]const u8, entry: ?[:0]const u8) ProbeError!Library {
    return Library.probe(names, .system, entry);
}

/// Is a library installed, asked without loading it: already in the process,
/// or a file where the loader would look, searched as `open` searches. For a
/// launcher listing what this machine could run, where loading every
/// candidate would cost more than everything else it does.
///
/// Advisory: a file can be there and still fail to load, so a `.present`
/// answer is still followed by an open that is checked.
pub fn locate(name: [:0]const u8) Presence {
    return Library.locate(name, .default);
}

/// `locate` in the system's own directories, as `openSystem` searches. A name
/// `openSystem` would refuse is `.absent`.
pub fn locateSystem(name: [:0]const u8) Presence {
    return Library.locate(name, .system);
}

/// Is a library of this name loaded in this process right now? Takes no
/// reference. See `Library.isLoaded`.
pub fn isLoaded(name: [:0]const u8) bool {
    return Library.isLoaded(name);
}

/// A context's `getProcAddress` first, a library's exports second.
///
/// On Windows this is not an optimisation. `wglGetProcAddress` returns null
/// for everything that was in OpenGL 1.1 - `glClear`, `glViewport`,
/// `glDrawArrays`, the ones every frame calls - because those are exported
/// from `opengl32.dll` directly. Asking only the context leaves a table full
/// of holes in the oldest and most-used commands.
///
/// ```zig
/// var opengl32 = try Library.openSystem("opengl32.dll");
/// defer opengl32.close();
///
/// var chain: Chain = .{ .context = wglGetProcAddress, .library = &opengl32 };
/// try table.load(&api, &chain);
/// ```
///
/// Elsewhere the fallback is harmless: GLX and EGL answer for everything they
/// know, so the chain never reaches its second link. Both links are optional,
/// which is how a program says "just the library" or "just the context".
pub const Chain = struct {
    /// What the window system gave you: `wglGetProcAddress`,
    /// `glXGetProcAddressARB`, `eglGetProcAddress`.
    context: ?resolver.GetProcAddress = null,
    /// The library to fall back to, still open for as long as the chain is
    /// used.
    library: ?*Library = null,

    /// The same chain as the C core's `fx_dyn_resolver`, which is what a
    /// table is loaded through.
    pub fn cResolver(self: Chain) native.Resolver {
        return .{
            .get_proc_address = self.context,
            .library = if (self.library) |lib| lib.raw() else null,
        };
    }

    /// The `get` that makes this a resolver.
    pub fn get(self: Chain, name: [*:0]const u8) ?Proc {
        const chain = self.cResolver();
        return native.fx_dyn_resolve(&chain, name);
    }
};

// -------------------------------------------------------------------------
// Tests
//
// Against whatever library this platform is guaranteed to have already: on
// Windows `kernel32.dll`, which is in every process there has ever been. Where
// there is no such guarantee the test skips rather than failing, because a
// missing libc says nothing about the code under test.
// -------------------------------------------------------------------------

/// A library every process on this platform already has, and one symbol it
/// certainly exports.
const known = switch (builtin.target.os.tag) {
    .windows => .{ .name = "kernel32.dll", .symbol = "GetTickCount64" },
    .macos, .ios, .tvos, .watchos, .visionos => .{ .name = "libSystem.B.dylib", .symbol = "getpid" },
    else => .{ .name = "libc.so.6", .symbol = "getpid" },
};

fn openKnown() !Library {
    if (backend == .none) return error.SkipZigTest;
    return Library.openSystem(known.name) catch error.SkipZigTest;
}

test "opening a system library and calling something out of it" {
    var lib = try openKnown();
    defer lib.close();

    const call = lib.lookup(*const fn () callconv(resolver.system) u64, known.symbol).?;
    try testing.expect(call() != 0);
}

test "a symbol that is not there is null, not a crash" {
    var lib = try openKnown();
    defer lib.close();

    try testing.expect(lib.get("fluxion_dyn_no_such_export") == null);
    try testing.expectEqual(
        @as(?*const fn () callconv(resolver.system) u64, null),
        lib.lookup(*const fn () callconv(resolver.system) u64, "fluxion_dyn_no_such_export"),
    );
}

test "a library that is not there" {
    if (backend == .none) return error.SkipZigTest;

    // Not an assertion about this machine: no platform loads a library under
    // this name, whatever happens to be installed on it.
    try testing.expectError(
        error.LibraryNotFound,
        Library.open("fluxion-dyn-no-such-library-0000"),
    );
    try testing.expectError(error.LibraryNotFound, Library.openAny(&.{
        "fluxion-dyn-no-such-library-0000.so",
        "fluxion-dyn-no-such-library-0000.dll",
    }));
}

test "openSystem refuses anything that is not a bare name" {
    // Each of these would either bypass the system-only search or be taken
    // literally, and quietly loading the wrong file is the failure worth
    // preventing.
    try testing.expectError(error.InvalidName, Library.openSystem("C:\\Windows\\System32\\kernel32.dll"));
    try testing.expectError(error.InvalidName, Library.openSystem("..\\kernel32.dll"));
    try testing.expectError(error.InvalidName, Library.openSystem("/usr/lib/libc.so.6"));
    try testing.expectError(error.InvalidName, Library.openSystem("sub/libc.so.6"));
    try testing.expectError(error.InvalidName, Library.openSystem(""));
    try testing.expectError(error.InvalidName, Library.openSystem(&@as([max_name_len + 1:0]u8, @splat('x'))));
}

test "a path too long to convert is refused rather than truncated" {
    // Windows is the only platform that converts the path at all, and the one
    // place a fixed buffer could be overrun.
    if (backend != .windows) return error.SkipZigTest;

    // The buffer holds the path and a terminator, so the longest that fits is
    // one shorter than the buffer - and one past that is refused.
    try testing.expectError(error.NameTooLong, Library.open(&@as([max_path_len:0]u8, @splat('x'))));
    try testing.expectError(error.LibraryNotFound, Library.open(&@as([max_path_len - 1:0]u8, @splat('x'))));
}

test "the module is shared and counted" {
    // Two opens of one library are one module: the operating system keeps a
    // table per process and hands back the same handle with the count raised.
    // Which is why each open needs its own close, and why closing one of them
    // leaves the other perfectly usable.
    if (backend != .windows) return error.SkipZigTest;

    var first = try openKnown();
    defer first.close();

    var second = try openKnown();
    try testing.expectEqual(first.handle, second.handle);
    second.close();

    try testing.expect(first.get(known.symbol) != null);
}

test "a library is a resolver, and a chain puts one behind another" {
    const Context = struct {
        fn get(name: [*:0]const u8) callconv(resolver.system) ?Proc {
            if (std.mem.eql(u8, std.mem.span(name), "only_from_the_context")) {
                return @ptrCast(&stub);
            }
            return null;
        }
        fn stub() callconv(.c) void {}
    };

    // With neither link there is nothing to ask, and that is not a crash.
    const empty: Chain = .{};
    try testing.expect(empty.get("anything") == null);

    const context_only: Chain = .{ .context = Context.get };
    try testing.expect(context_only.get("only_from_the_context") != null);
    try testing.expect(context_only.get(known.symbol) == null);

    var lib = try openKnown();
    defer lib.close();

    // And with a library behind it, the symbol the context has not got is
    // found anyway - which is the whole point on Windows.
    const chain: Chain = .{ .context = Context.get, .library = &lib };
    try testing.expect(chain.get("only_from_the_context") != null);
    try testing.expect(chain.get(known.symbol) != null);
    try testing.expect(chain.get("fluxion_dyn_no_such_export") == null);
}

test "the C core was built for the same backend" {
    const expected: native.Backend = switch (backend) {
        .windows => .windows,
        .posix => .posix,
        .none => .none,
    };
    try testing.expectEqual(expected, native.fx_dyn_platform_backend());
    try testing.expectEqual(native.abi_version, native.fx_dyn_abi_version());
}

test "a probe hands over what it found, open" {
    if (backend == .none) return error.SkipZigTest;

    var lib = try probeSystem(&.{ "fluxion-dyn-no-such-library-0000.dll", known.name }, known.symbol);
    defer lib.close();
    try testing.expectEqualStrings(known.name, lib.name);
    try testing.expect(lib.get(known.symbol) != null);

    // Opened, but without the entry point, is a different answer from none
    // opening at all.
    try testing.expectError(error.SymbolNotFound, probeSystem(&.{known.name}, "fluxion_dyn_no_such_export"));
    try testing.expectError(error.LibraryNotFound, probe(&.{"fluxion-dyn-no-such-library-0000"}, null));
    try testing.expectError(error.LibraryNotFound, probe(&.{}, null));

    // More names than the C core is handed at once.
    var many: [70][:0]const u8 = @splat("fluxion-dyn-no-such-library-0000");
    many[69] = known.name;
    var last = try Library.probe(&many, .system, null);
    last.close();
}

test "a probe loads once: what it hands over is what stays loaded" {
    // A library nothing in the test has loaded, that every Windows with
    // Direct3D has: after the probe it is in the process, held by the
    // `Library` it handed over, and gone again when that is closed.
    if (backend != .windows) return error.SkipZigTest;
    if (isLoaded("d3d11.dll")) return error.SkipZigTest;

    var d3d11 = probeSystem(&.{"d3d11.dll"}, "D3D11CreateDevice") catch return error.SkipZigTest;
    try testing.expect(isLoaded("d3d11.dll"));
    d3d11.close();
    try testing.expect(!isLoaded("d3d11.dll"));
}

test "locating a library does not load it" {
    if (backend == .none) return error.SkipZigTest;

    try testing.expectEqual(Presence.present, locateSystem(known.name));
    try testing.expectEqual(Presence.present, locate(known.name));
    try testing.expect(locate("fluxion-dyn-no-such-library-0000.so") != .present);
    try testing.expect(locateSystem("fluxion-dyn-no-such-library-0000.dll") != .present);
    // A name openSystem would refuse is not there to find.
    try testing.expectEqual(Presence.absent, locateSystem("../" ++ known.name));
    try testing.expect(!isLoaded("fluxion-dyn-no-such-library-0000"));

    if (backend == .windows and !isLoaded("d3d11.dll")) {
        try testing.expectEqual(Presence.present, locateSystem("d3d11.dll"));
        try testing.expect(!isLoaded("d3d11.dll"));
    }
}

test "a library from fromHandle is the same library" {
    if (backend == .none) return error.SkipZigTest;
    var lib = try openKnown();
    var again = Library.fromHandle(lib.handle, lib.name);
    try testing.expect(again.get(known.symbol) != null);
    lib.close();
}
