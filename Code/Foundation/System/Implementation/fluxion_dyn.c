/* SPDX-License-Identifier: CC0-1.0 */

/* Fluxion Dyn's C core. See ../fluxion_dyn.h.
 *
 * Three backends, picked here at compile time:
 *
 *   Windows  LoadLibraryExW, GetProcAddress, FreeLibrary - declared below
 *            rather than through windows.h, which is most of a compile for
 *            seven functions.
 *   POSIX    dlopen, dlsym, dlclose: Linux, Android, Apple, the BSDs, illumos.
 *   none     wasm32, freestanding, or FX_DYN_NO_LOADER: every open is
 *            FX_DYN_NOT_SUPPORTED, and tables still load from resolvers that
 *            are not libraries.
 *
 * Nothing here allocates. Names are converted and derived on the stack, in
 * buffers whose limits the header names. */

#if !defined(_WIN32)
/* dlopen's RTLD_NOLOAD, getenv, access, mmap: POSIX and a little more. */
# define _DEFAULT_SOURCE 1
# define _DARWIN_C_SOURCE 1
#endif

#include "fluxion_dyn.h"

#if defined(FX_DYN_NO_LOADER)
# define FX_DYN_WINDOWS 0
# define FX_DYN_POSIX 0
#elif defined(_WIN32)
# define FX_DYN_WINDOWS 1
# define FX_DYN_POSIX 0
#elif defined(__unix__) || defined(__unix) || defined(__APPLE__)
# define FX_DYN_WINDOWS 0
# define FX_DYN_POSIX 1
#else
# define FX_DYN_WINDOWS 0
# define FX_DYN_POSIX 0
#endif

#if FX_DYN_POSIX
# include <dlfcn.h>
# include <fcntl.h>
# include <stdlib.h>
# include <sys/mman.h>
# include <sys/stat.h>
# include <unistd.h>
#endif

/* --- Small things, no C library needed ----------------------------------- */

static size_t fx_dyn_strlen(const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    return n;
}

/* The first n bytes of a and b are the same. */
FX_MAYBE_UNUSED static int fx_dyn_streq_n(const char *a, const char *b, size_t n) {
    for (size_t k = 0; k < n; k++)
        if (a[k] != b[k]) return 0;
    return 1;
}

/* memcpy, without asking the C library for it. */
FX_MAYBE_UNUSED static void fx_dyn_copy(void *to, const void *from, size_t n) {
    unsigned char *t = (unsigned char *)to;
    const unsigned char *f = (const unsigned char *)from;
    for (size_t k = 0; k < n; k++) t[k] = f[k];
}

/* The rule fx_dyn_open_system enforces on every platform: a bare file name. */
static int fx_dyn_bare_name(const char *name) {
    size_t n = 0;
    for (; name[n]; n++) {
        char c = name[n];
        if (c == '\\' || c == '/' || c == ':') return 0;
        if (n >= FX_DYN_MAX_NAME_LEN) return 0;
    }
    return n > 0;
}

/* --- Windows ------------------------------------------------------------- */

#if FX_DYN_WINDOWS

typedef unsigned short fx_dyn_wchar;

#define FX_DYN_WINAPI __stdcall

FX_IMPORT void *FX_DYN_WINAPI LoadLibraryExW(const fx_dyn_wchar *name, void *file, unsigned long flags);
FX_IMPORT fx_dyn_proc FX_DYN_WINAPI GetProcAddress(void *module, const char *name);
FX_IMPORT int FX_DYN_WINAPI FreeLibrary(void *module);
FX_IMPORT void *FX_DYN_WINAPI GetModuleHandleW(const fx_dyn_wchar *name);
FX_IMPORT unsigned int FX_DYN_WINAPI GetSystemDirectoryW(fx_dyn_wchar *buffer, unsigned int size);
FX_IMPORT unsigned long FX_DYN_WINAPI GetFileAttributesW(const fx_dyn_wchar *name);
FX_IMPORT unsigned long FX_DYN_WINAPI SearchPathW(const fx_dyn_wchar *path, const fx_dyn_wchar *file, const fx_dyn_wchar *extension,
                                                unsigned long size, fx_dyn_wchar *buffer, fx_dyn_wchar **file_part);

