mod modding_runtime_windows

# Windows x86-64 loader, file I/O, and executable-memory operations.

ext ext_FindFirstFileA FindFirstFileA(pattern u8*, data ptr) ptr
ext ext_FindNextFileA FindNextFileA(search ptr, data ptr) i32
ext ext_FindClose FindClose(search ptr) i32
ext ext_LoadLibraryA LoadLibraryA(path u8*) ptr
ext ext_GetProcAddress GetProcAddress(module ptr, name u8*) ptr
ext ext_GetModuleHandleA GetModuleHandleA(name u8*) ptr
ext ext_GetModuleFileNameA GetModuleFileNameA(module ptr, path u8*, capacity u32) u32
ext ext_VirtualAlloc VirtualAlloc(address ptr, size u64, allocationType u32, protection u32) ptr
ext ext_VirtualFree VirtualFree(address ptr, size u64, freeType u32) i32
ext ext_VirtualProtect VirtualProtect(address ptr, size u64, protection u32, oldProtection u32*) i32
ext ext_GetCurrentProcess GetCurrentProcess() ptr
ext ext_FlushInstructionCache FlushInstructionCache(process ptr, address ptr, size u64) i32
ext ext_fopen fopen(path u8*, mode u8*) ptr
ext ext_fclose fclose(file ptr) i32
ext ext_fseeki64 _fseeki64(file ptr, offset i64, origin i32) i32
ext ext_ftelli64 _ftelli64(file ptr) i64
ext ext_fread fread(buffer ptr, size u64, count u64, file ptr) u64
ext ext_malloc malloc(size u64) ptr
ext ext_free free(pointer ptr) void

noctx i64ToU64(value i64) u64:
    unsafe: ret @llvm("bitcast", value, u64) ..
..

noctx u64ToI64(value u64) i64:
    unsafe: ret @llvm("bitcast", value, i64) ..
..

noctx u32ToU64(value u32) u64:
    unsafe: ret @llvm("zext", value, u64) ..
..

noctx u64ToU32(value u64) u32:
    unsafe: ret @llvm("trunc", value, u32) ..
..

noctx invalidHandle() ptr:
    unsafe: ret @llvm("inttoptr", 0xffffffffffffffff, ptr) ..
..

noctx strlen(name u8*) u64:
    length u64 = 0
    unsafe:
        loop name[length] != 0:
            length = length + 1
        ..
    ..
    ret length
..

noctx isModName(name u8*) bool:
    length := strlen(name)
    if length < 5:
        ret false
    ..
    unsafe:
        ret name[length - 4] == 46 && name[length - 3] == 100 && name[length - 2] == 108 && name[length - 1] == 108
    ..
..

pub noctx hasMods() bool:
    data := [320]u8
    search := ext_FindFirstFileA("mods\\*.dll".__data, addrof data[0])
    if search == none || search == invalidHandle():
        ret false
    ..
    ext_FindClose(search)
    ret true
..

pub noctx visitMods(callback noctx fn(ptr, u8*) void, context ptr) void:
    data := [320]u8
    search := ext_FindFirstFileA("mods\\*.dll".__data, addrof data[0])
    if search == none || search == invalidHandle():
        ret
    ..
    loop true:
        unsafe:
            raw u8* = addrof data[0]
            name := @llvm("offset", raw, 44, u8*)
            if isModName(name):
                path := [4096]u8
                path[0] = 109
                path[1] = 111
                path[2] = 100
                path[3] = 115
                path[4] = 92
                length := strlen(name)
                if length < 4091:
                    for i u64 = 0 to length + 1:
                        path[i + 5] = name[i]
                    ..
                    callback(context, addrof path[0])
                ..
            ..
        ..
        if ext_FindNextFileA(search, addrof data[0]) == 0:
            break
        ..
    ..
    ext_FindClose(search)
..

pub noctx loadLibrary(path u8*) ptr:
    ret ext_LoadLibraryA(path)
..

pub noctx findSymbol(handle ptr, name u8*) ptr:
    ret ext_GetProcAddress(handle, name)
..

pub noctx allocateData(size u64) ptr:
    ret ext_malloc(size)
..

pub noctx freeData(address ptr) void:
    ext_free(address)
..

pub noctx imageBase(anchor noctx fn(ptr, u8*, ptr, ptr*) i32) u64:
    base := ext_GetModuleHandleA(none)
    unsafe: ret @llvm("ptrtoint", base, u64) ..
..

pub noctx readCatalog(data ptr*, size u64*) bool:
    path := [32768]u8
    length := ext_GetModuleFileNameA(none, addrof path[0], 32768)
    if length == 0 || length >= 32768:
        ret false
    ..
    file := ext_fopen(addrof path[0], "rb".__data)
    if file == none:
        ret false
    ..
    if ext_fseeki64(file, 0, 2) != 0:
        ext_fclose(file)
        ret false
    ..
    end := ext_ftelli64(file)
    if end < 20 || ext_fseeki64(file, end - 16, 0) != 0:
        ext_fclose(file)
        ret false
    ..
    footer := [16]u8
    if ext_fread(addrof footer[0], 1, 16, file) != 16:
        ext_fclose(file)
        ret false
    ..
    unsafe:
        if footer[8] != 77 || footer[9] != 71 || footer[10] != 77 || footer[11] != 79 || footer[12] != 68 || footer[13] != 67 || footer[14] != 48 || footer[15] != 50:
            ext_fclose(file)
            ret false
        ..
    ..
    offset u64 = 0
    unsafe:
        for i u64 = 0 to 8:
            byte u64 = footer[i]
            offset = offset | (byte << (i * 8))
        ..
    ..
    catalogEnd := end - 16
    if offset > i64ToU64(catalogEnd):
        ext_fclose(file)
        ret false
    ..
    count := i64ToU64(catalogEnd) - offset
    if ext_fseeki64(file, u64ToI64(offset), 0) != 0:
        ext_fclose(file)
        ret false
    ..
    contents := ext_malloc(count)
    if contents == none:
        ext_fclose(file)
        ret false
    ..
    if ext_fread(contents, 1, count, file) != count:
        ext_free(contents)
        ext_fclose(file)
        ret false
    ..
    ext_fclose(file)
    *data = contents
    *size = count
    ret true
..

pub noctx allocateExecutable(size u64) ptr:
    ret ext_VirtualAlloc(none, size, 0x3000, 0x40)
..

pub noctx freeExecutable(address ptr, size u64) void:
    ext_VirtualFree(address, 0, 0x8000)
..

pub noctx makeWritable(address ptr, size u64) u64:
    oldProtection u32 = 0
    if ext_VirtualProtect(address, size, 0x40, addrof oldProtection) == 0:
        ret 0
    ..
    ret u32ToU64(oldProtection)
..

pub noctx restoreProtection(address ptr, size u64, protection u64) void:
    oldProtection u32 = 0
    ext_VirtualProtect(address, size, u64ToU32(protection), addrof oldProtection)
..

pub noctx flushInstructionCache(address ptr, size u64) void:
    ext_FlushInstructionCache(ext_GetCurrentProcess(), address, size)
..
