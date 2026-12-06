// SPDX-License-Identifier: CC0-1.0
using System.Runtime.InteropServices;
using Fluxion.Dyn;

int failures = 0;

void True(bool condition, string what)
{
    if (condition) return;
    Console.Error.WriteLine($"failed: {what}");
    failures++;
}

void Throws(DynStatus status, Action action, string what)
{
    try
    {
        action();
        True(false, $"{what}: nothing thrown");
    }
    catch (DynException e)
    {
        True(e.Status == status, $"{what}: {e.Status}, not {status}");
    }
}

bool windows = OperatingSystem.IsWindows();
string known = windows ? "kernel32.dll" : OperatingSystem.IsMacOS() ? "libSystem.B.dylib" : "libc.so.6";
string knownSymbol = windows ? "GetTickCount64" : "getpid";
const string Nowhere = "fluxion-dyn-no-such-library-0000";

True(SharedLibrary.Backend == (windows ? DynBackend.Windows : DynBackend.Posix), "backend");

// Opening, and one symbol out of it, called.
unsafe
{
    using var lib = SharedLibrary.OpenSystem(known);
    True(lib.Name == known, "name kept");
    nint symbol = lib.Symbol(knownSymbol);
    True(symbol != 0, "a symbol that is there");
    True(lib.Symbol("fluxion_dyn_no_such_export") == 0, "a symbol that is not");
    if (windows) True(((delegate* unmanaged<ulong>)symbol)() > 0, "GetTickCount64 called");
    else True(((delegate* unmanaged<int>)symbol)() > 0, "getpid called");
}

// What is refused, and what is not there.
Throws(DynStatus.LibraryNotFound, () => SharedLibrary.Open(Nowhere), "a library that is not there");
Throws(DynStatus.InvalidName, () => SharedLibrary.OpenSystem("../" + known), "a path to openSystem");
Throws(DynStatus.InvalidName, () => SharedLibrary.OpenSystem(""), "an empty name");
Throws(DynStatus.LibraryNotFound, () => SharedLibrary.OpenAny([Nowhere + ".so", Nowhere + ".dll"]), "none of a list");
if (windows) Throws(DynStatus.NameTooLong, () => SharedLibrary.Open(new string('x', 1024)), "a path too long");

// A disposed library says so, and a second dispose is nothing.
{
    var lib = SharedLibrary.OpenSystem(known);
    lib.Dispose();
    lib.Dispose();
    try { lib.Symbol(knownSymbol); True(false, "disposed: nothing thrown"); }
    catch (ObjectDisposedException) { }
}

// The first that opens, and a probe that hands over what it found.
using (var any = SharedLibrary.OpenAny([Nowhere, known]))
    True(any.Name == known, "openAny: the one that opened");
using (var probed = SharedLibrary.Probe([Nowhere, known], knownSymbol, Search.System))
{
    True(probed.Name == known && probed.Symbol(knownSymbol) != 0, "probe: handed over, open");
}
Throws(DynStatus.SymbolNotFound, () => SharedLibrary.Probe([known], "fluxion_dyn_no_such_export", Search.System), "opened, and without the entry point");
Throws(DynStatus.LibraryNotFound, () => SharedLibrary.Probe([Nowhere], null), "probe: none opened");
True(SharedLibrary.TryProbe([Nowhere], null) is null, "tryProbe: null rather than thrown");

if (windows && !SharedLibrary.IsLoaded("d3d11.dll"))
{
    // Found without being loaded; loaded once by the probe, and not again.
    True(SharedLibrary.Locate("d3d11.dll", Search.System) == Presence.Present, "locate d3d11");
    True(!SharedLibrary.IsLoaded("d3d11.dll"), "locate loads nothing");
    using (var d3d11 = SharedLibrary.Probe(["d3d11.dll"], "D3D11CreateDevice", Search.System))
        True(SharedLibrary.IsLoaded("d3d11.dll"), "the probe's library stays loaded");
    True(!SharedLibrary.IsLoaded("d3d11.dll"), "and goes with its dispose");
}

