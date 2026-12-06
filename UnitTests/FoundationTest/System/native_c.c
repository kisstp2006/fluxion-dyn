/* SPDX-License-Identifier: CC0-1.0 */

/* The C API, from C: `zig build test-native`. Against the library this
 * platform is guaranteed to have already, and against fake resolvers for
 * everything a table does. */

#include "fluxion_dyn.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;

#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "%s:%d: failed: %s\n", __FILE__, __LINE__, #cond); \
            failures++;                                                      \
        }                                                                    \
    } while (0)

#if defined(_WIN32)
# define KNOWN "kernel32.dll"
# define KNOWN_SYMBOL "GetTickCount64"
#elif defined(__APPLE__)
# define KNOWN "libSystem.B.dylib"
# define KNOWN_SYMBOL "getpid"
#else
# define KNOWN "libc.so.6"
# define KNOWN_SYMBOL "getpid"
#endif

static void stub(void) {}

/* A context that knows two names, and counts what it was asked. */
static int asked = 0;
static fx_dyn_proc FX_DYN_SYSTEM context_get(const char *name) {
    asked++;
    if (strcmp(name, "fxOnlyFromContext") == 0 || strcmp(name, "fxBoth") == 0) return stub;
    return NULL;
}

/* A resolver with state: answers to names in its list. */
typedef struct fake {
    const char *const *names;
    size_t count;
    int calls;
} fake;

static fx_dyn_proc fake_resolve(void *context, const char *name) {
    fake *f = (fake *)context;
    f->calls++;
    for (size_t k = 0; k < f->count; k++)
        if (strcmp(f->names[k], name) == 0) return stub;
    return NULL;
}

static void test_basics(void) {
    CHECK(fx_dyn_abi_version() == FX_DYN_ABI_VERSION);
    CHECK(strcmp(fx_dyn_status_name(FX_DYN_LIBRARY_NOT_FOUND), "library not found") == 0);
    CHECK(strcmp(fx_dyn_status_name((fx_dyn_status)99), "unknown status") == 0);
#if defined(_WIN32)
    CHECK(fx_dyn_platform_backend() == FX_DYN_BACKEND_WINDOWS);
#else
    CHECK(fx_dyn_platform_backend() == FX_DYN_BACKEND_POSIX);
#endif
}

static void test_open(void) {
    fx_dyn_handle lib = NULL;
    CHECK(fx_dyn_open_system(KNOWN, &lib) == FX_DYN_OK);
    CHECK(lib != NULL);
    CHECK(fx_dyn_symbol(lib, KNOWN_SYMBOL) != NULL);
    CHECK(fx_dyn_symbol(lib, "fluxion_dyn_no_such_export") == NULL);
    CHECK(fx_dyn_symbol(NULL, KNOWN_SYMBOL) == NULL);
    CHECK(fx_dyn_is_loaded(KNOWN));
    fx_dyn_close(lib);
    fx_dyn_close(NULL);

    fx_dyn_handle none = NULL;
    CHECK(fx_dyn_open("fluxion-dyn-no-such-library-0000", &none) == FX_DYN_LIBRARY_NOT_FOUND);
    CHECK(none == NULL);
    CHECK(fx_dyn_open(NULL, &none) == FX_DYN_INVALID_ARGUMENT);
    CHECK(fx_dyn_open(KNOWN, NULL) == FX_DYN_INVALID_ARGUMENT);

    CHECK(fx_dyn_open_system("C:\\Windows\\System32\\kernel32.dll", &none) == FX_DYN_INVALID_NAME);
    CHECK(fx_dyn_open_system("../libc.so.6", &none) == FX_DYN_INVALID_NAME);
    CHECK(fx_dyn_open_system("/usr/lib/libc.so.6", &none) == FX_DYN_INVALID_NAME);
    CHECK(fx_dyn_open_system("", &none) == FX_DYN_INVALID_NAME);
    char longest[FX_DYN_MAX_NAME_LEN + 2];
    memset(longest, 'x', sizeof longest - 1);
    longest[sizeof longest - 1] = 0;
    CHECK(fx_dyn_open_system(longest, &none) == FX_DYN_INVALID_NAME);

#if defined(_WIN32)
    /* The path and its terminator fit, or it is refused - never truncated. */
    static char path[FX_DYN_MAX_PATH_LEN + 1];
    memset(path, 'x', FX_DYN_MAX_PATH_LEN);
    path[FX_DYN_MAX_PATH_LEN] = 0;
    CHECK(fx_dyn_open(path, &none) == FX_DYN_NAME_TOO_LONG);
    path[FX_DYN_MAX_PATH_LEN - 1] = 0;
    CHECK(fx_dyn_open(path, &none) == FX_DYN_LIBRARY_NOT_FOUND);
    /* Not UTF-8: nothing can be named by it. */
    CHECK(fx_dyn_open("\xff\xfe.dll", &none) == FX_DYN_LIBRARY_NOT_FOUND);
    CHECK(fx_dyn_open("\xed\xa0\x80.dll", &none) == FX_DYN_LIBRARY_NOT_FOUND); /* a surrogate */
    /* Two opens are one module, counted. */
    fx_dyn_handle a, b;
    CHECK(fx_dyn_open_system(KNOWN, &a) == FX_DYN_OK);
    CHECK(fx_dyn_open_system(KNOWN, &b) == FX_DYN_OK);
    CHECK(a == b);
    fx_dyn_close(b);
    CHECK(fx_dyn_symbol(a, KNOWN_SYMBOL) != NULL);
    fx_dyn_close(a);
#endif
}

