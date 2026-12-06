// SPDX-License-Identifier: CC0-1.0

//! The C core's API, as `include/fluxion_dyn.h` declares it. `library`,
//! `resolver` and `table` are the Zig API over it.

const resolver = @import("resolver.zig");

const Proc = resolver.Proc;

pub const Status = enum(c_int) {
    ok = 0,
    library_not_found = 1,
    invalid_name = 2,
    name_too_long = 3,
    not_supported = 4,
    symbol_not_found = 5,
    invalid_argument = 6,
    _,
};

pub const Backend = enum(c_int) { windows = 0, posix = 1, none = 2, _ };
pub const Search = enum(c_int) { default = 0, system = 1 };
pub const Presence = enum(c_int) { absent = 0, present = 1, unknown = 2, _ };

pub const abi_version: u32 = 1;
pub const max_name_len = 128;
pub const max_path_len = 1024;
pub const max_symbol_len = 256;
pub const none: usize = @as(usize, 0) -% 1;

pub const Handle = *anyopaque;

pub const ResolveFn = *const fn (context: ?*anyopaque, name: [*:0]const u8) callconv(.c) ?Proc;

pub const Resolver = extern struct {
    resolve: ?ResolveFn = null,
    context: ?*anyopaque = null,
    get_proc_address: ?resolver.GetProcAddress = null,
    library: ?Handle = null,
};

pub const Entry = extern struct {
    names: [*]const [*:0]const u8,
    name_count: u32,
    optional: u32,
};

pub const Report = extern struct {
    requested: usize = 0,
    loaded: usize = 0,
    absent: usize = 0,
    missing: usize = 0,
    first_missing: usize = none,
};

pub extern fn fx_dyn_abi_version() u32;
pub extern fn fx_dyn_platform_backend() Backend;
pub extern fn fx_dyn_status_name(status: Status) [*:0]const u8;

pub extern fn fx_dyn_open(path: [*:0]const u8, out: *?Handle) Status;
pub extern fn fx_dyn_open_system(name: [*:0]const u8, out: *?Handle) Status;
pub extern fn fx_dyn_open_any(paths: ?[*]const ?[*:0]const u8, count: usize, search: Search, out: *?Handle, index: ?*usize) Status;
pub extern fn fx_dyn_probe(names: ?[*]const ?[*:0]const u8, count: usize, search: Search, entry: ?[*:0]const u8, out: *?Handle, index: ?*usize) Status;
pub extern fn fx_dyn_locate(name: [*:0]const u8, search: Search) Presence;
pub extern fn fx_dyn_is_loaded(name: [*:0]const u8) c_int;
pub extern fn fx_dyn_close(library: ?Handle) void;
pub extern fn fx_dyn_symbol(library: ?Handle, name: [*:0]const u8) ?Proc;

pub extern fn fx_dyn_resolve(resolver: *const Resolver, name: [*:0]const u8) ?Proc;
pub extern fn fx_dyn_load(resolver: *const Resolver, entries: [*]const Entry, count: usize, table: [*]?Proc, report: ?*Report) Status;
pub extern fn fx_dyn_first_missing(resolver: *const Resolver, entries: [*]const Entry, count: usize) usize;
