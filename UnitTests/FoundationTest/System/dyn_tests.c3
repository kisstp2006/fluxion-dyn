// SPDX-License-Identifier: CC0-1.0

// The C3 module against the C core: `zig build test-c3`, or
//   c3c compile-test Code/Foundation/System/C3/fluxion_dyn.c3 \n//     UnitTests/FoundationTest/System/dyn_tests.c3 -L zig-out/lib -l fluxion_dyn
module fluxion::foundation::dyn::tests;

import fluxion::foundation::dyn;

const ZString KNOWN @feat(WIN32) = "kernel32.dll";
const ZString KNOWN @feat(DARWIN) = "libSystem.B.dylib";
const ZString KNOWN @feat(!WIN32 & !DARWIN) = "libc.so.6";
const ZString KNOWN_SYMBOL @feat(WIN32) = "GetTickCount64";
const ZString KNOWN_SYMBOL @feat(!WIN32) = "getpid";

alias TicksFn = fn ulong();
alias PidFn = fn CInt();

const ZString NOWHERE = "fluxion-dyn-no-such-library-0000";

fn void stub() {}

fn dyn::Proc fake_resolve(void* context, ZString name)
{
	int* calls = (int*)context;
	(*calls)++;
	String s = name.str_view();
	if (s == "glClear" || s == "glBindVertexArrayOES" || s == "vkThing2KHR") return &stub;
	return null;
}

// The tests: everything below is one, and nothing above is.
module fluxion::foundation::dyn::tests @test;

import fluxion::foundation::dyn;

fn void abi_and_backend()
{
	assert(dyn::fx_dyn_abi_version() == dyn::ABI_VERSION);
	$if env::WIN32:
	assert(dyn::backend() == dyn::Backend.WINDOWS);
	$else
	assert(dyn::backend() == dyn::Backend.POSIX);
	$endif
	assert(dyn::fx_dyn_status_name(dyn::Status.LIBRARY_NOT_FOUND).str_view() == "library not found");
}

fn void open_and_call()
{
	Library lib = dyn::open_system(KNOWN)!!;
	defer lib.close();
	assert(lib.name.str_view() == KNOWN.str_view());
	dyn::Proc symbol = lib.symbol(KNOWN_SYMBOL);
	assert(symbol != null);
	assert(lib.symbol("fluxion_dyn_no_such_export") == null);
	$if env::WIN32:
	assert(((TicksFn)symbol)() > 0);
	$else
	assert(((PidFn)symbol)() > 0);
	$endif
}

fn void what_is_refused()
{
	assert(@catch(dyn::open(NOWHERE)) == dyn::LIBRARY_NOT_FOUND);
	assert(@catch(dyn::open_system("../libc.so.6")) == dyn::INVALID_NAME);
	assert(@catch(dyn::open_system("")) == dyn::INVALID_NAME);
	ZString[] none = { "fluxion-dyn-no-such-library-0000.so", "fluxion-dyn-no-such-library-0000.dll" };
	assert(@catch(dyn::open_any(none)) == dyn::LIBRARY_NOT_FOUND);
}

fn void probe_hands_over()
{
	ZString[] names = { NOWHERE, KNOWN };
	Library lib = dyn::probe(names, KNOWN_SYMBOL, dyn::Search.SYSTEM)!!;
	assert(lib.name.str_view() == KNOWN.str_view());
	assert(lib.symbol(KNOWN_SYMBOL) != null);
	lib.close();

	ZString[] only = { KNOWN };
	assert(@catch(dyn::probe(only, "fluxion_dyn_no_such_export", dyn::Search.SYSTEM)) == dyn::SYMBOL_NOT_FOUND);
	ZString[] nowhere = { NOWHERE };
	assert(@catch(dyn::probe(nowhere)) == dyn::LIBRARY_NOT_FOUND);

	Library first = dyn::open_any(names)!!;
	assert(first.name.str_view() == KNOWN.str_view());
	first.close();
}