static void test_any_and_probe(void) {
    const char *const names[] = {"fluxion-dyn-no-such-library-0000", NULL, KNOWN};
    fx_dyn_handle lib = NULL;
    size_t index = 99;
    CHECK(fx_dyn_open_any(names, 3, FX_DYN_SEARCH_DEFAULT, &lib, &index) == FX_DYN_OK);
    CHECK(index == 2);
    fx_dyn_close(lib);
    CHECK(fx_dyn_open_any(names, 2, FX_DYN_SEARCH_DEFAULT, &lib, &index) == FX_DYN_LIBRARY_NOT_FOUND);
    CHECK(fx_dyn_open_any(names, 0, FX_DYN_SEARCH_SYSTEM, &lib, NULL) == FX_DYN_LIBRARY_NOT_FOUND);

    /* The probe keeps what it found open, for the caller to use. */
    CHECK(fx_dyn_probe(names, 3, FX_DYN_SEARCH_SYSTEM, KNOWN_SYMBOL, &lib, &index) == FX_DYN_OK);
    CHECK(index == 2);
    CHECK(fx_dyn_symbol(lib, KNOWN_SYMBOL) != NULL);
    fx_dyn_close(lib);
    /* Opened, and without the entry point: a different answer from none. */
    CHECK(fx_dyn_probe(names, 3, FX_DYN_SEARCH_SYSTEM, "fluxion_dyn_no_such_export", &lib, NULL) == FX_DYN_SYMBOL_NOT_FOUND);
    CHECK(fx_dyn_probe(names, 2, FX_DYN_SEARCH_SYSTEM, KNOWN_SYMBOL, &lib, NULL) == FX_DYN_LIBRARY_NOT_FOUND);
    CHECK(fx_dyn_probe(NULL, 1, FX_DYN_SEARCH_SYSTEM, NULL, &lib, NULL) == FX_DYN_INVALID_ARGUMENT);
}

static void test_locate(void) {
    CHECK(fx_dyn_locate(KNOWN, FX_DYN_SEARCH_SYSTEM) == FX_DYN_PRESENT);
    CHECK(fx_dyn_locate(KNOWN, FX_DYN_SEARCH_DEFAULT) == FX_DYN_PRESENT);
    CHECK(fx_dyn_locate("fluxion-dyn-no-such-library-0000.so", FX_DYN_SEARCH_DEFAULT) != FX_DYN_PRESENT);
    CHECK(fx_dyn_locate("fluxion-dyn-no-such-library-0000.dll", FX_DYN_SEARCH_SYSTEM) != FX_DYN_PRESENT);
    CHECK(fx_dyn_locate("../" KNOWN, FX_DYN_SEARCH_SYSTEM) == FX_DYN_ABSENT);
    CHECK(fx_dyn_locate("", FX_DYN_SEARCH_DEFAULT) == FX_DYN_ABSENT);
    CHECK(fx_dyn_locate(NULL, FX_DYN_SEARCH_DEFAULT) == FX_DYN_ABSENT);
    CHECK(!fx_dyn_is_loaded("fluxion-dyn-no-such-library-0000"));
#if defined(_WIN32)
    /* Not loaded by anything in this test, and in System32 on every Windows
     * with Direct3D: found without being loaded. */
    if (!fx_dyn_is_loaded("d3d11.dll")) {
        CHECK(fx_dyn_locate("d3d11.dll", FX_DYN_SEARCH_SYSTEM) == FX_DYN_PRESENT);
        CHECK(fx_dyn_locate("d3d11", FX_DYN_SEARCH_SYSTEM) == FX_DYN_PRESENT);
        CHECK(!fx_dyn_is_loaded("d3d11.dll"));
    }
#endif
}

