// SPDX-License-Identifier: CC0-1.0
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Fluxion.Dyn;

/// <summary>What a call into the C core said. The numbers are the C ABI's.</summary>
public enum DynStatus
{
    /// <summary>It worked.</summary>
    Ok = 0,
    /// <summary>Nothing opened under that name: not installed, or it failed its own initialisation.</summary>
    LibraryNotFound = 1,
    /// <summary>OpenSystem: empty, too long, or with a directory separator in it.</summary>
    InvalidName = 2,
    /// <summary>Windows: a path too long to convert; a derived symbol name too long.</summary>
    NameTooLong = 3,
    /// <summary>This platform has no run-time library loading.</summary>
    NotSupported = 4,
    /// <summary>A required entry point was not there; a probe opened libraries and none had it.</summary>
    SymbolNotFound = 5,
    /// <summary>A null where there may not be one.</summary>
    InvalidArgument = 6,
}

/// <summary>How this build of the C core opens libraries.</summary>
public enum DynBackend
{
    /// <summary>LoadLibraryExW, GetProcAddress, FreeLibrary.</summary>
    Windows = 0,
    /// <summary>dlopen, dlsym, dlclose.</summary>
    Posix = 1,
    /// <summary>No run-time loading: every open is <see cref="DynStatus.NotSupported"/>.</summary>
    None = 2,
}

/// <summary>Where a library is looked for.</summary>
public enum Search
{
    /// <summary>However this platform searches, as <see cref="SharedLibrary.Open"/>.</summary>
    Default = 0,
    /// <summary>The system's own directories, bare names only, as <see cref="SharedLibrary.OpenSystem"/>.</summary>
    System = 1,
}

/// <summary>What <see cref="SharedLibrary.Locate"/> could tell without loading anything.</summary>
public enum Presence
{
    /// <summary>Not loaded, and no file where the loader would look.</summary>
    Absent = 0,
    /// <summary>Loaded already, or a file where the loader would look. Not a promise that it opens.</summary>
    Present = 1,
    /// <summary>The platform cannot say without loading (Apple's dyld cache, an Android app's namespace).</summary>
    Unknown = 2,
}

/// <summary>Whether a field name's first letter is raised on the way to a symbol name.</summary>
public enum Capitalize
{
    /// <summary>Raised when there is a prefix ("gl" and "clear" is glClear), left alone when there is not.</summary>
    Auto = 0,
    /// <summary>Always raised.</summary>
    Always = 1,
    /// <summary>Never raised, for exports in snake_case.</summary>
    Never = 2,
}

/// <summary>A call into the C core that failed.</summary>
public sealed class DynException(DynStatus status, string message) : Exception(message)
{
    /// <summary>What the C core said.</summary>
    public DynStatus Status { get; } = status;
}

/// <summary>
/// An open shared library, and the one reference to it this object owns. There is no
/// finalizer on purpose: unloading a library from the garbage collector's thread, while a
/// function pointer out of it may still be called, is worse than a leak. Dispose it.
/// </summary>
public sealed unsafe class SharedLibrary : IDisposable
{
    private nint _handle;

    private SharedLibrary(nint handle, string name)
    {
        _handle = handle;
        Name = name;
    }

    /// <summary>The name it opened under.</summary>
    public string Name { get; }

    /// <summary>The platform's handle (an HMODULE, or what dlopen returned); zero once disposed.</summary>
    public nint Handle => _handle;

    /// <summary>The C core's backend in this process.</summary>
    public static DynBackend Backend => (DynBackend)Native.PlatformBackend();

    /// <summary>One library by name or path, searched however this platform searches.</summary>
    public static SharedLibrary Open(string path) => Opened(path, Native.Open);

    /// <summary>A library of the operating system's, by bare name, from its own directories only.</summary>
    public static SharedLibrary OpenSystem(string name) => Opened(name, Native.OpenSystem);

    /// <summary>The first of <paramref name="paths"/> that opens.</summary>
    public static SharedLibrary OpenAny(IReadOnlyList<string> paths, Search search = Search.Default) =>
        Probed(paths, search, null, isProbe: false);