/* LOAD_LIBRARY_SEARCH_SYSTEM32: the system directory, and stop. */
#define FX_DYN_SEARCH_SYSTEM32 0x00000800u
#define FX_DYN_INVALID_ATTRIBUTES 0xFFFFFFFFu
#define FX_DYN_ATTRIBUTE_DIRECTORY 0x10u

/* UTF-8 to UTF-16, strict: an overlong form, an encoded surrogate or anything
 * past U+10FFFF is not a name, and is refused rather than guessed at. Returns
 * the units written without the terminator, or -1. Checked against the byte
 * length beforehand by the callers: UTF-16 never needs more units than UTF-8
 * has bytes. */
static long fx_dyn_widen(const char *s, size_t len, fx_dyn_wchar *out) {
    const unsigned char *p = (const unsigned char *)s;
    size_t i = 0, o = 0;
    while (i < len) {
        unsigned c = p[i];
        unsigned long cp;
        size_t extra;
        if (c < 0x80) { cp = c; extra = 0; }
        else if (c >= 0xC2 && c <= 0xDF) { cp = c & 0x1F; extra = 1; }
        else if (c >= 0xE0 && c <= 0xEF) { cp = c & 0x0F; extra = 2; }
        else if (c >= 0xF0 && c <= 0xF4) { cp = c & 0x07; extra = 3; }
        else return -1;
        if (i + extra >= len) return -1;
        for (size_t k = 1; k <= extra; k++) {
            unsigned d = p[i + k];
            if ((d & 0xC0) != 0x80) return -1;
            cp = (cp << 6) | (d & 0x3F);
        }
        if ((extra == 2 && cp < 0x800) || (extra == 3 && (cp < 0x10000 || cp > 0x10FFFF))) return -1;
        if (cp >= 0xD800 && cp <= 0xDFFF) return -1;
        if (cp >= 0x10000) {
            cp -= 0x10000;
            out[o++] = (fx_dyn_wchar)(0xD800 + (cp >> 10));
            out[o++] = (fx_dyn_wchar)(0xDC00 + (cp & 0x3FF));
        } else {
            out[o++] = (fx_dyn_wchar)cp;
        }
        i += extra + 1;
    }
    out[o] = 0;
    return (long)o;
}

static fx_dyn_status fx_dyn_load_impl(const char *path, unsigned long flags, fx_dyn_handle *out) {
    fx_dyn_wchar wide[FX_DYN_MAX_PATH_LEN];
    size_t len = fx_dyn_strlen(path);
    if (len + 1 > FX_DYN_MAX_PATH_LEN) return FX_DYN_NAME_TOO_LONG;
    if (fx_dyn_widen(path, len, wide) < 0) return FX_DYN_LIBRARY_NOT_FOUND;
    void *module = LoadLibraryExW(wide, 0, flags);
    if (!module) return FX_DYN_LIBRARY_NOT_FOUND;
    *out = module;
    return FX_DYN_OK;
}

static int fx_dyn_has_separator(const char *s) {
    for (; *s; s++)
        if (*s == '\\' || *s == '/' || *s == ':') return 1;
    return 0;
}

static int fx_dyn_has_dot(const char *s) {
    for (; *s; s++)
        if (*s == '.') return 1;
    return 0;
}

static int fx_dyn_is_file(const fx_dyn_wchar *path) {
    unsigned long attributes = GetFileAttributesW(path);
    return attributes != FX_DYN_INVALID_ATTRIBUTES && !(attributes & FX_DYN_ATTRIBUTE_DIRECTORY);
}

