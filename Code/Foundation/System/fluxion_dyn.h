/* SPDX-License-Identifier: CC0-1.0 */
#ifndef FLUXION_DYN_H
#define FLUXION_DYN_H

/* Fluxion Dyn - shared libraries found at run time, and their entry points
 * turned into tables of function pointers.
 *
 * C11, one translation unit (Implementation/fluxion_dyn.c). Nothing here allocates.
 *
 *     fx_dyn_handle lib;
 *     if (fx_dyn_open_system("vulkan-1.dll", &lib) != FX_DYN_OK) return;  // not installed
 *     fx_dyn_proc entry = fx_dyn_symbol(lib, "vkGetInstanceProcAddr");
 *     ...
 *     fx_dyn_close(lib);
 *
 * Four ways in, and the choice is about where the file may come from:
 *
 *   fx_dyn_open_system  a bare name, from the system's own directories and
 *                       nowhere else (LOAD_LIBRARY_SEARCH_SYSTEM32 on Windows;
 *                       dlopen of a bare name elsewhere). A name with a path
 *                       in it is FX_DYN_INVALID_NAME on every platform.
 *   fx_dyn_open         one name or path, searched however this platform
 *                       searches. UTF-8, converted to UTF-16 on Windows.
 *   fx_dyn_open_any     the first of a list that opens.
 *   fx_dyn_probe        the first of a list that opens and exports an entry
 *                       point, handed over open - a probe that keeps what it
 *                       found instead of closing it for a backend to open
 *                       again.
 *
 * And one way to ask without loading anything: fx_dyn_locate.
 *
 * A table of entry points is filled by fx_dyn_load (names already spelled)
 * or fx_dyn_load_fields (names derived from field names under a naming rule),
 * from a resolver: a callback with a context, a context's getProcAddress, a
 * library, or any of those in that order.
 *
 * Every function may be called from any thread; the platform loader does its
 * own locking, and nothing here keeps state between calls. */

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32) && defined(FX_DYN_SHARED)
# if defined(FX_DYN_BUILD)
#  define FX_DYN_API __declspec(dllexport)
# else
#  define FX_DYN_API __declspec(dllimport)
# endif
#elif defined(__GNUC__)
# define FX_DYN_API __attribute__((visibility("default")))
#else
# define FX_DYN_API
#endif

/* The convention the platform's own entry points use: stdcall on 32-bit
 * Windows, the C one everywhere else (and on 64-bit Windows, where the two
 * are the same). wglGetProcAddress is one of those. */
#if defined(_WIN32) && (defined(__i386__) || defined(_M_IX86))
# define FX_DYN_SYSTEM __stdcall
#else
# define FX_DYN_SYSTEM
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define FX_DYN_ABI_VERSION 1

/* The longest name fx_dyn_open_system takes, in bytes. */
#define FX_DYN_MAX_NAME_LEN 128
/* The longest path fx_dyn_open takes on Windows, in bytes, where it is
 * converted to UTF-16 on the stack. Said rather than truncated. */
#define FX_DYN_MAX_PATH_LEN 1024
/* The longest symbol name fx_dyn_symbol_name and fx_dyn_load_fields derive,
 * terminator included. */
#define FX_DYN_MAX_SYMBOL_LEN 256
/* "No index": what fx_dyn_first_missing returns when nothing is missing. */
#define FX_DYN_NONE ((size_t)-1)

/* The numbers are part of the ABI: new ones are added at the end. */
typedef enum fx_dyn_status {
    FX_DYN_OK = 0,
    /* Nothing opened under that name: not installed, or it failed its own
     * initialisation - the platform does not say which. */
    FX_DYN_LIBRARY_NOT_FOUND = 1,
    /* fx_dyn_open_system: empty, longer than FX_DYN_MAX_NAME_LEN, or with
     * '\\', '/' or ':' in it. */
    FX_DYN_INVALID_NAME = 2,
    /* Windows: a path of FX_DYN_MAX_PATH_LEN bytes or more. A derived symbol
     * name longer than FX_DYN_MAX_SYMBOL_LEN. */
    FX_DYN_NAME_TOO_LONG = 3,
    /* This platform has no run-time library loading (wasm32, freestanding). */
    FX_DYN_NOT_SUPPORTED = 4,
    /* A required entry point was not there; fx_dyn_probe: libraries opened,
     * and none of them had the entry point. */
    FX_DYN_SYMBOL_NOT_FOUND = 5,
    /* A NULL where there may not be one. */
    FX_DYN_INVALID_ARGUMENT = 6
} fx_dyn_status;

/* How this build opens libraries. */
typedef enum fx_dyn_backend {
    FX_DYN_BACKEND_WINDOWS = 0, /* LoadLibraryExW, GetProcAddress, FreeLibrary */
    FX_DYN_BACKEND_POSIX = 1,   /* dlopen, dlsym, dlclose */
    FX_DYN_BACKEND_NONE = 2     /* nothing: every open is FX_DYN_NOT_SUPPORTED */
} fx_dyn_backend;