    /// <summary>
    /// The first of <paramref name="names"/> that opens and exports <paramref name="entry"/>
    /// (null: the first that opens), handed over open - so whatever uses it does not load it a
    /// second time.
    /// </summary>
    public static SharedLibrary Probe(IReadOnlyList<string> names, string? entry, Search search = Search.Default) =>
        Probed(names, search, entry, isProbe: true);

    /// <summary>The first that opens and exports <paramref name="entry"/>, or null - without an exception.</summary>
    public static SharedLibrary? TryProbe(IReadOnlyList<string> names, string? entry, Search search = Search.Default)
    {
        try { return Probe(names, entry, search); }
        catch (DynException) { return null; }
    }

    /// <summary>Is it installed, asked without loading it? Advisory.</summary>
    public static Presence Locate(string name, Search search = Search.Default)
    {
        using var utf8 = new Utf8(name);
        return (Presence)Native.Locate(utf8.Pointer, (int)search);
    }

    /// <summary>Is a library of this name loaded in this process right now?</summary>
    public static bool IsLoaded(string name)
    {
        using var utf8 = new Utf8(name);
        return Native.IsLoaded(utf8.Pointer) != 0;
    }

    /// <summary>One exported symbol by name, or zero.</summary>
    public nint Symbol(string name)
    {
        ObjectDisposedException.ThrowIf(_handle == 0, this);
        using var utf8 = new Utf8(name);
        return (nint)Native.Symbol((void*)_handle, utf8.Pointer);
    }

    /// <summary>Drop this reference. Every entry point the library handed out dies with the last one.</summary>
    public void Dispose()
    {
        nint handle = Interlocked.Exchange(ref _handle, 0);
        if (handle != 0) Native.Close((void*)handle);
    }

    private delegate int OpenFn(byte* name, void** handle);

    private static SharedLibrary Opened(string name, OpenFn open)
    {
        using var utf8 = new Utf8(name);
        void* handle;
        int status = open(utf8.Pointer, &handle);
        if (status != 0) throw Dyn.Fail(status, name);
        return new SharedLibrary((nint)handle, name);
    }

    private static SharedLibrary Probed(IReadOnlyList<string> names, Search search, string? entry, bool isProbe)
    {
        using var list = new Utf8List(names);
        using var entryUtf8 = new Utf8(entry);
        void* handle;
        nuint index;
        int status = isProbe
            ? Native.Probe(list.Pointer, (nuint)names.Count, (int)search, entryUtf8.Pointer, &handle, &index)
            : Native.OpenAny(list.Pointer, (nuint)names.Count, (int)search, &handle, &index);
        if (status != 0) throw Dyn.Fail(status, string.Join(", ", names));
        return new SharedLibrary((nint)handle, names[(int)index]);
    }
}

/// <summary>
/// Where a name becomes a pointer. Each link that is set is asked in order: the callback,
/// then the context's getProcAddress, then the library.
/// </summary>
public sealed class Resolver
{
    /// <summary>Anything else that answers a name. Asked first.</summary>
    public Func<string, nint>? Callback { get; init; }

    /// <summary>
    /// A native getProcAddress (wglGetProcAddress, eglGetProcAddress), as a function pointer
    /// in the platform's convention. Asked second.
    /// </summary>
    public nint GetProcAddress { get; init; }

    /// <summary>A library's exports. Asked last.</summary>
    public SharedLibrary? Library { get; init; }
}

/// <summary>One entry point of a table, by the name of its field.</summary>
public sealed record TableField(string Name, bool Optional = false, params string[] Aliases);

/// <summary>How field names become symbol names: "gl" and "clear" is glClear.</summary>
public sealed record Naming(string Prefix = "", Capitalize Capitalize = Capitalize.Auto, params string[] Suffixes);

/// <summary>What a load found. Every field is attempted, so the counts describe the whole table.</summary>
public readonly record struct LoadReport(int Requested, int Loaded, int Absent, int Missing, string? FirstMissing)
{
    /// <summary>Is the table safe to call?</summary>
    public bool Ok => Missing == 0;

    /// <summary>"209/211 loaded, 1 optional absent, 1 required missing, first glGetError".</summary>
    public override string ToString() =>
        $"{Loaded}/{Requested} loaded" + (Absent > 0 ? $", {Absent} optional absent" : "") +
        (FirstMissing is { } name ? $", {Missing} required missing, first {name}" : "");
}