static fx_dyn_presence fx_dyn_locate_impl(const char *name, fx_dyn_search search) {
    fx_dyn_wchar wide[FX_DYN_MAX_PATH_LEN];
    size_t len = fx_dyn_strlen(name);
    if (len + 1 > FX_DYN_MAX_PATH_LEN) return FX_DYN_ABSENT;
    long units = fx_dyn_widen(name, len, wide);
    if (units < 0) return FX_DYN_ABSENT;

    if (search == FX_DYN_SEARCH_SYSTEM) {
        /* <system directory>\<name>, with the .dll LoadLibrary would add. */
        fx_dyn_wchar full[FX_DYN_MAX_PATH_LEN + 300];
        unsigned int dir = GetSystemDirectoryW(full, 260);
        if (dir == 0 || dir >= 260) return FX_DYN_ABSENT;
        full[dir++] = '\\';
        for (long k = 0; k <= units; k++) full[dir + (size_t)k] = wide[k];
        if (!fx_dyn_has_dot(name)) {
            static const fx_dyn_wchar ext[] = {'.', 'd', 'l', 'l', 0};
            for (int k = 0; k < 5; k++) full[dir + (size_t)units + (size_t)k] = ext[k];
        }
        return fx_dyn_is_file(full) ? FX_DYN_PRESENT : FX_DYN_ABSENT;
    }

    if (GetModuleHandleW(wide)) return FX_DYN_PRESENT;
    if (fx_dyn_has_separator(name)) return fx_dyn_is_file(wide) ? FX_DYN_PRESENT : FX_DYN_ABSENT;
    /* SearchPath's order is close to LoadLibrary's - the program's directory,
     * the system directories, PATH - which is as close as asking gets without
     * loading. */
    static const fx_dyn_wchar dll[] = {'.', 'd', 'l', 'l', 0};
    fx_dyn_wchar found[FX_DYN_MAX_PATH_LEN];
    unsigned long n = SearchPathW(0, wide, dll, FX_DYN_MAX_PATH_LEN, found, 0);
    return (n > 0 && n < FX_DYN_MAX_PATH_LEN) ? FX_DYN_PRESENT : FX_DYN_ABSENT;
}

static int fx_dyn_is_loaded_impl(const char *name) {
    fx_dyn_wchar wide[FX_DYN_MAX_PATH_LEN];
    size_t len = fx_dyn_strlen(name);
    if (len + 1 > FX_DYN_MAX_PATH_LEN || fx_dyn_widen(name, len, wide) < 0) return 0;
    return GetModuleHandleW(wide) != 0;
}

#endif /* FX_DYN_WINDOWS */

/* --- POSIX --------------------------------------------------------------- */

#if FX_DYN_POSIX

static fx_dyn_status fx_dyn_load_impl(const char *path, fx_dyn_handle *out) {
    /* RTLD_LAZY alone, as std.DynLib always asked for. */
    void *handle = dlopen(path, RTLD_LAZY);
    if (!handle) return FX_DYN_LIBRARY_NOT_FOUND;
    *out = handle;
    return FX_DYN_OK;
}

static int fx_dyn_is_loaded_impl(const char *name) {
# if defined(RTLD_NOLOAD)
    void *handle = dlopen(name, RTLD_LAZY | RTLD_NOLOAD);
    if (!handle) return 0;
    dlclose(handle); /* NOLOAD took a reference when it found one */
    return 1;
# else
    (void)name;
    return 0;
# endif
}

static int fx_dyn_exists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

/* dir + "/" + name exists? */
static int fx_dyn_in_dir(const char *dir, size_t dir_len, const char *name, size_t name_len) {
    char path[4096];
    if (dir_len == 0 || dir_len + 1 + name_len + 1 > sizeof path) return 0;
    for (size_t k = 0; k < dir_len; k++) path[k] = dir[k];
    path[dir_len] = '/';
    for (size_t k = 0; k <= name_len; k++) path[dir_len + 1 + k] = name[k];
    return fx_dyn_exists(path);
}

/* Each directory of a ':'-separated list, as the dynamic linker reads it. */
static int fx_dyn_in_list(const char *list, const char *name, size_t name_len) {
    if (!list) return 0;
    while (*list) {
        const char *end = list;
        while (*end && *end != ':') end++;
        if (fx_dyn_in_dir(list, (size_t)(end - list), name, name_len)) return 1;
        list = *end ? end + 1 : end;
    }
    return 0;
}

