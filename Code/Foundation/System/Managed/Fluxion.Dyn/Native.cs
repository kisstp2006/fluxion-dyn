// SPDX-License-Identifier: CC0-1.0
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Fluxion.Dyn;

/// <summary>The C core's API, as Code/Foundation/System/fluxion_dyn.h declares it.</summary>
internal static unsafe partial class Native
{
    private const string Library = "fluxion_dyn";

    internal const uint AbiVersionExpected = 1;
    internal static readonly nuint None = nuint.MaxValue;

    [StructLayout(LayoutKind.Sequential)]
    internal struct Resolver
    {
        internal delegate* unmanaged[Cdecl]<void*, byte*, void*> Resolve;
        internal void* Context;
        // The platform's convention: stdcall on 32-bit Windows, C elsewhere,
        // which is what an unmanaged pointer without one says.
        internal delegate* unmanaged<byte*, void*> GetProcAddress;
        internal void* Library;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Field
    {
        internal byte* Name;
        internal byte** Aliases;
        internal nuint AliasCount;
        internal uint Optional;
        internal uint Reserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Naming
    {
        internal byte* Prefix;
        internal byte** Suffixes;
        internal nuint SuffixCount;
        internal uint Capitalize;
        internal uint Reserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Report
    {
        internal nuint Requested;
        internal nuint Loaded;
        internal nuint Absent;
        internal nuint Missing;
        internal nuint FirstMissing;
    }

    static Native()
    {
        if (AbiVersion() != AbiVersionExpected)
            throw new BadImageFormatException("Fluxion.Dyn native ABI does not match the managed binding.");
    }

    [LibraryImport(Library, EntryPoint = "fx_dyn_abi_version")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial uint AbiVersion();

    [LibraryImport(Library, EntryPoint = "fx_dyn_platform_backend")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int PlatformBackend();

    [LibraryImport(Library, EntryPoint = "fx_dyn_status_name")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial byte* StatusName(int status);

    [LibraryImport(Library, EntryPoint = "fx_dyn_open")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int Open(byte* path, void** handle);

    [LibraryImport(Library, EntryPoint = "fx_dyn_open_system")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int OpenSystem(byte* name, void** handle);

    [LibraryImport(Library, EntryPoint = "fx_dyn_open_any")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int OpenAny(byte** paths, nuint count, int search, void** handle, nuint* index);

    [LibraryImport(Library, EntryPoint = "fx_dyn_probe")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int Probe(byte** names, nuint count, int search, byte* entry, void** handle, nuint* index);

    [LibraryImport(Library, EntryPoint = "fx_dyn_locate")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int Locate(byte* name, int search);

    [LibraryImport(Library, EntryPoint = "fx_dyn_is_loaded")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int IsLoaded(byte* name);

    [LibraryImport(Library, EntryPoint = "fx_dyn_close")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial void Close(void* handle);

    [LibraryImport(Library, EntryPoint = "fx_dyn_symbol")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial void* Symbol(void* handle, byte* name);

    [LibraryImport(Library, EntryPoint = "fx_dyn_resolve")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial void* Resolve(Resolver* resolver, byte* name);

    [LibraryImport(Library, EntryPoint = "fx_dyn_symbol_name")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial nuint SymbolName(byte* field, Naming* naming, byte* suffix, byte* output, nuint capacity);

    [LibraryImport(Library, EntryPoint = "fx_dyn_load_fields")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial int LoadFields(Resolver* resolver, Field* fields, nuint count, Naming* naming, void** table, Report* report);

    [LibraryImport(Library, EntryPoint = "fx_dyn_first_missing_field")]
    [UnmanagedCallConv(CallConvs = [typeof(CallConvCdecl)])]
    internal static partial nuint FirstMissingField(Resolver* resolver, Field* fields, nuint count, Naming* naming);
}