/* Where fx_dyn_open_any, fx_dyn_probe and fx_dyn_locate look. */
typedef enum fx_dyn_search {
    FX_DYN_SEARCH_DEFAULT = 0, /* as fx_dyn_open */
    FX_DYN_SEARCH_SYSTEM = 1   /* as fx_dyn_open_system: bare names only */
} fx_dyn_search;

/* What fx_dyn_locate could tell without loading anything. */
typedef enum fx_dyn_presence {
    FX_DYN_ABSENT = 0,
    /* Already loaded in this process, or a file is where the loader would
     * look. Not a promise that it opens: a file can be there and still fail
     * to load, so the open has to be checked anyway. */
    FX_DYN_PRESENT = 1,
    /* This platform cannot say without loading: a system library on Apple
     * platforms lives in the dyld shared cache rather than on disk, and an
     * Android app's own libraries in its linker namespace. */
    FX_DYN_UNKNOWN = 2
} fx_dyn_presence;

/* Whether the first letter of a field name is raised on the way to a symbol
 * name: auto raises it when there is a prefix ("gl" + "clear" is glClear) and
 * leaves it when there is not. */
typedef enum fx_dyn_capitalize {
    FX_DYN_CAPITALIZE_AUTO = 0,
    FX_DYN_CAPITALIZE_ALWAYS = 1,
    FX_DYN_CAPITALIZE_NEVER = 2
} fx_dyn_capitalize;

/* An open library: the platform's own handle (HMODULE, or what dlopen
 * returned), owning one reference. NULL is no library. */
typedef void *fx_dyn_handle;

/* A function pointer of unknown signature: cast it to the real one. */
typedef void (*fx_dyn_proc)(void);

/* wglGetProcAddress, eglGetProcAddress, glXGetProcAddressARB,
 * SDL_GL_GetProcAddress, glfwGetProcAddress. */
typedef fx_dyn_proc (FX_DYN_SYSTEM *fx_dyn_get_proc_address)(const char *name);

/* Anything else that answers a name, with somewhere to keep its state: a
 * vkGetInstanceProcAddr and its instance. */
typedef fx_dyn_proc (*fx_dyn_resolve_fn)(void *context, const char *name);

/* Where a name becomes a pointer. Each link that is set is asked in order,
 * and the first answer wins; a resolver with none set answers nothing.
 *
 * get_proc_address then library is the chain OpenGL on Windows needs:
 * wglGetProcAddress answers only for what is newer than OpenGL 1.1, and
 * opengl32.dll exports the rest. Zero-initialise and set what you have. */
typedef struct fx_dyn_resolver {
    fx_dyn_resolve_fn resolve;               /* asked first, with context */
    void *context;
    fx_dyn_get_proc_address get_proc_address; /* asked second */
    fx_dyn_handle library;                    /* asked last */
} fx_dyn_resolver;

/* One table entry, its names already spelled: the first is the one it is
 * known by, the rest are tried in order after it. */
typedef struct fx_dyn_entry {
    const char *const *names;
    uint32_t name_count; /* at least 1 */
    uint32_t optional;   /* nonzero: may be absent, and is then NULL */
} fx_dyn_entry;

/* One table entry by field name, for fx_dyn_load_fields: tried as the derived
 * name, then each alias as written, then the derived name with each of the
 * naming's suffixes. Specific before blanket. */
typedef struct fx_dyn_field {
    const char *name;
    const char *const *aliases;
    size_t alias_count;
    uint32_t optional;
    uint32_t reserved; /* zero */
} fx_dyn_field;

/* How field names become symbol names. A NULL naming is no prefix, auto
 * capitalisation and no suffixes. */
typedef struct fx_dyn_naming {
    const char *prefix;          /* "gl", "vk", "egl"; NULL or "" for none */
    const char *const *suffixes; /* "OES", "EXT": tried last, in order */
    size_t suffix_count;
    uint32_t capitalize;         /* an fx_dyn_capitalize */
    uint32_t reserved;           /* zero */
} fx_dyn_naming;

/* What a load found. Every entry is attempted, including those after a
 * missing required one, so the counts describe the whole table. */
typedef struct fx_dyn_report {
    size_t requested;     /* entries in the table */
    size_t loaded;        /* entries that had an address */
    size_t absent;        /* optional entries that had not: set to NULL */
    size_t missing;       /* required entries that had not: left untouched */
    size_t first_missing; /* index of the first of those, or FX_DYN_NONE */
} fx_dyn_report;

/* --- The library --------------------------------------------------------- */