/// <summary>Tables of entry points, filled by field name.</summary>
public static unsafe class Dyn
{
    /// <summary>The name a field resolves to.</summary>
    public static string SymbolName(string field, Naming? naming = null, string? suffix = null)
    {
        using var scope = new NamingScope(naming);
        using var f = new Utf8(field);
        using var s = new Utf8(suffix);
        nuint length = Native.SymbolName(f.Pointer, scope.Pointer, s.Pointer, null, 0);
        var buffer = new byte[(int)length + 1];
        fixed (byte* b = buffer) Native.SymbolName(f.Pointer, scope.Pointer, s.Pointer, b, (nuint)buffer.Length);
        return System.Text.Encoding.UTF8.GetString(buffer, 0, (int)length);
    }

    /// <summary>
    /// Fill <paramref name="table"/> (one slot a field) and report, rather than fail. A found
    /// entry is set; an optional one not found is zero; a required one not found is left as it was.
    /// </summary>
    public static LoadReport TryLoad(Resolver resolver, IReadOnlyList<TableField> fields, Span<nint> table, Naming? naming = null)
    {
        if (table.Length < fields.Count) throw new ArgumentException("one slot a field", nameof(table));
        using var native = new NativeFields(fields);
        using var scope = new NamingScope(naming);
        using var source = new ResolverScope(resolver);
        Native.Report report;
        int status;
        fixed (nint* slots = table)
            status = Native.LoadFields(source.Pointer, native.Pointer, (nuint)fields.Count, scope.Pointer, (void**)slots, &report);
        if (status != 0 && status != (int)DynStatus.SymbolNotFound) throw Fail(status, "a table");
        string? first = report.FirstMissing == Native.None ? null : SymbolName(fields[(int)report.FirstMissing].Name, naming);
        return new LoadReport((int)report.Requested, (int)report.Loaded, (int)report.Absent, (int)report.Missing, first);
    }

    /// <summary>A fresh table, one slot a field; throws naming the first required entry point missing.</summary>
    public static nint[] Load(Resolver resolver, IReadOnlyList<TableField> fields, Naming? naming = null)
    {
        var table = new nint[fields.Count];
        var report = TryLoad(resolver, fields, table, naming);
        if (!report.Ok) throw new DynException(DynStatus.SymbolNotFound, $"{report.FirstMissing} not found");
        return table;
    }

    /// <summary>The name of the first required field the resolver has not got, or null.</summary>
    public static string? FirstMissing(Resolver resolver, IReadOnlyList<TableField> fields, Naming? naming = null)
    {
        using var native = new NativeFields(fields);
        using var scope = new NamingScope(naming);
        using var source = new ResolverScope(resolver);
        nuint index = Native.FirstMissingField(source.Pointer, native.Pointer, (nuint)fields.Count, scope.Pointer);
        return index == Native.None ? null : SymbolName(fields[(int)index].Name, naming);
    }

    /// <summary>Ask a resolver for one name.</summary>
    public static nint Resolve(Resolver resolver, string name)
    {
        using var source = new ResolverScope(resolver);
        using var utf8 = new Utf8(name);
        return (nint)Native.Resolve(source.Pointer, utf8.Pointer);
    }

    internal static DynException Fail(int status, string what) =>
        new((DynStatus)status, $"{what}: {Marshal.PtrToStringUTF8((nint)Native.StatusName(status))}");

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void* Trampoline(void* context, byte* name)
    {
        try
        {
            var callback = (Func<string, nint>)GCHandle.FromIntPtr((nint)context).Target!;
            return (void*)callback(Marshal.PtrToStringUTF8((nint)name)!);
        }
        catch
        {
            // An exception may not cross into C: a callback that throws has not got it.
            return null;
        }
    }

    private sealed class ResolverScope : IDisposable
    {
        private readonly Native.Resolver* _resolver;
        private GCHandle _callback;

