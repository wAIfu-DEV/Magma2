mod modding_runtime_linux

# Linux x86-64 dynamic loading, file I/O, and executable memory operations.
link "dl"

ext ext_dlopen dlopen(path u8*, flags i32) ptr
ext ext_dlsym dlsym(handle ptr, name u8*) ptr
ext ext_opendir opendir(path u8*) ptr
ext ext_readdir readdir(directory ptr) ptr
ext ext_closedir closedir(directory ptr) i32
ext ext_fopen fopen(path u8*, mode u8*) ptr
ext ext_fclose fclose(file ptr) i32
ext ext_fseeko fseeko(file ptr, offset i64, origin i32) i32
ext ext_ftello ftello(file ptr) i64
ext ext_fread fread(buffer ptr, size u64, count u64, file ptr) u64
ext ext_malloc malloc(size u64) ptr
ext ext_free free(pointer ptr) void
ext ext_dladdr dladdr(address noctx fn(ptr, u8*, ptr, ptr*) i32, info ptr) i32
ext ext_mmap mmap(address ptr, size u64, protection i32, flags i32, fd i32, offset i64) ptr
ext ext_munmap munmap(address ptr, size u64) i32
ext ext_mprotect mprotect(address ptr, size u64, protection i32) i32
ext ext_getpagesize getpagesize() i32

noctx i32ToU64(value i32) u64:
    unsafe: ret @llvm("zext", value, u64) ..
..

noctx i64ToU64(value i64) u64:
    unsafe: ret @llvm("bitcast", value, u64) ..
..

noctx u64ToI64(value u64) i64:
    unsafe: ret @llvm("bitcast", value, i64) ..
..

LinuxDirent(
    inode u64
    offset i64
    recordLength u16
    entryType u8
)

DlInfo(
    fileName ptr
    base ptr
    symbolName ptr
    symbolAddress ptr
)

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
    if length < 4:
        ret false
    ..
    unsafe:
        ret name[length - 3] == 46 && name[length - 2] == 115 && name[length - 1] == 111
    ..
..

pub noctx hasMods() bool:
    directory := ext_opendir("mods".__data)
    if directory == none:
        ret false
    ..
    found := false
    loop true:
        entry := ext_readdir(directory)
        if entry == none:
            break
        ..
        unsafe:
            name u8* = @llvm("offset", entry, 19, u8*)
            if isModName(name):
                found = true
                break
            ..
        ..
    ..
    ext_closedir(directory)
    ret found
..

pub noctx visitMods(callback noctx fn(ptr, u8*) void, context ptr) void:
    directory := ext_opendir("mods".__data)
    if directory == none:
        ret
    ..
    loop true:
        entry := ext_readdir(directory)
        if entry == none:
            break
        ..
        unsafe:
            name u8* = @llvm("offset", entry, 19, u8*)
            if not isModName(name):
                continue
            ..
            path := [4096]u8
            path[0] = 109
            path[1] = 111
            path[2] = 100
            path[3] = 115
            path[4] = 47
            length := strlen(name)
            if length + 5 >= 4096:
                continue
            ..
            for i u64 = 0 to length + 1:
                path[i + 5] = name[i]
            ..
            callback(context, addrof path[0])
        ..
    ..
    ext_closedir(directory)
..

pub noctx loadLibrary(path u8*) ptr:
    ret ext_dlopen(path, 2)
..

pub noctx findSymbol(handle ptr, name u8*) ptr:
    ret ext_dlsym(handle, name)
..

pub noctx allocateData(size u64) ptr:
    ret ext_malloc(size)
..

pub noctx freeData(address ptr) void:
    ext_free(address)
..

pub noctx imageBase(anchor noctx fn(ptr, u8*, ptr, ptr*) i32) u64:
    info := DlInfo(fileName=none, base=none, symbolName=none, symbolAddress=none)
    if ext_dladdr(anchor, addrof info) == 0:
        ret 0
    ..
    unsafe: ret @llvm("ptrtoint", info.base, u64) ..
..

pub noctx readCatalog(data ptr*, size u64*) bool:
    file := ext_fopen("/proc/self/exe".__data, "rb".__data)
    if file == none:
        ret false
    ..
    if ext_fseeko(file, 0, 2) != 0:
        ext_fclose(file)
        ret false
    ..
    end := ext_ftello(file)
    if end < 20 || ext_fseeko(file, end - 16, 0) != 0:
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
    if ext_fseeko(file, u64ToI64(offset), 0) != 0:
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
    result := ext_mmap(none, size, 7, 0x22, -1, 0)
    unsafe:
        if @llvm("ptrtoint", result, u64) == 0xffffffffffffffff:
            ret none
        ..
    ..
    ret result
..

pub noctx freeExecutable(address ptr, size u64) void:
    ext_munmap(address, size)
..

pub noctx makeWritable(address ptr, size u64) u64:
    pageSize := i32ToU64(ext_getpagesize())
    unsafe:
        target := @llvm("ptrtoint", address, u64)
        start := target - (target % pageSize)
        end := target + size
        end = end + (pageSize - (end % pageSize)) % pageSize
        if ext_mprotect(@llvm("inttoptr", start, ptr), end - start, 7) != 0:
            ret 0
        ..
    ..
    ret 1
..

pub noctx restoreProtection(address ptr, size u64, protection u64) void:
    pageSize := i32ToU64(ext_getpagesize())
    unsafe:
        target := @llvm("ptrtoint", address, u64)
        start := target - (target % pageSize)
        end := target + size
        end = end + (pageSize - (end % pageSize)) % pageSize
        ext_mprotect(@llvm("inttoptr", start, ptr), end - start, 5)
    ..
..

pub noctx flushInstructionCache(address ptr, size u64) void:
    ret
..