static void test_resolver(void) {
    fx_dyn_handle lib = NULL;
    CHECK(fx_dyn_open_system(KNOWN, &lib) == FX_DYN_OK);

    fx_dyn_resolver empty = {0};
    CHECK(fx_dyn_resolve(&empty, "anything") == NULL);
    CHECK(fx_dyn_resolve(NULL, "anything") == NULL);

    /* Context first, library second: the chain OpenGL on Windows needs. */
    fx_dyn_resolver chain = {0};
    chain.get_proc_address = context_get;
    chain.library = lib;
    asked = 0;
    CHECK(fx_dyn_resolve(&chain, "fxOnlyFromContext") == stub);
    CHECK(fx_dyn_resolve(&chain, KNOWN_SYMBOL) != NULL);
    CHECK(fx_dyn_resolve(&chain, "fluxion_dyn_no_such_export") == NULL);
    CHECK(asked == 3);

    /* A callback is asked before both. */
    const char *const known[] = {"fxBoth"};
    fake f = {known, 1, 0};
    chain.resolve = fake_resolve;
    chain.context = &f;
    asked = 0;
    CHECK(fx_dyn_resolve(&chain, "fxBoth") == stub);
    CHECK(f.calls == 1 && asked == 0);

    fx_dyn_close(lib);
}