// Asking without loading.
True(SharedLibrary.Locate(known, Search.System) == Presence.Present, "locate a system library");
True(SharedLibrary.Locate(Nowhere + ".dll") != Presence.Present, "locate one that is not there");
True(SharedLibrary.Locate("../" + known, Search.System) == Presence.Absent, "locate refuses a path for the system");
True(SharedLibrary.IsLoaded(known), "a system library is loaded");

// Names.
True(Dyn.SymbolName("clear", new Naming("gl")) == "glClear", "glClear");
True(Dyn.SymbolName("cmdDraw", new Naming("vk")) == "vkCmdDraw", "vkCmdDraw");
True(Dyn.SymbolName("D3D12CreateDevice") == "D3D12CreateDevice", "no prefix");
True(Dyn.SymbolName("bindVertexArray", new Naming("gl"), "OES") == "glBindVertexArrayOES", "suffixed");
True(Dyn.SymbolName("clear", new Naming("gl", Capitalize.Never)) == "glclear", "never");

// A table from a callback, a context and a library, in that order.
{
    var asked = new List<string>();
    nint stub = 0x1000;
    var resolver = new Resolver
    {
        Callback = name =>
        {
            asked.Add(name);
            return name is "glClear" or "glBindVertexArrayOES" or "vkThing2KHR" ? stub : 0;
        },
    };
    TableField[] fields =
    [
        new("clear"),
        new("bindVertexArray", Optional: true),
        new("thing2", false, "vkThing2KHR"),
        new("absent", Optional: true),
        new("missing"),
    ];
    var table = new nint[fields.Length];
    table[4] = 7;
    var report = Dyn.TryLoad(resolver, fields, table, new Naming("gl", Capitalize.Auto, "OES"));
    True(report is { Requested: 5, Loaded: 3, Absent: 1, Missing: 1, FirstMissing: "glMissing" }, $"report: {report}");
    True(table[0] == stub && table[1] == stub && table[2] == stub && table[3] == 0, "table filled");
    True(table[4] == 7, "a required miss is left as it was");
    True(asked.SequenceEqual(["glClear", "glBindVertexArray", "glBindVertexArrayOES", "glThing2", "vkThing2KHR",
        "glAbsent", "glAbsentOES", "glMissing", "glMissingOES"]), "asked in order: derived, aliases, suffixes");
    True(asked.IndexOf("vkThing2KHR") == asked.IndexOf("glThing2") + 1, "an alias before a suffix");
    True(Dyn.FirstMissing(resolver, fields, new Naming("gl")) == "glMissing", "first missing");
    Throws(DynStatus.SymbolNotFound, () => Dyn.Load(resolver, fields, new Naming("gl")), "load fails on a required miss");
}

// The same table straight out of a library, and through a chain.
unsafe
{
    using var lib = SharedLibrary.OpenSystem(known);
    var loaded = Dyn.Load(new Resolver { Library = lib }, [new TableField(knownSymbol), new TableField("ThisWasNeverAnExport", true)]);
    True(loaded[0] == lib.Symbol(knownSymbol) && loaded[1] == 0, "a table from a library");

    var chain = new Resolver { Callback = _ => 0, Library = lib };
    True(Dyn.Resolve(chain, knownSymbol) != 0, "the library behind a callback that knows nothing");
    True(Dyn.Resolve(new Resolver(), knownSymbol) == 0, "an empty resolver answers nothing");

    // A callback that throws has not got the name.
    True(Dyn.Resolve(new Resolver { Callback = _ => throw new InvalidOperationException() }, "x") == 0, "a throwing callback");
}

if (failures > 0)
{
    Console.Error.WriteLine($"{failures} failed");
    return 1;
}
Console.WriteLine("Fluxion.Dyn: all passed");
return 0;