FX_DYN_API uint32_t fx_dyn_abi_version(void);
FX_DYN_API fx_dyn_backend fx_dyn_platform_backend(void);
/* A fixed English name for a status: "library not found". */
FX_DYN_API const char *fx_dyn_status_name(fx_dyn_status status);

/* --- Opening ------------------------------------------------------------- */

/* One library by name or path, searched however this platform searches. For
 * a library that ships with the program; for one that belongs to the system,
 * fx_dyn_open_system is the safer call. *out is set only on FX_DYN_OK. */
FX_DYN_API fx_dyn_status fx_dyn_open(const char *path, fx_dyn_handle *out);

/* A library that belongs to the operating system, by bare name, from the
 * system's own directories only. On Windows, plain LoadLibrary searches the
 * program's directory first: anyone who can write a file beside the program
 * can have their d3d12.dll loaded (DLL planting). */
FX_DYN_API fx_dyn_status fx_dyn_open_system(const char *name, fx_dyn_handle *out);

/* The first of paths that opens; FX_DYN_LIBRARY_NOT_FOUND when none does.
 * index, if not NULL, is set to which one it was. */
FX_DYN_API fx_dyn_status fx_dyn_open_any(const char *const *paths, size_t count, fx_dyn_search search,
                                         fx_dyn_handle *out, size_t *index);

/* The first of names that opens and exports entry (NULL: any that opens), and
 * it stays open: *out is the caller's, to hand to whatever uses it, so the
 * library is loaded once and not twice. A library without the entry point is
 * closed again. FX_DYN_SYMBOL_NOT_FOUND when some opened and none had it,
 * FX_DYN_LIBRARY_NOT_FOUND when none opened. */
FX_DYN_API fx_dyn_status fx_dyn_probe(const char *const *names, size_t count, fx_dyn_search search,
                                      const char *entry, fx_dyn_handle *out, size_t *index);

/* Is it installed, asked without loading it: already in the process, or a
 * file where the loader would look. Advisory - see fx_dyn_presence. An
 * invalid name for FX_DYN_SEARCH_SYSTEM is FX_DYN_ABSENT. */
FX_DYN_API fx_dyn_presence fx_dyn_locate(const char *name, fx_dyn_search search);

/* Is a library of this name loaded in this process right now? Takes no
 * reference. */
FX_DYN_API int fx_dyn_is_loaded(const char *name);

/* Drop one reference. Every entry point the library handed out dies with the
 * last one. NULL is ignored. */
FX_DYN_API void fx_dyn_close(fx_dyn_handle library);

/* One exported symbol by name (never by ordinal), or NULL. */
FX_DYN_API fx_dyn_proc fx_dyn_symbol(fx_dyn_handle library, const char *name);

/* --- Resolving ----------------------------------------------------------- */

/* Ask a resolver for one name. */
FX_DYN_API fx_dyn_proc fx_dyn_resolve(const fx_dyn_resolver *resolver, const char *name);

/* --- Tables -------------------------------------------------------------- */

/* Fill table[0..count) from resolver. A found entry is set; an optional one
 * not found is set to NULL; a required one not found is left as it was.
 * FX_DYN_OK when nothing required is missing, FX_DYN_SYMBOL_NOT_FOUND when
 * something is. report may be NULL. */
FX_DYN_API fx_dyn_status fx_dyn_load(const fx_dyn_resolver *resolver, const fx_dyn_entry *entries, size_t count,
                                     fx_dyn_proc *table, fx_dyn_report *report);

/* The index of the first required entry resolver has not got, or
 * FX_DYN_NONE. Stops there, and writes nothing. */
FX_DYN_API size_t fx_dyn_first_missing(const fx_dyn_resolver *resolver, const fx_dyn_entry *entries, size_t count);

/* The name a field resolves to: prefix, the field with its first letter
 * raised if the naming says so, then suffix (may be NULL). Writes it with a
 * terminator if it fits in capacity; returns its length without one either
 * way, so a capacity of 0 asks how long. */
FX_DYN_API size_t fx_dyn_symbol_name(const char *field, const fx_dyn_naming *naming, const char *suffix,
                                     char *out, size_t capacity);

/* fx_dyn_load by field name: the names derived under naming (NULL: the
 * default). FX_DYN_NAME_TOO_LONG if a derived name would not fit in
 * FX_DYN_MAX_SYMBOL_LEN; nothing is written then. */
FX_DYN_API fx_dyn_status fx_dyn_load_fields(const fx_dyn_resolver *resolver, const fx_dyn_field *fields, size_t count,
                                            const fx_dyn_naming *naming, fx_dyn_proc *table, fx_dyn_report *report);

/* fx_dyn_first_missing by field name. */
FX_DYN_API size_t fx_dyn_first_missing_field(const fx_dyn_resolver *resolver, const fx_dyn_field *fields, size_t count,
                                             const fx_dyn_naming *naming);

#ifdef __cplusplus
}
#endif

#endif /* FLUXION_DYN_H */