static void test_tables(void) {
    const char *const names[] = {"glClear", "glBindVertexArrayOES", "glDrawArraysEXT", "vkThing2KHR"};
    fake f = {names, 4, 0};
    fx_dyn_resolver r = {0};
    r.resolve = fake_resolve;
    r.context = &f;

    const char *const clear[] = {"glClear"};
    const char *const vao[] = {"glBindVertexArray", "glBindVertexArrayOES"};
    const char *const missing[] = {"glMissing"};
    const char *const absent[] = {"glAbsent", "glAbsentEXT"};
    const fx_dyn_entry entries[] = {
        {clear, 1, 0},
        {vao, 2, 1},
        {missing, 1, 0},
        {absent, 2, 1},
    };
    fx_dyn_proc sentinel = (fx_dyn_proc)test_tables;
    fx_dyn_proc table[4] = {sentinel, sentinel, sentinel, sentinel};
    fx_dyn_report report;
    CHECK(fx_dyn_load(&r, entries, 4, table, &report) == FX_DYN_SYMBOL_NOT_FOUND);
    CHECK(report.requested == 4 && report.loaded == 2 && report.absent == 1 && report.missing == 1);
    CHECK(report.first_missing == 2);
    CHECK(table[0] == stub && table[1] == stub);
    CHECK(table[2] == sentinel); /* a required miss is left as it was */
    CHECK(table[3] == NULL);     /* an optional one is NULL */
    CHECK(fx_dyn_first_missing(&r, entries, 4) == 2);
    CHECK(fx_dyn_first_missing(&r, entries, 2) == FX_DYN_NONE);
    CHECK(fx_dyn_load(&r, entries, 2, table, NULL) == FX_DYN_OK);
    CHECK(fx_dyn_load(NULL, entries, 2, table, &report) == FX_DYN_INVALID_ARGUMENT);

    /* Names derived from fields. */
    char buf[64];
    fx_dyn_naming gl = {"gl", NULL, 0, FX_DYN_CAPITALIZE_AUTO, 0};
    CHECK(fx_dyn_symbol_name("clear", &gl, NULL, buf, sizeof buf) == 7 && strcmp(buf, "glClear") == 0);
    CHECK(fx_dyn_symbol_name("bindVertexArray", &gl, "OES", buf, sizeof buf) == 20 && strcmp(buf, "glBindVertexArrayOES") == 0);
    CHECK(fx_dyn_symbol_name("D3D12CreateDevice", NULL, NULL, buf, sizeof buf) == 17 && strcmp(buf, "D3D12CreateDevice") == 0);
    fx_dyn_naming never = {"gl", NULL, 0, FX_DYN_CAPITALIZE_NEVER, 0};
    CHECK(fx_dyn_symbol_name("clear", &never, NULL, buf, sizeof buf) == 7 && strcmp(buf, "glclear") == 0);
    fx_dyn_naming always = {NULL, NULL, 0, FX_DYN_CAPITALIZE_ALWAYS, 0};
    CHECK(fx_dyn_symbol_name("clear", &always, NULL, buf, sizeof buf) == 5 && strcmp(buf, "Clear") == 0);
    CHECK(fx_dyn_symbol_name("clear", &gl, NULL, NULL, 0) == 7);
    CHECK(fx_dyn_symbol_name("clear", &gl, NULL, buf, 7) == 7); /* no room for the terminator */

    const char *const suffixes[] = {"OES", "EXT"};
    fx_dyn_naming es = {"gl", suffixes, 2, FX_DYN_CAPITALIZE_AUTO, 0};
    const char *const thing_alias[] = {"vkThing2KHR"};
    const fx_dyn_field fields[] = {
        {"clear", NULL, 0, 0, 0},
        {"bindVertexArray", NULL, 0, 1, 0},
        {"drawArrays", NULL, 0, 0, 0},
        {"thing2", thing_alias, 1, 0, 0},
        {"missing", NULL, 0, 1, 0},
    };
    fx_dyn_proc procs[5];
    f.calls = 0;
    CHECK(fx_dyn_load_fields(&r, fields, 5, &es, procs, &report) == FX_DYN_OK);
    CHECK(report.loaded == 4 && report.absent == 1 && report.missing == 0 && report.first_missing == FX_DYN_NONE);
    CHECK(procs[0] == stub && procs[1] == stub && procs[2] == stub && procs[3] == stub && procs[4] == NULL);
    /* clear 1; bindVertexArray 2; drawArrays 3; thing2 2 (derived, alias);
     * missing 3 (derived, two suffixes). */
    CHECK(f.calls == 1 + 2 + 3 + 2 + 3);
    CHECK(fx_dyn_first_missing_field(&r, fields, 5, &es) == FX_DYN_NONE);
    CHECK(fx_dyn_first_missing_field(&r, fields, 3, &gl) == 2);

    static char huge[FX_DYN_MAX_SYMBOL_LEN + 8];
    memset(huge, 'a', sizeof huge - 1);
    const fx_dyn_field too_long[] = {{huge, NULL, 0, 0, 0}};
    CHECK(fx_dyn_load_fields(&r, too_long, 1, &gl, procs, &report) == FX_DYN_NAME_TOO_LONG);
    const fx_dyn_field unnamed[] = {{"", NULL, 0, 0, 0}};
    CHECK(fx_dyn_load_fields(&r, unnamed, 1, &gl, procs, &report) == FX_DYN_INVALID_ARGUMENT);
}

/* A table out of a real library, called. */
static void test_real_table(void) {
    fx_dyn_handle lib = NULL;
    CHECK(fx_dyn_open_system(KNOWN, &lib) == FX_DYN_OK);
    fx_dyn_resolver r = {0};
    r.library = lib;
    const fx_dyn_field fields[] = {
        {KNOWN_SYMBOL, NULL, 0, 0, 0},
        {"ThisWasNeverAnExport", NULL, 0, 1, 0},
    };
    fx_dyn_proc procs[2];
    fx_dyn_report report;
    CHECK(fx_dyn_load_fields(&r, fields, 2, NULL, procs, &report) == FX_DYN_OK);
    CHECK(procs[0] != NULL && procs[1] == NULL);
#if defined(_WIN32)
    unsigned long long (FX_DYN_SYSTEM *ticks)(void) = (unsigned long long (FX_DYN_SYSTEM *)(void))procs[0];
    CHECK(ticks() > 0);
#else
    int (*pid)(void) = (int (*)(void))procs[0];
    CHECK(pid() > 0);
#endif
    fx_dyn_close(lib);
}

int main(void) {
    test_basics();
    test_open();
    test_any_and_probe();
    test_locate();
    test_resolver();
    test_tables();
    test_real_table();
    if (failures) {
        fprintf(stderr, "%d failed\n", failures);
        return 1;
    }
    printf("fluxion-dyn C API: all passed\n");
    return 0;
}
