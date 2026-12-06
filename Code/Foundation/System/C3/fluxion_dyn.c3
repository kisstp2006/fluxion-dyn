// SPDX-License-Identifier: CC0-1.0

<*
 Fluxion Dyn for C3: shared libraries found at run time, and their entry
 points turned into tables of function pointers. A thin module over the C
 core (../fluxion_dyn.h), linked as `fluxion_dyn` (shared) or
 `fluxion_dyn_static`.

 ```c3
 import fluxion::foundation::dyn;

 Library? vulkan = dyn::open_system("vulkan-1.dll");
 if (catch vulkan) return; // not installed: an answer, not a crash
 defer vulkan.close();
 dyn::Proc entry = vulkan.symbol("vkGetInstanceProcAddr");
 ```

 The raw C API is here too, under the same names as in C (`fx_dyn_open`,
 `fx_dyn_load_fields`, ...), for code that shares handles and resolvers with
 C or with the Zig and C# bindings.
*>
module fluxion::foundation::dyn;

// --- The C ABI -------------------------------------------------------------

const uint ABI_VERSION = 1;
const usz MAX_NAME_LEN = 128;
const usz MAX_PATH_LEN = 1024;
const usz MAX_SYMBOL_LEN = 256;
const usz NONE = usz::max;

<* What a call into the C core said. The numbers are the C ABI's. *>
constset Status : inline CInt
{
	OK = 0,
	LIBRARY_NOT_FOUND = 1,
	INVALID_NAME = 2,
	NAME_TOO_LONG = 3,
	NOT_SUPPORTED = 4,
	SYMBOL_NOT_FOUND = 5,
	INVALID_ARGUMENT = 6,
}

<* How this build of the C core opens libraries. *>
constset Backend : inline CInt
{
	WINDOWS = 0,
	POSIX = 1,
	NO_LOADER = 2,
}

<* Where a library is looked for: as `open` searches, or as `open_system`. *>
constset Search : inline CInt
{
	DEFAULT = 0,
	SYSTEM = 1,
}

<* What `locate` could tell without loading anything. PRESENT is not a promise that it opens. *>
constset Presence : inline CInt
{
	ABSENT = 0,
	PRESENT = 1,
	UNKNOWN = 2,
}

<* Whether a field name's first letter is raised: AUTO when there is a prefix. *>
constset Capitalize : inline CInt
{
	AUTO = 0,
	ALWAYS = 1,
	NEVER = 2,
}

<* An open library: an HMODULE, or what dlopen returned. *>
alias Handle = void*;

<* A function pointer of unknown signature: cast it to the real one. *>
alias Proc = fn void();

<* wglGetProcAddress, eglGetProcAddress: the platform's convention, stdcall on 32-bit Windows. *>
alias GetProcAddressFn @feat(WIN32) = fn Proc(ZString name) @callconv("stdcall");
alias GetProcAddressFn @feat(!WIN32) = fn Proc(ZString name);

<* Anything else that answers a name, with somewhere to keep its state. *>
alias ResolveFn = fn Proc(void* context, ZString name);

<* Each link that is set is asked in order: resolve, get_proc_address, library. *>
struct Resolver
{
	ResolveFn resolve;
	void* context;
	GetProcAddressFn get_proc_address;
	Handle library;
}

<* One entry, its names already spelled; the first is the one it is known by. *>
struct Entry
{
	ZString* names;
	uint name_count;
	uint optional;
}

<* One entry by field name: the derived name, then aliases, then suffixes. *>
struct Field
{
	ZString name;
	ZString* aliases;
	usz alias_count;
	uint optional;
	uint reserved;
}

<* How field names become symbol names. *>
struct Naming
{
	ZString prefix;
	ZString* suffixes;
	usz suffix_count;
	Capitalize capitalize;
	uint reserved;
}

<* What a load found; every entry is attempted. *>
struct Report
{
	usz requested;
	usz loaded;
	usz absent;
	usz missing;
	usz first_missing;
}

extern fn uint fx_dyn_abi_version();
extern fn Backend fx_dyn_platform_backend();
extern fn ZString fx_dyn_status_name(Status status);
extern fn Status fx_dyn_open(ZString path, Handle* out);
extern fn Status fx_dyn_open_system(ZString name, Handle* out);
extern fn Status fx_dyn_open_any(ZString* paths, usz count, Search search, Handle* out, usz* index);
extern fn Status fx_dyn_probe(ZString* names, usz count, Search search, ZString entry, Handle* out, usz* index);
extern fn Presence fx_dyn_locate(ZString name, Search search);
extern fn CInt fx_dyn_is_loaded(ZString name);
extern fn void fx_dyn_close(Handle library);
extern fn Proc fx_dyn_symbol(Handle library, ZString name);
extern fn Proc fx_dyn_resolve(Resolver* resolver, ZString name);
extern fn Status fx_dyn_load(Resolver* resolver, Entry* entries, usz count, Proc* table, Report* report);
extern fn usz fx_dyn_first_missing(Resolver* resolver, Entry* entries, usz count);
extern fn usz fx_dyn_symbol_name(ZString field, Naming* naming, ZString suffix, char* out, usz capacity);
extern fn Status fx_dyn_load_fields(Resolver* resolver, Field* fields, usz count, Naming* naming, Proc* table, Report* report);
extern fn usz fx_dyn_first_missing_field(Resolver* resolver, Field* fields, usz count, Naming* naming);