static int fx_dyn_in_dirs(const char *const *dirs, const char *name, size_t name_len) {
    for (; *dirs; dirs++)
        if (fx_dyn_in_dir(*dirs, fx_dyn_strlen(*dirs), name, name_len)) return 1;
    return 0;
}

# if defined(__linux__) && !defined(__ANDROID__)
/* glibc's /etc/ld.so.cache, new format: what ldconfig found in every
 * directory ld.so.conf names, which is where a distribution puts a driver
 * that lives outside /usr/lib. Read in place, by mapping it. */
static int fx_dyn_in_ld_cache(const char *name) {
    int fd = open("/etc/ld.so.cache", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat st;
    int found = 0;
    if (fstat(fd, &st) == 0 && st.st_size > 64) {
        size_t size = (size_t)st.st_size;
        const unsigned char *map = (const unsigned char *)mmap(0, size, PROT_READ, MAP_PRIVATE, fd, 0);
        if (map != (const unsigned char *)MAP_FAILED) {
            static const char old_magic[] = "ld.so-1.7.0";
            static const char new_magic[] = "glibc-ld.so.cache1.1";
            size_t base = 0;
            int ok = 1;
            if (size >= 16 && fx_dyn_streq_n((const char *)map, old_magic, 11)) {
                uint32_t old_count;
                fx_dyn_copy(&old_count, map + 12, 4);
                base = 16 + (size_t)old_count * 12;
                base = (base + 7) & ~(size_t)7;
            }
            if (base + 48 > size || !fx_dyn_streq_n((const char *)map + base, new_magic, 20)) ok = 0;
            if (ok) {
                uint32_t count;
                fx_dyn_copy(&count, map + base + 20, 4);
                /* The flags of a library this process can load; 0 accepts
                 * any, where the architecture's value is not known here. */
#  if defined(__x86_64__) && defined(__LP64__)
                const int32_t want = 0x0300;
#  elif defined(__aarch64__)
                const int32_t want = 0x0a00;
#  elif defined(__i386__)
                const int32_t want = 0x0000;
#  elif defined(__riscv) && __riscv_xlen == 64 && defined(__riscv_float_abi_double)
                const int32_t want = 0x1000;
#  else
                const int32_t want = -1;
#  endif
                for (uint32_t k = 0; k < count && !found; k++) {
                    size_t at = base + 48 + (size_t)k * 24;
                    if (at + 24 > size) break;
                    int32_t flags;
                    uint32_t key;
                    fx_dyn_copy(&flags, map + at, 4);
                    fx_dyn_copy(&key, map + at + 4, 4);
                    if (want != -1 && (flags & 0xff00) != want) continue;
                    size_t str = base + key;
                    if (str >= size) continue;
                    /* Compare within the mapping, never past it. */
                    const char *s = (const char *)map + str;
                    size_t limit = size - str, i = 0;
                    while (i < limit && name[i] && s[i] == name[i]) i++;
                    if (i < limit && name[i] == 0 && s[i] == 0) found = 1;
                }
            }
            munmap((void *)map, size);
        }
    }
    close(fd);
    return found;
}
# endif

static fx_dyn_presence fx_dyn_locate_impl(const char *name) {
    if (fx_dyn_is_loaded_impl(name)) return FX_DYN_PRESENT;
    size_t len = fx_dyn_strlen(name);
    int has_slash = 0;
    for (size_t k = 0; k < len; k++) has_slash |= name[k] == '/';

# if defined(__APPLE__)
    /* A system library has been in the dyld shared cache and not on disk
     * since macOS 11, so not finding a file says nothing. */
    if (has_slash) return fx_dyn_exists(name) ? FX_DYN_PRESENT : FX_DYN_UNKNOWN;
    if (fx_dyn_in_list(getenv("DYLD_LIBRARY_PATH"), name, len)) return FX_DYN_PRESENT;
    const char *fallback = getenv("DYLD_FALLBACK_LIBRARY_PATH");
    static const char *const apple_dirs[] = {"/usr/local/lib", "/usr/lib", 0};
    if (fallback ? fx_dyn_in_list(fallback, name, len) : fx_dyn_in_dirs(apple_dirs, name, len)) return FX_DYN_PRESENT;
    return FX_DYN_UNKNOWN;
# elif defined(__ANDROID__)
    /* An app's own libraries are in its linker namespace, which only the
     * linker knows; the system's are in these. */
    if (has_slash) return fx_dyn_exists(name) ? FX_DYN_PRESENT : FX_DYN_ABSENT;
#  if defined(__LP64__)
    static const char *const android_dirs[] = {"/system/lib64", "/vendor/lib64", "/system_ext/lib64", "/odm/lib64", 0};
#  else
    static const char *const android_dirs[] = {"/system/lib", "/vendor/lib", "/system_ext/lib", "/odm/lib", 0};
#  endif
    if (fx_dyn_in_list(getenv("LD_LIBRARY_PATH"), name, len) || fx_dyn_in_dirs(android_dirs, name, len)) return FX_DYN_PRESENT;
    return FX_DYN_UNKNOWN;
# else
    if (has_slash) return fx_dyn_exists(name) ? FX_DYN_PRESENT : FX_DYN_ABSENT;
    if (fx_dyn_in_list(getenv("LD_LIBRARY_PATH"), name, len)) return FX_DYN_PRESENT;
#  if defined(__linux__)
    if (fx_dyn_in_ld_cache(name)) return FX_DYN_PRESENT;
#  endif
    static const char *const dirs[] = {
#  if defined(__linux__) && defined(__x86_64__)
        "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu",
#  elif defined(__linux__) && defined(__aarch64__)
        "/lib/aarch64-linux-gnu", "/usr/lib/aarch64-linux-gnu",
#  elif defined(__linux__) && defined(__i386__)
        "/lib/i386-linux-gnu", "/usr/lib/i386-linux-gnu",
#  elif defined(__linux__) && defined(__arm__)
        "/lib/arm-linux-gnueabihf", "/usr/lib/arm-linux-gnueabihf",
#  elif defined(__linux__) && defined(__riscv)
        "/lib/riscv64-linux-gnu", "/usr/lib/riscv64-linux-gnu",
#  endif
#  if defined(__LP64__)
        "/lib64", "/usr/lib64",
#  endif
        "/lib", "/usr/lib", "/usr/local/lib", 0,
    };
    return fx_dyn_in_dirs(dirs, name, len) ? FX_DYN_PRESENT : FX_DYN_ABSENT;
# endif
}

#endif /* FX_DYN_POSIX */

/* --- The library --------------------------------------------------------- */

FX_DYN_API uint32_t fx_dyn_abi_version(void) { return FX_DYN_ABI_VERSION; }

FX_DYN_API fx_dyn_backend fx_dyn_platform_backend(void) {
#if FX_DYN_WINDOWS
    return FX_DYN_BACKEND_WINDOWS;
#elif FX_DYN_POSIX
    return FX_DYN_BACKEND_POSIX;
#else
    return FX_DYN_BACKEND_NONE;
#endif
}

FX_DYN_API const char *fx_dyn_status_name(fx_dyn_status status) {
    switch (status) {
    case FX_DYN_OK: return "ok";
    case FX_DYN_LIBRARY_NOT_FOUND: return "library not found";
    case FX_DYN_INVALID_NAME: return "invalid name";
    case FX_DYN_NAME_TOO_LONG: return "name too long";
    case FX_DYN_NOT_SUPPORTED: return "not supported";
    case FX_DYN_SYMBOL_NOT_FOUND: return "symbol not found";
    case FX_DYN_INVALID_ARGUMENT: return "invalid argument";
    }
    return "unknown status";
}

/* --- Opening ------------------------------------------------------------- */

FX_DYN_API fx_dyn_status fx_dyn_open(const char *path, fx_dyn_handle *out) {
    if (!path || !out) return FX_DYN_INVALID_ARGUMENT;
#if FX_DYN_WINDOWS
    return fx_dyn_load_impl(path, 0, out);
#elif FX_DYN_POSIX
    return fx_dyn_load_impl(path, out);
#else
    return FX_DYN_NOT_SUPPORTED;
#endif
}

FX_DYN_API fx_dyn_status fx_dyn_open_system(const char *name, fx_dyn_handle *out) {
    if (!name || !out) return FX_DYN_INVALID_ARGUMENT;
    /* Checked first, and the same everywhere: a name that would bypass the
     * system-only search is refused even where nothing could be opened. */
    if (!fx_dyn_bare_name(name)) return FX_DYN_INVALID_NAME;
#if FX_DYN_WINDOWS
    return fx_dyn_load_impl(name, FX_DYN_SEARCH_SYSTEM32, out);
#elif FX_DYN_POSIX
    /* dlopen of a bare name already consults the configured search paths and
     * never the program's own directory. */
    return fx_dyn_load_impl(name, out);
#else
    return FX_DYN_NOT_SUPPORTED;
#endif
}

static fx_dyn_status fx_dyn_open_by(const char *name, fx_dyn_search search, fx_dyn_handle *out) {
    return search == FX_DYN_SEARCH_SYSTEM ? fx_dyn_open_system(name, out) : fx_dyn_open(name, out);
}

FX_DYN_API fx_dyn_status fx_dyn_open_any(const char *const *paths, size_t count, fx_dyn_search search,
                                         fx_dyn_handle *out, size_t *index) {
    return fx_dyn_probe(paths, count, search, 0, out, index);
}

FX_DYN_API fx_dyn_status fx_dyn_probe(const char *const *names, size_t count, fx_dyn_search search,
                                      const char *entry, fx_dyn_handle *out, size_t *index) {
    if (!out || (!names && count)) return FX_DYN_INVALID_ARGUMENT;
    if (fx_dyn_platform_backend() == FX_DYN_BACKEND_NONE) return FX_DYN_NOT_SUPPORTED;
    int opened_without = 0;
    for (size_t k = 0; k < count; k++) {
        fx_dyn_handle handle;
        if (!names[k] || fx_dyn_open_by(names[k], search, &handle) != FX_DYN_OK) continue;
        if (entry && !fx_dyn_symbol(handle, entry)) {
            fx_dyn_close(handle);
            opened_without = 1;
            continue;
        }
        *out = handle;
        if (index) *index = k;
        return FX_DYN_OK;
    }
    return opened_without ? FX_DYN_SYMBOL_NOT_FOUND : FX_DYN_LIBRARY_NOT_FOUND;
}

FX_DYN_API fx_dyn_presence fx_dyn_locate(const char *name, fx_dyn_search search) {
    if (!name || !*name) return FX_DYN_ABSENT;
    if (search == FX_DYN_SEARCH_SYSTEM && !fx_dyn_bare_name(name)) return FX_DYN_ABSENT;
#if FX_DYN_WINDOWS
    return fx_dyn_locate_impl(name, search);
#elif FX_DYN_POSIX
    return fx_dyn_locate_impl(name);
#else
    return FX_DYN_ABSENT;
#endif
}

FX_DYN_API int fx_dyn_is_loaded(const char *name) {
    if (!name || !*name) return 0;
#if FX_DYN_WINDOWS || FX_DYN_POSIX
    return fx_dyn_is_loaded_impl(name);
#else
    return 0;
#endif
}

FX_DYN_API void fx_dyn_close(fx_dyn_handle library) {
    if (!library) return;
#if FX_DYN_WINDOWS
    FreeLibrary(library);
#elif FX_DYN_POSIX
    dlclose(library);
#endif
}

FX_DYN_API fx_dyn_proc fx_dyn_symbol(fx_dyn_handle library, const char *name) {
    if (!library || !name) return 0;
#if FX_DYN_WINDOWS
    return GetProcAddress(library, name);
#elif FX_DYN_POSIX
    /* An object pointer to a function pointer: what POSIX promises dlsym's
     * answer can be converted to. */
    void *symbol = dlsym(library, name);
    fx_dyn_proc proc;
    fx_dyn_copy(&proc, &symbol, sizeof proc);
    return proc;
#else
    return 0;
#endif
}

/* --- Resolving ----------------------------------------------------------- */

FX_DYN_API fx_dyn_proc fx_dyn_resolve(const fx_dyn_resolver *resolver, const char *name) {
    if (!resolver || !name) return 0;
    fx_dyn_proc found;
    if (resolver->resolve && (found = resolver->resolve(resolver->context, name))) return found;
    if (resolver->get_proc_address && (found = resolver->get_proc_address(name))) return found;
    if (resolver->library) return fx_dyn_symbol(resolver->library, name);
    return 0;
}

/* --- Tables -------------------------------------------------------------- */

static fx_dyn_proc fx_dyn_first_of(const fx_dyn_resolver *resolver, const fx_dyn_entry *entry) {
    if (!entry->names) return 0;
    for (uint32_t k = 0; k < entry->name_count; k++) {
        fx_dyn_proc found = fx_dyn_resolve(resolver, entry->names[k]);
        if (found) return found;
    }
    return 0;
}

static void fx_dyn_report_start(fx_dyn_report *report, size_t count) {
    report->requested = count;
    report->loaded = 0;
    report->absent = 0;
    report->missing = 0;
    report->first_missing = FX_DYN_NONE;
}

static void fx_dyn_report_entry(fx_dyn_report *report, size_t index, fx_dyn_proc found, uint32_t optional, fx_dyn_proc *slot) {
    if (found) {
        *slot = found;
        report->loaded++;
    } else if (optional) {
        *slot = 0;
        report->absent++;
    } else {
        if (report->missing++ == 0) report->first_missing = index;
    }
}

FX_DYN_API fx_dyn_status fx_dyn_load(const fx_dyn_resolver *resolver, const fx_dyn_entry *entries, size_t count,
                                     fx_dyn_proc *table, fx_dyn_report *report) {
    fx_dyn_report local;
    if (!report) report = &local;
    fx_dyn_report_start(report, count);
    if (!resolver || (count && (!entries || !table))) return FX_DYN_INVALID_ARGUMENT;
    for (size_t k = 0; k < count; k++)
        fx_dyn_report_entry(report, k, fx_dyn_first_of(resolver, &entries[k]), entries[k].optional, &table[k]);
    return report->missing ? FX_DYN_SYMBOL_NOT_FOUND : FX_DYN_OK;
}

FX_DYN_API size_t fx_dyn_first_missing(const fx_dyn_resolver *resolver, const fx_dyn_entry *entries, size_t count) {
    if (!resolver || (count && !entries)) return FX_DYN_NONE;
    for (size_t k = 0; k < count; k++) {
        if (entries[k].optional) continue;
        if (!fx_dyn_first_of(resolver, &entries[k])) return k;
    }
    return FX_DYN_NONE;
}

static int fx_dyn_raise(const fx_dyn_naming *naming, size_t prefix_len) {
    switch (naming ? naming->capitalize : FX_DYN_CAPITALIZE_AUTO) {
    case FX_DYN_CAPITALIZE_ALWAYS: return 1;
    case FX_DYN_CAPITALIZE_NEVER: return 0;
    default: return prefix_len > 0;
    }
}

FX_DYN_API size_t fx_dyn_symbol_name(const char *field, const fx_dyn_naming *naming, const char *suffix,
                                     char *out, size_t capacity) {
    if (!field) field = "";
    const char *prefix = naming && naming->prefix ? naming->prefix : "";
    if (!suffix) suffix = "";
    size_t p = fx_dyn_strlen(prefix), f = fx_dyn_strlen(field), s = fx_dyn_strlen(suffix);
    size_t len = p + f + s;
    if (!out || capacity < len + 1) return len;
    size_t o = 0;
    for (size_t k = 0; k < p; k++) out[o++] = prefix[k];
    for (size_t k = 0; k < f; k++) {
        char c = field[k];
        if (k == 0 && fx_dyn_raise(naming, p) && c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
        out[o++] = c;
    }
    for (size_t k = 0; k < s; k++) out[o++] = suffix[k];
    out[o] = 0;
    return len;
}

/* Every name a field is tried under, in order, until one answers. */
static fx_dyn_proc fx_dyn_resolve_field(const fx_dyn_resolver *resolver, const fx_dyn_field *field, const fx_dyn_naming *naming) {
    char name[FX_DYN_MAX_SYMBOL_LEN];
    fx_dyn_proc found;
    fx_dyn_symbol_name(field->name, naming, 0, name, sizeof name);
    if ((found = fx_dyn_resolve(resolver, name))) return found;
    for (size_t k = 0; k < field->alias_count; k++)
        if (field->aliases[k] && (found = fx_dyn_resolve(resolver, field->aliases[k]))) return found;
    if (naming) {
        for (size_t k = 0; k < naming->suffix_count; k++) {
            fx_dyn_symbol_name(field->name, naming, naming->suffixes[k], name, sizeof name);
            if ((found = fx_dyn_resolve(resolver, name))) return found;
        }
    }
    return 0;
}

/* Every derived name fits, and every field has a name: checked before a
 * single entry is written. */
static fx_dyn_status fx_dyn_check_fields(const fx_dyn_field *fields, size_t count, const fx_dyn_naming *naming) {
    if (count && !fields) return FX_DYN_INVALID_ARGUMENT;
    if (naming && naming->suffix_count && !naming->suffixes) return FX_DYN_INVALID_ARGUMENT;
    for (size_t k = 0; k < count; k++) {
        if (!fields[k].name || !fields[k].name[0]) return FX_DYN_INVALID_ARGUMENT;
        if (fields[k].alias_count && !fields[k].aliases) return FX_DYN_INVALID_ARGUMENT;
        if (fx_dyn_symbol_name(fields[k].name, naming, 0, 0, 0) >= FX_DYN_MAX_SYMBOL_LEN) return FX_DYN_NAME_TOO_LONG;
        for (size_t s = 0; naming && s < naming->suffix_count; s++)
            if (fx_dyn_symbol_name(fields[k].name, naming, naming->suffixes[s], 0, 0) >= FX_DYN_MAX_SYMBOL_LEN)
                return FX_DYN_NAME_TOO_LONG;
    }
    return FX_DYN_OK;
}

FX_DYN_API fx_dyn_status fx_dyn_load_fields(const fx_dyn_resolver *resolver, const fx_dyn_field *fields, size_t count,
                                            const fx_dyn_naming *naming, fx_dyn_proc *table, fx_dyn_report *report) {
    fx_dyn_report local;
    if (!report) report = &local;
    fx_dyn_report_start(report, count);
    if (!resolver || (count && !table)) return FX_DYN_INVALID_ARGUMENT;
    fx_dyn_status checked = fx_dyn_check_fields(fields, count, naming);
    if (checked != FX_DYN_OK) return checked;
    for (size_t k = 0; k < count; k++)
        fx_dyn_report_entry(report, k, fx_dyn_resolve_field(resolver, &fields[k], naming), fields[k].optional, &table[k]);
    return report->missing ? FX_DYN_SYMBOL_NOT_FOUND : FX_DYN_OK;
}

FX_DYN_API size_t fx_dyn_first_missing_field(const fx_dyn_resolver *resolver, const fx_dyn_field *fields, size_t count,
                                             const fx_dyn_naming *naming) {
    if (!resolver || fx_dyn_check_fields(fields, count, naming) != FX_DYN_OK) return FX_DYN_NONE;
    for (size_t k = 0; k < count; k++) {
        if (fields[k].optional) continue;
        if (!fx_dyn_resolve_field(resolver, &fields[k], naming)) return k;
    }
    return FX_DYN_NONE;
}
