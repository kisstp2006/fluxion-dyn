// SPDX-License-Identifier: CC0-1.0

//! The library on a platform with no run-time loading - wasm32, where every
//! open is `NotSupported` and tables still load from resolvers that are not
//! libraries. Built and linked by `zig build test`, never run: what is checked
//! is that it builds, with the C core in it.

const dyn = @import("fluxion_dyn");

comptime {
    if (dyn.backend != .none) @compileError("wasm32-freestanding has no loader");
}

const Table = struct {
    present: *const fn () callconv(.c) u32,
    absent: ?*const fn () callconv(.c) u32 = null,
};

fn answer() callconv(.c) u32 {
    return 42;
}

fn getProcAddress(name: [*:0]const u8) callconv(dyn.system) ?dyn.Proc {
    if (name[0] == 'p') return @ptrCast(&answer);
    return null;
}

export fn fluxion_dyn_wasm_check() u32 {
    var result: u32 = 0;
    if (dyn.openSystem("anything")) |_| result += 1 else |err| result += @as(u32, @intFromBool(err == error.NotSupported)) * 2;
    if (dyn.open("anything")) |_| result += 1 else |err| result += @as(u32, @intFromBool(err == error.NotSupported)) * 4;
    if (dyn.probe(&.{"anything"}, "entry")) |_| result += 1 else |err| result += @as(u32, @intFromBool(err == error.NotSupported)) * 8;
    result += @as(u32, @intFromBool(dyn.locate("anything") == .absent)) * 16;
    const table = dyn.bind(Table, getProcAddress) catch return 0;
    return result + table.present();
}