fn void locate_without_loading()
{
	assert(dyn::locate(KNOWN, dyn::Search.SYSTEM) == dyn::Presence.PRESENT);
	assert(dyn::locate("fluxion-dyn-no-such-library-0000.dll") != dyn::Presence.PRESENT);
	assert(dyn::locate("../libc.so.6", dyn::Search.SYSTEM) == dyn::Presence.ABSENT);
	assert(dyn::is_loaded(KNOWN));
	assert(!dyn::is_loaded(NOWHERE));
	$if env::WIN32:
	if (!dyn::is_loaded("d3d11.dll"))
	{
		assert(dyn::locate("d3d11.dll", dyn::Search.SYSTEM) == dyn::Presence.PRESENT);
		assert(!dyn::is_loaded("d3d11.dll"));
	}
	$endif
}

fn void names()
{
	char[64] buffer;
	Naming gl = { .prefix = "gl" };
	assert(dyn::symbol_name(&buffer, "clear", &gl) == "glClear");
	assert(dyn::symbol_name(&buffer, "bindVertexArray", &gl, "OES") == "glBindVertexArrayOES");
	assert(dyn::symbol_name(&buffer, "D3D12CreateDevice") == "D3D12CreateDevice");
	Naming never = { .prefix = "gl", .capitalize = dyn::Capitalize.NEVER };
	assert(dyn::symbol_name(&buffer, "clear", &never) == "glclear");
}

fn void tables()
{
	int calls;
	Resolver resolver = { .resolve = &fake_resolve, .context = &calls };
	ZString[] suffixes = { "OES" };
	Naming gl = { .prefix = "gl", .suffixes = suffixes.ptr, .suffix_count = suffixes.len };
	ZString[] thing_aliases = { "vkThing2KHR" };
	Field[] fields = {
		{ .name = "clear" },
		{ .name = "bindVertexArray", .optional = 1 },
		{ .name = "thing2", .aliases = thing_aliases.ptr, .alias_count = thing_aliases.len },
		{ .name = "absent", .optional = 1 },
		{ .name = "missing" },
	};
	dyn::Proc[5] table;
	table[4] = &stub;
	Report report = resolver.load_fields(fields, &table, &gl)!!;
	assert(report.requested == 5 && report.loaded == 3 && report.absent == 1 && report.missing == 1);
	assert(report.first_missing == 4);
	assert(table[0] == &stub && table[1] == &stub && table[2] == &stub && table[3] == null);
	assert(table[4] == &stub); // a required miss is left as it was
	// clear 1; bindVertexArray 2; thing2 2 (derived, alias); absent 2; missing 2
	assert(calls == 9);
	assert(resolver.first_missing(fields, &gl) == 4);
	assert(resolver.first_missing(fields[:3], &gl) == dyn::NONE);
}

fn void a_table_from_a_library()
{
	Library lib = dyn::open_system(KNOWN)!!;
	defer lib.close();
	Resolver resolver = lib.resolver();
	Field[] fields = { { .name = KNOWN_SYMBOL }, { .name = "ThisWasNeverAnExport", .optional = 1 } };
	dyn::Proc[2] table;
	Report report = resolver.load_fields(fields, &table)!!;
	assert(report.loaded == 1 && report.absent == 1 && report.missing == 0 && report.first_missing == dyn::NONE);
	assert(table[0] == lib.symbol(KNOWN_SYMBOL) && table[1] == null);
	assert(resolver.get(KNOWN_SYMBOL) != null);

	// The raw C API, with names already spelled.
	ZString[] names = { "fxNotThere", KNOWN_SYMBOL };
	Entry[] entries = { { names.ptr, 2, 0 } };
	dyn::Proc[1] raw;
	assert(dyn::fx_dyn_load(&resolver, entries.ptr, 1, &raw, null) == dyn::Status.OK);
	assert(raw[0] == table[0]);
}