// --- The C3 API ------------------------------------------------------------

excuse LIBRARY_NOT_FOUND, INVALID_NAME, NAME_TOO_LONG, NOT_SUPPORTED, SYMBOL_NOT_FOUND, INVALID_ARGUMENT;

<* The fault for a status that is not OK. *>
fn fault status_fault(Status status)
{
	switch (status)
	{
		case Status.LIBRARY_NOT_FOUND: return LIBRARY_NOT_FOUND;
		case Status.INVALID_NAME: return INVALID_NAME;
		case Status.NAME_TOO_LONG: return NAME_TOO_LONG;
		case Status.NOT_SUPPORTED: return NOT_SUPPORTED;
		case Status.SYMBOL_NOT_FOUND: return SYMBOL_NOT_FOUND;
		default: return INVALID_ARGUMENT;
	}
}

<* An open library, and the one reference to it this value owns. *>
struct Library
{
	Handle handle;
	<* The name it opened under; kept, not copied. *>
	ZString name;
}

fn Backend backend() => fx_dyn_platform_backend();

<* One library by name or path, searched however this platform searches. *>
fn Library? open(ZString path)
{
	Handle handle;
	Status status = fx_dyn_open(path, &handle);
	if (status != Status.OK) return status_fault(status)~;
	return { handle, path };
}

<* A library of the operating system's, by bare name, from its own directories only. *>
fn Library? open_system(ZString name)
{
	Handle handle;
	Status status = fx_dyn_open_system(name, &handle);
	if (status != Status.OK) return status_fault(status)~;
	return { handle, name };
}

<* The first of `paths` that opens. *>
fn Library? open_any(ZString[] paths, Search search = Search.DEFAULT)
{
	Handle handle;
	usz index;
	Status status = fx_dyn_open_any(paths.ptr, paths.len, search, &handle, &index);
	if (status != Status.OK) return status_fault(status)~;
	return { handle, paths[index] };
}

<*
 The first of `names` that opens and exports `entry` (null: the first that
 opens), handed over open, so whatever uses it does not load it again.
 SYMBOL_NOT_FOUND when some opened and none had it.
*>
fn Library? probe(ZString[] names, ZString entry = null, Search search = Search.DEFAULT)
{
	Handle handle;
	usz index;
	Status status = fx_dyn_probe(names.ptr, names.len, search, entry, &handle, &index);
	if (status != Status.OK) return status_fault(status)~;
	return { handle, names[index] };
}

<* Is it installed, asked without loading it? Advisory. *>
fn Presence locate(ZString name, Search search = Search.DEFAULT) => fx_dyn_locate(name, search);

<* Is a library of this name loaded in this process right now? *>
fn bool is_loaded(ZString name) => fx_dyn_is_loaded(name) != 0;

<* Drop this reference; every entry point it handed out dies with the last one. *>
fn void Library.close(&self)
{
	fx_dyn_close(self.handle);
	self.handle = null;
}

<* One exported symbol by name, or null. *>
fn Proc Library.symbol(&self, ZString name) => fx_dyn_symbol(self.handle, name);

<* A resolver over this library alone. *>
fn Resolver Library.resolver(&self) => { .library = self.handle };

<* Ask a resolver for one name. *>
fn Proc Resolver.get(&self, ZString name) => fx_dyn_resolve(self, name);

<*
 Fill `table` (one slot a field) from the resolver. A found entry is set, an
 optional one not found is null, a required one not found is left as it was.
 The report says what happened; SYMBOL_NOT_FOUND when something required is
 missing - `report.first_missing` says which.
*>
fn Report? Resolver.load_fields(&self, Field[] fields, Proc[] table, Naming* naming = null)
{
	if (table.len < fields.len) return INVALID_ARGUMENT~;
	Report report;
	Status status = fx_dyn_load_fields(self, fields.ptr, fields.len, naming, table.ptr, &report);
	if (status != Status.OK && status != Status.SYMBOL_NOT_FOUND) return status_fault(status)~;
	return report;
}

<* The index of the first required field the resolver has not got, or NONE. *>
fn usz Resolver.first_missing(&self, Field[] fields, Naming* naming = null)
{
	return fx_dyn_first_missing_field(self, fields.ptr, fields.len, naming);
}

<* The name a field resolves to, written into `buffer`; the part that fits. *>
fn String symbol_name(char[] buffer, ZString field, Naming* naming = null, ZString suffix = null)
{
	usz len = fx_dyn_symbol_name(field, naming, suffix, buffer.ptr, buffer.len);
	if (len + 1 > buffer.len) return "";
	return (String)buffer[:len];
}