        internal ResolverScope(Resolver resolver)
        {
            _resolver = (Native.Resolver*)NativeMemory.AllocZeroed((nuint)sizeof(Native.Resolver));
            if (resolver.Callback is { } callback)
            {
                _callback = GCHandle.Alloc(callback);
                _resolver->Resolve = &Trampoline;
                _resolver->Context = (void*)GCHandle.ToIntPtr(_callback);
            }
            _resolver->GetProcAddress = (delegate* unmanaged<byte*, void*>)resolver.GetProcAddress;
            _resolver->Library = (void*)(resolver.Library?.Handle ?? 0);
        }

        internal Native.Resolver* Pointer => _resolver;

        public void Dispose()
        {
            if (_callback.IsAllocated) _callback.Free();
            NativeMemory.Free(_resolver);
        }
    }

    private sealed class NamingScope : IDisposable
    {
        private readonly Native.Naming* _naming;
        private readonly Utf8? _prefix;
        private readonly Utf8List? _suffixes;

        internal NamingScope(Naming? naming)
        {
            if (naming is null) return;
            _naming = (Native.Naming*)NativeMemory.AllocZeroed((nuint)sizeof(Native.Naming));
            _prefix = new Utf8(naming.Prefix);
            _suffixes = new Utf8List(naming.Suffixes);
            _naming->Prefix = _prefix.Pointer;
            _naming->Suffixes = _suffixes.Pointer;
            _naming->SuffixCount = (nuint)naming.Suffixes.Length;
            _naming->Capitalize = (uint)naming.Capitalize;
        }

        internal Native.Naming* Pointer => _naming;

        public void Dispose()
        {
            _prefix?.Dispose();
            _suffixes?.Dispose();
            if (_naming != null) NativeMemory.Free(_naming);
        }
    }

    private sealed class NativeFields : IDisposable
    {
        private readonly Native.Field* _fields;
        private readonly List<IDisposable> _owned = [];

        internal NativeFields(IReadOnlyList<TableField> fields)
        {
            _fields = (Native.Field*)NativeMemory.AllocZeroed((nuint)Math.Max(1, fields.Count), (nuint)sizeof(Native.Field));
            for (int k = 0; k < fields.Count; k++)
            {
                var name = new Utf8(fields[k].Name);
                var aliases = new Utf8List(fields[k].Aliases);
                _owned.Add(name);
                _owned.Add(aliases);
                _fields[k].Name = name.Pointer;
                _fields[k].Aliases = aliases.Pointer;
                _fields[k].AliasCount = (nuint)fields[k].Aliases.Length;
                _fields[k].Optional = fields[k].Optional ? 1u : 0u;
            }
        }

        internal Native.Field* Pointer => _fields;

        public void Dispose()
        {
            foreach (var owned in _owned) owned.Dispose();
            NativeMemory.Free(_fields);
        }
    }
}

/// <summary>A string as a NUL-terminated UTF-8 copy in native memory; null stays null.</summary>
internal sealed unsafe class Utf8 : IDisposable
{
    internal Utf8(string? text) => Pointer = text is null ? null : (byte*)Marshal.StringToCoTaskMemUTF8(text);

    internal byte* Pointer { get; private set; }

    public void Dispose()
    {
        if (Pointer != null) Marshal.FreeCoTaskMem((nint)Pointer);
        Pointer = null;
    }
}

/// <summary>A list of strings as an array of NUL-terminated UTF-8 copies.</summary>
internal sealed unsafe class Utf8List : IDisposable
{
    private readonly Utf8[] _items;

    internal Utf8List(IReadOnlyList<string> items)
    {
        _items = new Utf8[items.Count];
        Pointer = (byte**)NativeMemory.AllocZeroed((nuint)Math.Max(1, items.Count), (nuint)sizeof(byte*));
        for (int k = 0; k < items.Count; k++)
        {
            _items[k] = new Utf8(items[k]);
            Pointer[k] = _items[k].Pointer;
        }
    }

    internal byte** Pointer { get; private set; }

    public void Dispose()
    {
        foreach (var item in _items) item?.Dispose();
        if (Pointer != null) NativeMemory.Free(Pointer);
        Pointer = null;
    }
}
